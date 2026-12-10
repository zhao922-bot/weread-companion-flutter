using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;

// Pure-Unicode Windows .lnk shortcut helper using native Shell COM
// (CLSID_ShellLink + IShellLinkW + IPersistFile). Unlike WScript.Shell, this
// never routes paths through the system ANSI codepage (CP_ACP), so shortcut
// filenames and targets containing Chinese or other Unicode characters work
// identically on English and non-Chinese Windows locales.
internal static class WindowsShortcut
{
    private const uint SlgpRawPath = 0x4;
    private const int StgmRead = 0x00000000;

    [ComImport]
    [Guid("00021401-0000-0000-C000-000000000046")]
    private class ShellLinkClass
    {
    }

    [ComImport]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    [Guid("000214F9-0000-0000-C000-000000000046")]
    private interface IShellLinkW
    {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszFile, int cch, IntPtr pfd, uint fFlags);
        void GetIDList(out IntPtr ppidl);
        void SetIDList(IntPtr pidl);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszName, int cch);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszDir, int cch);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string pszDir);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszArgs, int cch);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string pszArgs);
        void GetHotkey(out ushort pwHotkey);
        void SetHotkey(ushort wHotkey);
        void GetShowCmd(out int piShowCmd);
        void SetShowCmd(int iShowCmd);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder pszIconPath, int cch, out int piIcon);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string pszIconPath, int iIcon);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string pszPathRel, uint dwReserved);
        void Resolve(IntPtr hwnd, uint fFlags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string pszFile);
    }

    internal static void Create(
        string linkPath,
        string targetPath,
        string workingDirectory,
        string iconLocation)
    {
        string parent = Path.GetDirectoryName(linkPath);
        if (!String.IsNullOrEmpty(parent))
        {
            Directory.CreateDirectory(parent);
        }

        IShellLinkW link = (IShellLinkW)new ShellLinkClass();
        try
        {
            link.SetPath(targetPath);
            if (!String.IsNullOrEmpty(workingDirectory))
            {
                link.SetWorkingDirectory(workingDirectory);
            }
            if (!String.IsNullOrEmpty(iconLocation))
            {
                link.SetIconLocation(iconLocation, 0);
            }
            IPersistFile persist = (IPersistFile)link;
            persist.Save(linkPath, true);
        }
        finally
        {
            Marshal.FinalReleaseComObject(link);
        }
    }

    internal static string ReadTargetPath(string linkPath)
    {
        IShellLinkW link = (IShellLinkW)new ShellLinkClass();
        try
        {
            IPersistFile persist = (IPersistFile)link;
            persist.Load(linkPath, StgmRead);
            StringBuilder buffer = new StringBuilder(4096);
            link.GetPath(buffer, buffer.Capacity, IntPtr.Zero, 0);
            if (buffer.Length == 0)
            {
                link.GetPath(buffer, buffer.Capacity, IntPtr.Zero, SlgpRawPath);
            }
            return buffer.ToString();
        }
        finally
        {
            Marshal.FinalReleaseComObject(link);
        }
    }
}
