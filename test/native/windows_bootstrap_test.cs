using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;
using System.Threading;
using Microsoft.Win32;

internal static class WindowsBootstrapTest
{
    private sealed class PausedBundle : MemoryStream
    {
        internal readonly ManualResetEvent Entered = new ManualResetEvent(false);
        internal readonly ManualResetEvent Release = new ManualResetEvent(false);
        internal PausedBundle(byte[] data) : base(data) {}
        public override int Read(byte[] buffer, int offset, int count)
        {
            Entered.Set();
            if (!Release.WaitOne(10000)) throw new IOException("Test gate timed out");
            return base.Read(buffer, offset, count);
        }
        protected override void Dispose(bool disposing)
        {
            if (disposing) { Entered.Dispose(); Release.Dispose(); }
            base.Dispose(disposing);
        }
    }
    private static MemoryStream Bundle(params string[] paths)
    {
        var stream = new MemoryStream();
        using (var zip = new ZipArchive(stream, ZipArchiveMode.Create, true))
            foreach (string path in paths)
                using (var writer = new StreamWriter(zip.CreateEntry(path).Open()))
                    writer.Write("new:" + path);
        stream.Position = 0;
        return stream;
    }

    private static MemoryStream FakeUninstaller(string content)
    {
        return new MemoryStream(Encoding.UTF8.GetBytes(content));
    }

    private static void CreateShortcut(string linkPath, string targetPath)
    {
        WindowsShortcut.Create(linkPath, targetPath, Path.GetDirectoryName(targetPath), targetPath);
    }

    private static void Check(bool value, string message)
    {
        if (!value) throw new Exception(message);
    }

    private static void Fails(Action action)
    {
        try { action(); }
        catch (IOException) { return; }
        catch (InvalidDataException) { return; }
        catch (UnauthorizedAccessException) { return; }
        throw new Exception("Expected deployment failure");
    }

    [STAThread]
    private static int Main(string[] args)
    {
        try { return Run(args); }
        catch (Exception error)
        {
            Console.Error.WriteLine(error.GetType().FullName + ": " + error.Message);
            return 1;
        }
    }

    private static int Run(string[] args)
    {
        // The launcher passes an isolated directory inside its build folder.
        string root = Path.GetFullPath(args[0]);
        string target = Path.Combine(root, "application");
        Directory.CreateDirectory(Path.Combine(target, "data"));
        string app = Path.Combine(target, "weread_companion.exe");
        string data = Path.Combine(target, "data", "app.so");
        string personal = Path.Combine(target, "personal.txt");
        File.WriteAllText(app, "old-exe");
        File.WriteAllText(data, "old-data");
        File.WriteAllText(personal, "keep");

        // Real Windows sharing violation after two replacements, including a
        // newly created file and embedded uninstaller. All changes must roll back.
        using (var locked = File.Open(data, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
        using (var bundle = Bundle("weread_companion.exe", "fresh.txt", "data/app.so"))
        using (var uninst = FakeUninstaller("fake-uninstaller"))
            Fails(() => WindowsBootstrap.Deploy(bundle, target, uninst));
        Check(File.ReadAllText(app) == "old-exe", "Failed upgrade changed the executable");
        Check(File.ReadAllText(data) == "old-data", "Failed upgrade changed runtime data");
        Check(!File.Exists(Path.Combine(target, "fresh.txt")), "Failed upgrade left a new file");
        Check(!File.Exists(Path.Combine(target, WindowsBootstrap.UninstallerFileName)),
            "Failed upgrade left uninstaller");
        Check(!File.Exists(Path.Combine(target, WindowsBootstrap.ManifestFileName)),
            "Failed upgrade left manifest");
        Check(Directory.GetDirectories(root, ".readamber-update-*").Length == 0, "Rollback leaked staging");

        long installedBytes;
        using (var bundle = Bundle("weread_companion.exe", "fresh.txt", "data/app.so"))
        using (var uninst = FakeUninstaller("fake-uninstaller-v1"))
            installedBytes = WindowsBootstrap.Deploy(bundle, target, uninst);
        Check(installedBytes > 0, "Installed byte count must be positive");
        Check(File.ReadAllText(app) == "new:weread_companion.exe", "Retry did not update executable");
        Check(File.ReadAllText(data) == "new:data/app.so", "Retry did not update runtime");
        Check(File.ReadAllText(personal) == "keep", "Update removed unrelated files");
        Check(File.ReadAllText(Path.Combine(target, WindowsBootstrap.UninstallerFileName)) == "fake-uninstaller-v1",
            "Uninstaller was not deployed");
        Check(File.Exists(Path.Combine(target, WindowsBootstrap.ManifestFileName)),
            "Install manifest was not written");

        // Upgrade drops fresh.txt from the new zip; manifest must still track it for uninstall.
        using (var bundle = Bundle("weread_companion.exe", "data/app.so"))
        using (var uninst = FakeUninstaller("fake-uninstaller-v2"))
            WindowsBootstrap.Deploy(bundle, target, uninst);
        string manifestText = File.ReadAllText(Path.Combine(target, WindowsBootstrap.ManifestFileName));
        Check(manifestText.IndexOf("fresh.txt", StringComparison.OrdinalIgnoreCase) >= 0,
            "Upgrade manifest lost retired file entry");
        Check(File.ReadAllText(Path.Combine(target, WindowsBootstrap.UninstallerFileName)) == "fake-uninstaller-v2",
            "Uninstaller was not upgraded");

        foreach (string invalid in new[] { "../escape.txt", "data/../../escape.txt", "file:stream" })
        {
            File.WriteAllText(app, "unchanged");
            using (var bundle = Bundle("weread_companion.exe", invalid))
                Fails(() => WindowsBootstrap.Deploy(bundle, target));
            Check(File.ReadAllText(app) == "unchanged", "Invalid bundle was partly installed");
            Check(!File.Exists(Path.Combine(root, "escape.txt")), "Bundle escaped target");
        }
        using (var bundle = Bundle("weread_companion.exe", "WEREAD_COMPANION.EXE"))
            Fails(() => WindowsBootstrap.Deploy(bundle, target));
        Check(File.ReadAllText(app) == "unchanged", "Duplicate path was partly installed");

        using (var bundle = Bundle("weread_companion.exe", WindowsBootstrap.UninstallerFileName))
        using (var uninst = FakeUninstaller("dup"))
            Fails(() => WindowsBootstrap.Deploy(bundle, target, uninst));
        Check(File.ReadAllText(app) == "unchanged", "Duplicate uninstaller was partly installed");

        // A file/directory collision during publishing also rolls back.
        using (var bundle = Bundle("weread_companion.exe", "personal.txt/child"))
            Fails(() => WindowsBootstrap.Deploy(bundle, target));
        Check(File.ReadAllText(app) == "unchanged", "Path collision was not rolled back");
        Check(File.ReadAllText(personal) == "keep", "Path collision damaged existing file");
        Check(Directory.GetDirectories(root, ".readamber-update-*").Length == 0, "Deployment leaked staging");

        using (var bundle = Bundle("weread_companion.exe"))
        using (var paused = new PausedBundle(bundle.ToArray()))
        {
            Exception backgroundError = null;
            var worker = new Thread(() => {
                try { WindowsBootstrap.Deploy(paused, target); }
                catch (Exception error) { backgroundError = error; }
            });
            worker.IsBackground = true;
            worker.Start();
            try
            {
                Check(paused.Entered.WaitOne(5000), "First update never entered staging");
                using (var competing = Bundle("weread_companion.exe"))
                    Fails(() => WindowsBootstrap.Deploy(competing, target + Path.DirectorySeparatorChar));
                Check(File.ReadAllText(app) == "unchanged", "Competing update modified target");
                // Competing uninstall must also be rejected while update holds the mutex.
                Fails(() => WindowsUninstaller.Uninstall(new UninstallOptions { InstallDir = target }));
            }
            finally { paused.Release.Set(); Check(worker.Join(10000), "Update worker did not stop"); }
            Check(backgroundError == null, "First update failed after competing update was rejected");
        }
        Check(File.ReadAllText(app) == "new:weread_companion.exe", "First update did not finish");

        RunUninstallerTests(root, target, app, data, personal, installedBytes);
        Console.WriteLine("Windows deployment and uninstaller: rollback, retry, preservation, registry, shortcuts and cleanup passed.");
        return 0;
    }

    private static void RunUninstallerTests(
        string root, string target, string app, string data, string personal, long installedBytes)
    {
        string testRegKey = @"Software\ReadAmberTest\" + Guid.NewGuid().ToString("N");
        string shortcutsDir = Path.Combine(root, "shortcuts");
        Directory.CreateDirectory(shortcutsDir);
        string mainLink = Path.Combine(shortcutsDir, WindowsBootstrap.AppDisplayName + ".lnk");
        string legacyLink = Path.Combine(shortcutsDir, "WeRead Companion.lnk");
        string otherApp = Path.Combine(root, "other.exe");
        File.WriteAllText(otherApp, "other");
        string unrelatedLink = Path.Combine(shortcutsDir, "Other App.lnk");
        CreateShortcut(mainLink, app);
        CreateShortcut(legacyLink, app);
        CreateShortcut(unrelatedLink, otherApp);
        Check(String.Equals(WindowsShortcut.ReadTargetPath(mainLink), app, StringComparison.OrdinalIgnoreCase),
            "Unicode main shortcut target mismatch");

        // Regression test: characters outside both CP1252 (en-US) and CP936 (zh-CN)
        // must round-trip cleanly through IShellLinkW + IPersistFile.
        string crossLocaleDir = Path.Combine(root, "unicode_\u9605\u73c0_\ud55c\uae00");
        Directory.CreateDirectory(crossLocaleDir);
        string crossLocaleExe = Path.Combine(crossLocaleDir, "weread_companion.exe");
        File.WriteAllText(crossLocaleExe, "unicode-exe");
        string crossLocaleLink = Path.Combine(shortcutsDir, "\u9605\u73c0_\ud55c\uae00_ReadAmber.lnk");
        CreateShortcut(crossLocaleLink, crossLocaleExe);
        Check(File.Exists(crossLocaleLink), "Cross-locale Unicode shortcut was not created");
        Check(String.Equals(WindowsShortcut.ReadTargetPath(crossLocaleLink), crossLocaleExe,
            StringComparison.OrdinalIgnoreCase), "Cross-locale Unicode shortcut target mismatch");
        File.Delete(crossLocaleLink);

        string companyRoaming = Path.Combine(root, "roaming", "zhao922-bot");
        string roamingApp = Path.Combine(companyRoaming, "WeRead Companion");
        Directory.CreateDirectory(Path.Combine(roamingApp, "databases"));
        File.WriteAllText(Path.Combine(roamingApp, "databases", "weread_companion_account_1.db"), "db");
        File.WriteAllText(Path.Combine(roamingApp, "shared_preferences.json"), "{}");

        string companyLocal = Path.Combine(root, "local", "zhao922-bot");
        string localApp = Path.Combine(companyLocal, "WeRead Companion");
        string siblingApp = Path.Combine(companyLocal, "OtherTool");
        Directory.CreateDirectory(localApp);
        Directory.CreateDirectory(siblingApp);
        File.WriteAllText(Path.Combine(localApp, "cache.bin"), "cache");
        File.WriteAllText(Path.Combine(siblingApp, "keep.txt"), "sibling");

        string docsDir = Path.Combine(root, "docs");
        Directory.CreateDirectory(docsDir);
        string ownedMd = Path.Combine(docsDir, "\u5fae\u4fe1\u8bfb\u4e66\u7b14\u8bb0_1700000000.md");
        string ownedCard = Path.Combine(docsDir, "weread_card_1700000000_1.png");
        string ownedBackup = Path.Combine(docsDir, "readamber_backup_20261210_111500.json");
        string ownedShare = Path.Combine(docsDir, "readamber_share_summary.md");
        string ownedStaging = Path.Combine(docsDir, ".weread-export-abc");
        string unrelatedDoc = Path.Combine(docsDir, "my_resume.docx");
        File.WriteAllText(ownedMd, "md");
        File.WriteAllText(ownedCard, "png");
        File.WriteAllText(ownedBackup, "{}");
        File.WriteAllText(ownedShare, "md");
        Directory.CreateDirectory(ownedStaging);
        File.WriteAllText(Path.Combine(ownedStaging, "tmp"), "tmp");
        File.WriteAllText(unrelatedDoc, "keep");

        string uninstPath = Path.Combine(target, WindowsBootstrap.UninstallerFileName);

        try
        {
            WindowsBootstrap.RegisterUninstaller(
                testRegKey, target, app, uninstPath, "2.10.1", installedBytes);
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(testRegKey))
            {
                Check(key != null, "Uninstall registry key was not created");
                Check((string)key.GetValue("DisplayName") == WindowsBootstrap.AppDisplayName, "Wrong DisplayName");
                Check((string)key.GetValue("DisplayVersion") == "2.10.1", "Wrong DisplayVersion");
                Check((string)key.GetValue("InstallLocation") == target, "Wrong InstallLocation");
                Check((string)key.GetValue("UninstallString") == "\"" + uninstPath + "\"", "Wrong UninstallString");
                Check((string)key.GetValue("QuietUninstallString") == "\"" + uninstPath + "\" --quiet",
                    "Wrong QuietUninstallString");
                Check((int)key.GetValue("NoModify") == 1, "NoModify missing");
                Check((int)key.GetValue("NoRepair") == 1, "NoRepair missing");
            }

            // Locked file must abort uninstall before touching shortcuts or registry.
            using (var locked = File.Open(data, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
            {
                Fails(() => WindowsUninstaller.Uninstall(new UninstallOptions
                {
                    InstallDir = target,
                    ShortcutsDir = shortcutsDir,
                    RegistryKeyPath = testRegKey
                }));
            }
            Check(File.Exists(app), "Failed uninstall removed executable");
            Check(File.Exists(mainLink), "Failed uninstall removed shortcut");
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(testRegKey))
                Check(key != null, "Failed uninstall removed registry key");

            // Refuse root directory or empty non-install directory.
            Fails(() => WindowsUninstaller.Uninstall(new UninstallOptions
            {
                InstallDir = Path.GetPathRoot(root)
            }));
            string emptyDir = Path.Combine(root, "not-an-install");
            Directory.CreateDirectory(emptyDir);
            Fails(() => WindowsUninstaller.Uninstall(new UninstallOptions
            {
                InstallDir = emptyDir
            }));

            // Uninstall WITHOUT purging user data (and with SelfExecutablePath inside target):
            // removes app, shortcuts, registry, retired fresh.txt; preserves personal.txt & user data.
            UninstallResult keepDataResult = WindowsUninstaller.Uninstall(new UninstallOptions
            {
                InstallDir = target,
                ShortcutsDir = shortcutsDir,
                RegistryKeyPath = testRegKey,
                SelfExecutablePath = uninstPath,
                PurgeUserData = false,
                PurgeCredentials = false,
                UserDataDirs = new List<string> { roamingApp, localApp },
                ExportDirs = new List<string> { docsDir }
            });
            Check(keepDataResult.NeedsDeferredSelfDelete, "Expected deferred self delete when running from install dir");
            Check(!File.Exists(app), "Uninstall did not delete executable");
            Check(!File.Exists(data), "Uninstall did not delete data/app.so");
            Check(!Directory.Exists(Path.Combine(target, "data")), "Uninstall left empty data dir");
            Check(!File.Exists(Path.Combine(target, "fresh.txt")), "Uninstall did not delete retired file");
            Check(!File.Exists(Path.Combine(target, WindowsBootstrap.ManifestFileName)), "Uninstall left manifest");
            Check(File.Exists(uninstPath), "Deferred self-delete unexpectedly removed running uninstaller inline");
            Check(File.Exists(personal), "Uninstall deleted unrelated personal file inside install dir");
            Check(!File.Exists(mainLink), "Uninstall left Start Menu shortcut");
            Check(!File.Exists(legacyLink), "Uninstall left legacy shortcut");
            Check(File.Exists(unrelatedLink), "Uninstall deleted unrelated shortcut");
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(testRegKey))
                Check(key == null, "Uninstall left registry key");
            Check(Directory.Exists(roamingApp), "Keep-data uninstall deleted roaming user data");
            Check(File.Exists(ownedBackup), "Keep-data uninstall deleted backup file");

            // Clean install (no unrelated personal.txt) + PurgeUserData = true:
            // deletes entire install directory, roamingApp (+ empty parent), localApp (keeps sibling!),
            // and owned export files (keeps unrelatedDoc!).
            string cleanTarget = Path.Combine(root, "clean-install");
            using (var bundle = Bundle("weread_companion.exe", "data/app.so"))
            using (var uninst = FakeUninstaller("fake-uninst"))
                WindowsBootstrap.Deploy(bundle, cleanTarget, uninst);
            UninstallResult purgeResult = WindowsUninstaller.Uninstall(new UninstallOptions
            {
                InstallDir = cleanTarget,
                ShortcutsDir = shortcutsDir,
                RegistryKeyPath = null,
                SelfExecutablePath = null,
                PurgeUserData = true,
                PurgeCredentials = false,
                UserDataDirs = new List<string> { roamingApp, localApp },
                ExportDirs = new List<string> { docsDir }
            });
            Check(!purgeResult.NeedsDeferredSelfDelete, "Unexpected deferred self delete");
            Check(purgeResult.InstallDirRemoved, "Empty install directory was not removed");
            Check(!Directory.Exists(cleanTarget), "Clean install directory remained after uninstall");
            Check(!Directory.Exists(roamingApp), "Purge did not delete roaming app data");
            Check(!Directory.Exists(companyRoaming), "Purge left empty company roaming parent");
            Check(!Directory.Exists(localApp), "Purge did not delete local cache dir");
            Check(Directory.Exists(siblingApp), "Purge deleted sibling app folder");
            Check(!File.Exists(ownedMd), "Purge left exported markdown");
            Check(!File.Exists(ownedCard), "Purge left exported card");
            Check(!File.Exists(ownedBackup), "Purge left backup json");
            Check(!File.Exists(ownedShare), "Purge left share temp file");
            Check(!Directory.Exists(ownedStaging), "Purge left export staging dir");
            Check(File.Exists(unrelatedDoc), "Purge deleted unrelated user document");

            // Fallback uninstall when manifest is absent (legacy install without manifest).
            string legacyTarget = Path.Combine(root, "legacy-install");
            Directory.CreateDirectory(Path.Combine(legacyTarget, "data"));
            File.WriteAllText(Path.Combine(legacyTarget, "weread_companion.exe"), "exe");
            File.WriteAllText(Path.Combine(legacyTarget, "flutter_windows.dll"), "dll");
            File.WriteAllText(Path.Combine(legacyTarget, "data", "app.so"), "so");
            File.WriteAllText(Path.Combine(legacyTarget, "keep_me.txt"), "keep");
            WindowsUninstaller.Uninstall(new UninstallOptions
            {
                InstallDir = legacyTarget,
                PurgeUserData = false,
                PurgeCredentials = false
            });
            Check(!File.Exists(Path.Combine(legacyTarget, "weread_companion.exe")), "Fallback uninstall missed exe");
            Check(!File.Exists(Path.Combine(legacyTarget, "flutter_windows.dll")), "Fallback uninstall missed dll");
            Check(!Directory.Exists(Path.Combine(legacyTarget, "data")), "Fallback uninstall missed data dir");
            Check(File.Exists(Path.Combine(legacyTarget, "keep_me.txt")), "Fallback uninstall deleted unrelated file");
        }
        finally
        {
            Registry.CurrentUser.DeleteSubKeyTree(testRegKey, false);
            try { Registry.CurrentUser.DeleteSubKey(@"Software\ReadAmberTest", false); }
            catch (Exception) { }
        }
    }
}
