using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

// A per-user self-extracting bundle built with the Windows .NET Framework
// compiler. --extract <directory> validates deployment without launching the
// app or changing the user's shortcuts or registry.
internal static class WindowsBootstrap
{
    internal const string AppDisplayName = "\u9605\u73c0 ReadAmber";
    internal const string ManifestFileName = ".readamber-manifest.txt";
    internal const string UninstallerFileName = "uninstall.exe";
    internal const string UninstallRegistrySubKey =
        @"Software\Microsoft\Windows\CurrentVersion\Uninstall\ReadAmber";

    [STAThread]
    private static int Main(string[] args)
    {
        bool extractOnly = args.Length == 2 && args[0] == "--extract";
        try
        {
            string target = Path.GetFullPath(extractOnly ? args[1] : Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Programs", "WeReadCompanion"));
            string app = Path.Combine(target, "weread_companion.exe");
            foreach (Process running in Process.GetProcessesByName("weread_companion"))
            {
                using (running)
                {
                    string runningPath = null;
                    try { runningPath = running.MainModule.FileName; }
                    catch (System.ComponentModel.Win32Exception) { continue; }
                    catch (InvalidOperationException) { continue; }
                    if (String.Equals(runningPath, app,
                            StringComparison.OrdinalIgnoreCase))
                        throw new IOException("Please close ReadAmber before updating.");
                }
            }
            Assembly self = Assembly.GetExecutingAssembly();
            long installedBytes;
            bool hasUninstaller;
            using (Stream input = self.GetManifestResourceStream("application.zip"))
            using (Stream uninstaller = self.GetManifestResourceStream(UninstallerFileName))
            {
                hasUninstaller = uninstaller != null;
                installedBytes = Deploy(input, target, uninstaller);
            }
            if (extractOnly) return 0;
            dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell"));
            string shortcuts = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
            dynamic shortcut = shell.CreateShortcut(Path.Combine(shortcuts, AppDisplayName + ".lnk"));
            shortcut.TargetPath = app;
            shortcut.WorkingDirectory = target;
            shortcut.IconLocation = app;
            shortcut.Save();
            // Remove only our legacy shortcut, after its replacement is saved.
            string legacyLink = Path.Combine(shortcuts, "WeRead Companion.lnk");
            if (File.Exists(legacyLink))
            {
                dynamic legacyShortcut = shell.CreateShortcut(legacyLink);
                if (String.Equals((string)legacyShortcut.TargetPath, app,
                        StringComparison.OrdinalIgnoreCase)) File.Delete(legacyLink);
            }
            if (hasUninstaller)
            {
                RegisterUninstaller(
                    UninstallRegistrySubKey,
                    target,
                    app,
                    Path.Combine(target, UninstallerFileName),
                    ReadDisplayVersion(self),
                    installedBytes);
            }
            Process.Start(new ProcessStartInfo(app) { WorkingDirectory = target, UseShellExecute = true });
            return 0;
        }
        catch (Exception error)
        {
            if (extractOnly) Console.Error.WriteLine(error);
            else MessageBox.Show(error.Message, AppDisplayName, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    internal static string ReadDisplayVersion(Assembly assembly)
    {
        object[] attrs = assembly.GetCustomAttributes(typeof(AssemblyFileVersionAttribute), false);
        if (attrs != null && attrs.Length > 0)
        {
            string raw = ((AssemblyFileVersionAttribute)attrs[0]).Version;
            if (!String.IsNullOrEmpty(raw))
            {
                string[] parts = raw.Split('.');
                if (parts.Length >= 3)
                    return parts[0] + "." + parts[1] + "." + parts[2];
                return raw;
            }
        }
        return "0.0.0";
    }

    internal static void RegisterUninstaller(
        string subKeyPath,
        string target,
        string appExe,
        string uninstallExe,
        string displayVersion,
        long installedBytes)
    {
        int estimatedKb = (int)Math.Max(1L, Math.Min(Int32.MaxValue, (installedBytes + 1023L) / 1024L));
        using (RegistryKey key = Registry.CurrentUser.CreateSubKey(subKeyPath))
        {
            if (key == null)
                throw new IOException("Unable to register Windows uninstall entry.");
            key.SetValue("DisplayName", AppDisplayName, RegistryValueKind.String);
            key.SetValue("DisplayVersion", displayVersion, RegistryValueKind.String);
            key.SetValue("Publisher", "zhao922-bot", RegistryValueKind.String);
            key.SetValue("DisplayIcon", appExe + ",0", RegistryValueKind.String);
            key.SetValue("InstallLocation", target, RegistryValueKind.String);
            key.SetValue("UninstallString", "\"" + uninstallExe + "\"", RegistryValueKind.String);
            key.SetValue("QuietUninstallString", "\"" + uninstallExe + "\" --quiet", RegistryValueKind.String);
            key.SetValue("EstimatedSize", estimatedKb, RegistryValueKind.DWord);
            key.SetValue("NoModify", 1, RegistryValueKind.DWord);
            key.SetValue("NoRepair", 1, RegistryValueKind.DWord);
        }
    }

    // Stage the complete archive first. A locked file or failed replacement
    // must not leave an installation containing files from two releases.
    internal static void Deploy(Stream input, string target)
    {
        Deploy(input, target, null);
    }

    internal static long Deploy(Stream input, string target, Stream uninstaller)
    {
        target = Path.GetFullPath(target);
        string identity;
        using (var hash = SHA256.Create())
            identity = BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(
                target.TrimEnd(Path.DirectorySeparatorChar).ToUpperInvariant()))).Replace("-", "");
        using (var mutex = new Mutex(false, "Local\\ReadAmber.Install." + identity))
        {
            bool acquired = false;
            try
            {
                try { acquired = mutex.WaitOne(0); }
                catch (AbandonedMutexException) { acquired = true; }
                if (!acquired) throw new IOException("Another ReadAmber update is in progress.");
                return DeployLocked(input, target, uninstaller);
            }
            finally { if (acquired) mutex.ReleaseMutex(); }
        }
    }

    private static long DeployLocked(Stream input, string target, Stream uninstaller)
    {
        string prefix = target.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        string parent = Path.GetDirectoryName(target.TrimEnd(Path.DirectorySeparatorChar));
        if (String.IsNullOrEmpty(parent)) throw new IOException("Choose an application directory.");
        string staging = Path.Combine(parent, ".readamber-update-" + Guid.NewGuid().ToString("N"));
        var paths = new List<string>();
        var manifestEntries = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var completed = new List<Tuple<string, string>>();
        bool preserveBackup = false;
        long totalBytes = 0;
        try
        {
            Directory.CreateDirectory(staging);
            var unique = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            using (ZipArchive archive = new ZipArchive(input, ZipArchiveMode.Read, true))
            {
                foreach (ZipArchiveEntry entry in archive.Entries)
                {
                    if (Path.IsPathRooted(entry.FullName) || entry.FullName.Contains(":"))
                        throw new InvalidDataException("Invalid path in application bundle.");
                    string destination = Path.GetFullPath(Path.Combine(target, entry.FullName));
                    if (!destination.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidDataException("Invalid path in application bundle.");
                    if (String.IsNullOrEmpty(entry.Name)) continue;
                    if (!unique.Add(destination)) throw new InvalidDataException("Duplicate bundle path.");
                    string staged = Path.Combine(staging, paths.Count.ToString() + ".new");
                    entry.ExtractToFile(staged);
                    totalBytes += new FileInfo(staged).Length;
                    paths.Add(destination);
                    manifestEntries.Add(destination.Substring(prefix.Length));
                }
            }
            if (uninstaller != null)
            {
                string uninstallerDest = Path.GetFullPath(Path.Combine(target, UninstallerFileName));
                if (!unique.Add(uninstallerDest))
                    throw new InvalidDataException("Duplicate bundle path.");
                string staged = Path.Combine(staging, paths.Count.ToString() + ".new");
                using (FileStream output = File.Create(staged))
                    uninstaller.CopyTo(output);
                totalBytes += new FileInfo(staged).Length;
                paths.Add(uninstallerDest);
                manifestEntries.Add(UninstallerFileName);
            }
            // Merge any still-present entries from a prior manifest so future
            // uninstalls also clean up files retired across upgrades.
            string manifestDest = Path.GetFullPath(Path.Combine(target, ManifestFileName));
            if (File.Exists(manifestDest))
            {
                foreach (string rawLine in File.ReadAllLines(manifestDest, Encoding.UTF8))
                {
                    string rel = rawLine.Trim();
                    if (String.IsNullOrEmpty(rel) || Path.IsPathRooted(rel) || rel.Contains(":"))
                        continue;
                    string candidate = Path.GetFullPath(Path.Combine(target, rel));
                    if (candidate.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) &&
                        File.Exists(candidate))
                    {
                        manifestEntries.Add(candidate.Substring(prefix.Length));
                    }
                }
            }
            if (unique.Add(manifestDest))
            {
                manifestEntries.Add(ManifestFileName);
                var ordered = new List<string>(manifestEntries);
                ordered.Sort(StringComparer.OrdinalIgnoreCase);
                string stagedManifest = Path.Combine(staging, paths.Count.ToString() + ".new");
                File.WriteAllLines(stagedManifest, ordered.ToArray(), new UTF8Encoding(false));
                totalBytes += new FileInfo(stagedManifest).Length;
                paths.Add(manifestDest);
            }
            for (int i = 0; i < paths.Count; i++)
            {
                string destination = paths[i];
                string staged = Path.Combine(staging, i.ToString() + ".new");
                Directory.CreateDirectory(Path.GetDirectoryName(destination));
                string backup = null;
                if (File.Exists(destination))
                {
                    backup = Path.Combine(staging, i.ToString() + ".old");
                    File.Replace(staged, destination, backup);
                }
                else File.Move(staged, destination);
                completed.Add(Tuple.Create(destination, backup));
            }
            return totalBytes;
        }
        catch (Exception original)
        {
            var errors = new List<Exception> { original };
            for (int i = completed.Count - 1; i >= 0; i--)
            {
                try
                {
                    var item = completed[i];
                    if (item.Item2 == null) File.Delete(item.Item1);
                    else if (File.Exists(item.Item1)) File.Replace(item.Item2, item.Item1, null);
                    else File.Move(item.Item2, item.Item1);
                }
                catch (Exception rollback) { errors.Add(rollback); }
            }
            if (errors.Count > 1)
            {
                preserveBackup = true;
                throw new AggregateException("Update and rollback failed. Recovery files: " + staging, errors);
            }
            throw;
        }
        finally
        {
            if (!preserveBackup && Directory.Exists(staging))
            {
                try { Directory.Delete(staging, true); }
                catch (IOException) { Console.Error.WriteLine("Temporary update files remain: " + staging); }
                catch (UnauthorizedAccessException) { Console.Error.WriteLine("Temporary update files remain: " + staging); }
            }
        }
    }
}
