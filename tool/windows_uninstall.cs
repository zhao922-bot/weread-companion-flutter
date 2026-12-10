using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

// Per-user uninstaller for ReadAmber (阅珀), built with the Windows .NET
// Framework 4.x compiler (C# 5 syntax).
// Supports:
//   uninstall.exe                     Interactive confirmation dialog
//   uninstall.exe --quiet             Silent uninstall (keeps user data)
//   uninstall.exe --quiet --purge-data Silent uninstall + clear user data
internal sealed class UninstallOptions
{
    internal string InstallDir;
    internal string ShortcutsDir;
    internal string RegistryKeyPath;
    internal string SelfExecutablePath;
    internal bool PurgeUserData;
    internal bool PurgeCredentials;
    internal List<string> UserDataDirs;
    internal List<string> ExportDirs;
}

internal sealed class UninstallResult
{
    internal int RemovedFiles;
    internal bool NeedsDeferredSelfDelete;
    internal bool InstallDirRemoved;
    internal List<string> Warnings = new List<string>();
}

internal static class WindowsUninstaller
{
    internal const string AppDisplayName = "\u9605\u73c0 ReadAmber";
    internal const string ManifestFileName = ".readamber-manifest.txt";
    internal const string UninstallerFileName = "uninstall.exe";
    internal const string AppExecutableName = "weread_companion.exe";
    internal const string UninstallRegistrySubKey =
        @"Software\Microsoft\Windows\CurrentVersion\Uninstall\ReadAmber";

    private const string CredentialPrefix = "weread_companion_VGhpcyBpcyB0aGUgcHJlZml4IGZv_";
    private const string LegacyCredentialKey = "key_weread_companion_VGhpcyBpcyB0aGUgcHJlZml4IGZv_";

    private static readonly Regex ExportMarkdownPattern = new Regex(
        @"^\u5fae\u4fe1\u8bfb\u4e66\u7b14\u8bb0_(?:[0-9]+|[0-9]{8}_[0-9]{6}_[a-f0-9]{32})\.md$",
        RegexOptions.Compiled);
    private static readonly Regex ExportCardPattern = new Regex(
        @"^weread_card_[0-9]+(?:(?:_[a-f0-9]{32})?_[0-9]+)?\.png$",
        RegexOptions.Compiled);
    private static readonly Regex ExportBackupPattern = new Regex(
        @"^readamber_backup_[0-9]{8}_[0-9]{6}\.json$",
        RegexOptions.Compiled);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NativeCredential
    {
        public int Flags;
        public int Type;
        public IntPtr TargetName;
        public IntPtr Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public int CredentialBlobSize;
        public IntPtr CredentialBlob;
        public int Persist;
        public int AttributeCount;
        public IntPtr Attributes;
        public IntPtr TargetAlias;
        public IntPtr UserName;
    }

    [DllImport("advapi32.dll", EntryPoint = "CredEnumerateW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredEnumerate(string filter, int flag, out int count, out IntPtr pCredentials);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDelete(string target, int type, int flags);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern void CredFree(IntPtr buffer);

    [STAThread]
    private static int Main(string[] args)
    {
        bool quiet = false;
        bool purgeData = false;
        string overrideDir = null;
        for (int i = 0; i < args.Length; i++)
        {
            string arg = args[i];
            if (String.Equals(arg, "--quiet", StringComparison.OrdinalIgnoreCase) ||
                String.Equals(arg, "/S", StringComparison.OrdinalIgnoreCase))
            {
                quiet = true;
            }
            else if (String.Equals(arg, "--purge-data", StringComparison.OrdinalIgnoreCase))
            {
                purgeData = true;
            }
            else if (String.Equals(arg, "--dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
            {
                overrideDir = args[++i];
            }
        }

        string selfPath = Path.GetFullPath(Process.GetCurrentProcess().MainModule.FileName);
        string installDir = Path.GetFullPath(overrideDir != null ? overrideDir : Path.GetDirectoryName(selfPath));

        try
        {
            if (!quiet)
            {
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                bool confirmed;
                confirmed = ShowConfirmDialog(installDir, out purgeData);
                if (!confirmed) return 0;
            }

            UninstallOptions options = CreateDefaultOptions(installDir, selfPath, purgeData);
            UninstallResult result = Uninstall(options);

            if (!quiet)
            {
                string message = "\u300c" + AppDisplayName + "\u300d\u5df2\u5378\u8f7d\u5b8c\u6210\u3002";
                if (purgeData)
                {
                    message += "\n\n\u672c\u5730\u9605\u8bfb\u6570\u636e\u3001\u7f13\u5b58\u4e0e\u767b\u5f55\u51ed\u636e\u4e5f\u5df2\u4e00\u5e76\u6e05\u7406\u3002";
                }
                else
                {
                    message += "\n\n\u60a8\u7684\u672c\u5730\u4e66\u6458\u4e0e\u7b14\u8bb0\u6570\u636e\u5df2\u4fdd\u7559\u3002";
                }
                if (result.Warnings.Count > 0)
                {
                    message += "\n\n\u90e8\u5206\u9879\u76ee\u672a\u80fd\u5b8c\u5168\u79fb\u9664\uff1a\n" +
                        String.Join("\n", result.Warnings.ToArray());
                }
                MessageBox.Show(message, AppDisplayName + " \u5378\u8f7d",
                    MessageBoxButtons.OK, MessageBoxIcon.Information);
            }

            if (result.NeedsDeferredSelfDelete)
            {
                ScheduleSelfDelete(selfPath, installDir);
            }
            return 0;
        }
        catch (Exception error)
        {
            if (quiet) Console.Error.WriteLine(error);
            else MessageBox.Show(error.Message, AppDisplayName + " \u5378\u8f7d",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    internal static UninstallOptions CreateDefaultOptions(
        string installDir, string selfPath, bool purgeUserData)
    {
        var userDataDirs = new List<string>();
        string roaming = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        if (!String.IsNullOrEmpty(roaming))
        {
            userDataDirs.Add(Path.Combine(roaming, "zhao922-bot", "WeRead Companion"));
        }
        string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!String.IsNullOrEmpty(local))
        {
            userDataDirs.Add(Path.Combine(local, "zhao922-bot", "WeRead Companion"));
        }

        var exportDirs = new List<string>();
        string docs = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
        if (!String.IsNullOrEmpty(docs)) exportDirs.Add(docs);
        string temp = Path.GetTempPath();
        if (!String.IsNullOrEmpty(temp)) exportDirs.Add(temp);

        return new UninstallOptions
        {
            InstallDir = Path.GetFullPath(installDir),
            ShortcutsDir = Environment.GetFolderPath(Environment.SpecialFolder.Programs),
            RegistryKeyPath = UninstallRegistrySubKey,
            SelfExecutablePath = selfPath,
            PurgeUserData = purgeUserData,
            PurgeCredentials = purgeUserData,
            UserDataDirs = userDataDirs,
            ExportDirs = exportDirs
        };
    }

    private static bool ShowConfirmDialog(string installDir, out bool purgeUserData)
    {
        purgeUserData = false;
        using (Form form = new Form())
        {
            form.Text = AppDisplayName + " \u5378\u8f7d";
            form.FormBorderStyle = FormBorderStyle.FixedDialog;
            form.MaximizeBox = false;
            form.MinimizeBox = false;
            form.StartPosition = FormStartPosition.CenterScreen;
            form.ClientSize = new Size(460, 220);
            form.Font = SystemFonts.MessageBoxFont;
            try
            {
                Icon icon = Icon.ExtractAssociatedIcon(Process.GetCurrentProcess().MainModule.FileName);
                if (icon != null) form.Icon = icon;
            }
            catch (Exception) { }

            Label title = new Label();
            title.AutoSize = false;
            title.Location = new Point(20, 18);
            title.Size = new Size(420, 26);
            title.Font = new Font(form.Font.FontFamily, form.Font.Size + 2f, FontStyle.Bold);
            title.Text = "\u786e\u5b9a\u8981\u5378\u8f7d\u300c" + AppDisplayName + "\u300d\u5417\uff1f";

            Label desc = new Label();
            desc.AutoSize = false;
            desc.Location = new Point(20, 50);
            desc.Size = new Size(420, 56);
            desc.Text = "\u5c06\u79fb\u9664\u7a0b\u5e8f\u6587\u4ef6\u3001\u5f00\u59cb\u83dc\u5355\u5feb\u6377\u65b9\u5f0f\u53ca\u7cfb\u7edf\u5378\u8f7d\u8bb0\u5f55\u3002\n\u5b89\u88c5\u4f4d\u7f6e\uff1a" + installDir;

            CheckBox purgeBox = new CheckBox();
            purgeBox.AutoSize = false;
            purgeBox.Location = new Point(20, 114);
            purgeBox.Size = new Size(420, 40);
            purgeBox.Checked = false;
            purgeBox.Text = "\u540c\u65f6\u6e05\u9664\u672c\u5730\u9605\u8bfb\u6570\u636e\u3001\u7f13\u5b58\u4e0e\u767b\u5f55\u51ed\u636e\uff08\u6570\u636e\u5e93\u3001\u504f\u597d\u8bbe\u7f6e\u4e0e\u5b57\u4f53\uff09";

            Button uninstallBtn = new Button();
            uninstallBtn.Text = "\u5378\u8f7d";
            uninstallBtn.Size = new Size(92, 30);
            uninstallBtn.Location = new Point(248, 172);
            uninstallBtn.DialogResult = DialogResult.OK;

            Button cancelBtn = new Button();
            cancelBtn.Text = "\u53d6\u6d88";
            cancelBtn.Size = new Size(92, 30);
            cancelBtn.Location = new Point(348, 172);
            cancelBtn.DialogResult = DialogResult.Cancel;

            form.Controls.Add(title);
            form.Controls.Add(desc);
            form.Controls.Add(purgeBox);
            form.Controls.Add(uninstallBtn);
            form.Controls.Add(cancelBtn);
            form.AcceptButton = uninstallBtn;
            form.CancelButton = cancelBtn;

            DialogResult choice = form.ShowDialog();
            purgeUserData = purgeBox.Checked;
            return choice == DialogResult.OK;
        }
    }

    internal static string MutexNameFor(string target)
    {
        string normalized = Path.GetFullPath(target).TrimEnd(Path.DirectorySeparatorChar).ToUpperInvariant();
        using (SHA256 hash = SHA256.Create())
        {
            string identity = BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(normalized)))
                .Replace("-", "");
            return "Local\\ReadAmber.Install." + identity;
        }
    }

    internal static UninstallResult Uninstall(UninstallOptions options)
    {
        if (options == null || String.IsNullOrEmpty(options.InstallDir))
            throw new ArgumentException("InstallDir is required.");

        string target = Path.GetFullPath(options.InstallDir);
        string parent = Path.GetDirectoryName(target.TrimEnd(Path.DirectorySeparatorChar));
        if (String.IsNullOrEmpty(parent))
            throw new IOException("Refusing to uninstall a root directory.");

        using (Mutex mutex = new Mutex(false, MutexNameFor(target)))
        {
            bool acquired = false;
            try
            {
                try { acquired = mutex.WaitOne(0); }
                catch (AbandonedMutexException) { acquired = true; }
                if (!acquired)
                    throw new IOException("\u53e6\u4e00\u4e2a\u9605\u73c0\u5b89\u88c5\u6216\u5378\u8f7d\u4efb\u52a1\u6b63\u5728\u8fdb\u884c\uff0c\u8bf7\u7a0d\u540e\u91cd\u8bd5\u3002");

                return UninstallLocked(options, target);
            }
            finally
            {
                if (acquired) mutex.ReleaseMutex();
            }
        }
    }

    private static UninstallResult UninstallLocked(UninstallOptions options, string target)
    {
        string appExe = Path.Combine(target, AppExecutableName);
        EnsureAppNotRunning(appExe);

        string manifestPath = Path.Combine(target, ManifestFileName);
        if (!Directory.Exists(target) || (!File.Exists(manifestPath) && !File.Exists(appExe)))
            throw new IOException("\u672a\u5728\u76ee\u6807\u76ee\u5f55\u627e\u5230\u6709\u6548\u7684\u300c" + AppDisplayName + "\u300d\u5b89\u88c5\u3002");

        string prefix = target.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        string selfFull = String.IsNullOrEmpty(options.SelfExecutablePath)
            ? null
            : Path.GetFullPath(options.SelfExecutablePath);

        List<string> filesToDelete = CollectInstalledFiles(target, prefix, manifestPath);

        // Pre-verify write access to target files before mutating shortcuts/registry
        // so a locked DLL or exe aborts cleanly without leaving a broken install.
        foreach (string file in filesToDelete)
        {
            if (selfFull != null && String.Equals(file, selfFull, StringComparison.OrdinalIgnoreCase))
                continue;
            if (!File.Exists(file)) continue;
            try
            {
                using (FileStream fs = File.Open(file, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                {
                }
            }
            catch (IOException)
            {
                throw new IOException("\u6587\u4ef6\u6b63\u5728\u88ab\u5360\u7528\uff0c\u8bf7\u5148\u5173\u95ed\u300c" + AppDisplayName + "\u300d\u540e\u91cd\u8bd5\uff1a" + Path.GetFileName(file));
            }
        }

        UninstallResult result = new UninstallResult();

        if (!String.IsNullOrEmpty(options.ShortcutsDir))
        {
            RemoveShortcuts(options.ShortcutsDir, appExe, result.Warnings);
        }

        if (!String.IsNullOrEmpty(options.RegistryKeyPath))
        {
            RemoveUninstallRegistry(options.RegistryKeyPath, result.Warnings);
        }

        var parentDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (string file in filesToDelete)
        {
            if (selfFull != null && String.Equals(file, selfFull, StringComparison.OrdinalIgnoreCase))
            {
                result.NeedsDeferredSelfDelete = true;
                continue;
            }
            if (!File.Exists(file)) continue;
            File.SetAttributes(file, FileAttributes.Normal);
            File.Delete(file);
            result.RemovedFiles++;
            string dir = Path.GetDirectoryName(file);
            while (!String.IsNullOrEmpty(dir) &&
                   dir.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                parentDirs.Add(dir);
                dir = Path.GetDirectoryName(dir);
            }
        }

        // Remove empty subdirectories deepest-first.
        var sortedDirs = new List<string>(parentDirs);
        sortedDirs.Sort(delegate(string a, string b) { return b.Length.CompareTo(a.Length); });
        foreach (string dir in sortedDirs)
        {
            TryDeleteEmptyDirectory(dir);
        }

        if (!result.NeedsDeferredSelfDelete)
        {
            result.InstallDirRemoved = TryDeleteEmptyDirectory(target);
        }

        if (options.PurgeUserData)
        {
            if (options.UserDataDirs != null)
            {
                foreach (string dataDir in options.UserDataDirs)
                {
                    PurgeDirectoryAndEmptyParent(dataDir, result.Warnings);
                }
            }
            if (options.ExportDirs != null)
            {
                foreach (string exportDir in options.ExportDirs)
                {
                    PurgeOwnedExports(exportDir, result.Warnings);
                }
            }
        }

        if (options.PurgeCredentials)
        {
            PurgeWindowsCredentials(result.Warnings);
        }

        return result;
    }

    private static void EnsureAppNotRunning(string appExe)
    {
        foreach (Process running in Process.GetProcessesByName("weread_companion"))
        {
            using (running)
            {
                string runningPath = null;
                try { runningPath = running.MainModule.FileName; }
                catch (System.ComponentModel.Win32Exception) { continue; }
                catch (InvalidOperationException) { continue; }
                if (String.Equals(runningPath, appExe, StringComparison.OrdinalIgnoreCase))
                {
                    throw new IOException("\u8bf7\u5148\u5173\u95ed\u6b63\u5728\u8fd0\u884c\u7684\u300c" + AppDisplayName + "\u300d\uff0c\u7136\u540e\u518d\u7ee7\u7eed\u5378\u8f7d\u3002");
                }
            }
        }
    }

    private static List<string> CollectInstalledFiles(string target, string prefix, string manifestPath)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var files = new List<string>();

        if (File.Exists(manifestPath))
        {
            string[] lines = File.ReadAllLines(manifestPath, Encoding.UTF8);
            foreach (string rawLine in lines)
            {
                string rel = rawLine.Trim();
                if (String.IsNullOrEmpty(rel)) continue;
                if (Path.IsPathRooted(rel) || rel.Contains(":")) continue;
                string full = Path.GetFullPath(Path.Combine(target, rel));
                if (!full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)) continue;
                if (seen.Add(full)) files.Add(full);
            }
            if (seen.Add(manifestPath)) files.Add(manifestPath);
            string uninstaller = Path.Combine(target, UninstallerFileName);
            if (File.Exists(uninstaller) && seen.Add(uninstaller)) files.Add(uninstaller);
            return files;
        }

        // Fallback if manifest is missing (e.g. manually copied older version):
        // remove known runtime files and Flutter data/ directory only.
        string[] topFiles = Directory.GetFiles(target);
        foreach (string file in topFiles)
        {
            string name = Path.GetFileName(file);
            if (String.Equals(name, AppExecutableName, StringComparison.OrdinalIgnoreCase) ||
                String.Equals(name, UninstallerFileName, StringComparison.OrdinalIgnoreCase) ||
                name.EndsWith(".dll", StringComparison.OrdinalIgnoreCase))
            {
                string full = Path.GetFullPath(file);
                if (seen.Add(full)) files.Add(full);
            }
        }
        string dataDir = Path.Combine(target, "data");
        if (Directory.Exists(dataDir))
        {
            foreach (string file in Directory.GetFiles(dataDir, "*", SearchOption.AllDirectories))
            {
                string full = Path.GetFullPath(file);
                if (full.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && seen.Add(full))
                    files.Add(full);
            }
        }
        return files;
    }

    private static void RemoveShortcuts(string shortcutsDir, string appExe, List<string> warnings)
    {
        if (!Directory.Exists(shortcutsDir)) return;
        string[] names = new[] { AppDisplayName + ".lnk", "WeRead Companion.lnk" };
        dynamic shell = null;
        foreach (string name in names)
        {
            string linkPath = Path.Combine(shortcutsDir, name);
            if (!File.Exists(linkPath)) continue;
            try
            {
                if (shell == null)
                    shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
                dynamic shortcut = shell.CreateShortcut(linkPath);
                string shortcutTarget = (string)shortcut.TargetPath;
                if (String.Equals(shortcutTarget, appExe, StringComparison.OrdinalIgnoreCase))
                {
                    File.Delete(linkPath);
                }
            }
            catch (Exception error)
            {
                warnings.Add("\u5feb\u6377\u65b9\u5f0f " + name + "\uff1a" + error.Message);
            }
        }
    }

    private static void RemoveUninstallRegistry(string subKeyPath, List<string> warnings)
    {
        try
        {
            Registry.CurrentUser.DeleteSubKeyTree(subKeyPath, false);
        }
        catch (Exception error)
        {
            warnings.Add("\u6ce8\u518c\u8868\u5378\u8f7d\u9879\uff1a" + error.Message);
        }
    }

    private static bool TryDeleteEmptyDirectory(string dir)
    {
        if (!Directory.Exists(dir)) return true;
        try
        {
            if (Directory.GetFileSystemEntries(dir).Length == 0)
            {
                Directory.Delete(dir, false);
                return true;
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return false;
    }

    private static void PurgeDirectoryAndEmptyParent(string dir, List<string> warnings)
    {
        if (String.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return;
        try
        {
            Directory.Delete(dir, true);
            string parent = Path.GetDirectoryName(dir.TrimEnd(Path.DirectorySeparatorChar));
            if (!String.IsNullOrEmpty(parent)) TryDeleteEmptyDirectory(parent);
        }
        catch (Exception error)
        {
            warnings.Add("\u6570\u636e\u76ee\u5f55 " + dir + "\uff1a" + error.Message);
        }
    }

    private static void PurgeOwnedExports(string dir, List<string> warnings)
    {
        if (String.IsNullOrEmpty(dir) || !Directory.Exists(dir)) return;
        try
        {
            foreach (string subDir in Directory.GetDirectories(dir))
            {
                string name = Path.GetFileName(subDir);
                if (name.StartsWith(".weread-export-", StringComparison.Ordinal))
                {
                    try { Directory.Delete(subDir, true); }
                    catch (Exception error) { warnings.Add(name + "\uff1a" + error.Message); }
                }
            }
            foreach (string file in Directory.GetFiles(dir))
            {
                string name = Path.GetFileName(file);
                if (ExportMarkdownPattern.IsMatch(name) ||
                    ExportCardPattern.IsMatch(name) ||
                    ExportBackupPattern.IsMatch(name) ||
                    name.StartsWith("readamber_share_", StringComparison.Ordinal))
                {
                    try { File.Delete(file); }
                    catch (Exception error) { warnings.Add(name + "\uff1a" + error.Message); }
                }
            }
        }
        catch (Exception error)
        {
            warnings.Add("\u5bfc\u51fa\u76ee\u5f55 " + dir + "\uff1a" + error.Message);
        }
    }

    private static void PurgeWindowsCredentials(List<string> warnings)
    {
        const int CredTypeGeneric = 1;
        try
        {
            CredDelete(LegacyCredentialKey, CredTypeGeneric, 0);
            int count;
            IntPtr pCreds;
            if (!CredEnumerate(CredentialPrefix + "*", 0, out count, out pCreds)) return;
            try
            {
                for (int i = 0; i < count; i++)
                {
                    IntPtr ptr = Marshal.ReadIntPtr(pCreds, i * IntPtr.Size);
                    NativeCredential cred = (NativeCredential)Marshal.PtrToStructure(ptr, typeof(NativeCredential));
                    if (cred.TargetName != IntPtr.Zero)
                    {
                        string targetName = Marshal.PtrToStringUni(cred.TargetName);
                        if (!String.IsNullOrEmpty(targetName))
                        {
                            CredDelete(targetName, CredTypeGeneric, 0);
                        }
                    }
                }
            }
            finally
            {
                CredFree(pCreds);
            }
        }
        catch (Exception error)
        {
            warnings.Add("\u767b\u5f55\u51ed\u636e\u6e05\u7406\uff1a" + error.Message);
        }
    }

    private static void ScheduleSelfDelete(string selfPath, string installDir)
    {
        string cmdExe = Path.Combine(Environment.SystemDirectory, "cmd.exe");
        ProcessStartInfo psi = new ProcessStartInfo(cmdExe);
        // Pass paths via environment variables so special characters (&, ^, %, spaces)
        // in user profile paths can never break command parsing.
        psi.Arguments =
            "/D /C \"ping 127.0.0.1 -n 3 >NUL & del /F /Q \"%READAMBER_UNINSTALL_EXE%\" >NUL 2>&1 & rmdir \"%READAMBER_INSTALL_DIR%\" >NUL 2>&1\"";
        psi.EnvironmentVariables["READAMBER_UNINSTALL_EXE"] = selfPath;
        psi.EnvironmentVariables["READAMBER_INSTALL_DIR"] = installDir;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WindowStyle = ProcessWindowStyle.Hidden;
        psi.WorkingDirectory = Path.GetTempPath();
        Process.Start(psi);
    }
}
