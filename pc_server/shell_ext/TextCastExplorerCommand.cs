using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using System.Text.Json;

namespace TextCastShellExt
{
    public enum EXPCMDSTATE : uint
    {
        ECS_ENABLED = 0x0,
        ECS_DISABLED = 0x1,
        ECS_HIDDEN = 0x2,
        ECS_CHECKBOX = 0x4,
        ECS_CHECKED = 0x8,
        ECS_RADIOCHECK = 0x10
    }

    public enum EXPCMDFLAGS : uint
    {
        ECF_DEFAULT = 0x0,
        ECF_HASSUBCOMMANDS = 0x1,
        ECF_HASSPLITBUTTON = 0x2,
        ECF_HIDELABEL = 0x4,
        ECF_ISSEPARATOR = 0x8,
        ECF_HASLUASHIELD = 0x10,
        ECF_SEPARATORBEFORE = 0x20,
        ECF_SEPARATORAFTER = 0x40,
        ECF_ISDROPDOWN = 0x80,
        ECF_TOGGLEABLE = 0x100,
        ECF_AUTOMENUICONS = 0x200
    }

    public enum SIGDN : uint
    {
        SIGDN_FILESYSPATH = 0x80058000
    }

    [ComImport]
    [Guid("43826d1e-e718-42ee-bc55-a1e261c37bfe")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IShellItem
    {
        void BindToHandler(IBindCtx pbc, [In] ref Guid bhid, [In] ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(SIGDN sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }

    [ComImport]
    [Guid("b63ea76d-1f85-456f-a19c-48159efa858b")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IShellItemArray
    {
        void BindToHandler(IBindCtx pbc, [In] ref Guid bhid, [In] ref Guid riid, out IntPtr ppvOut);
        void GetPropertyStore(int flags, [In] ref Guid riid, out IntPtr ppv);
        void GetPropertyDescriptionList([In] ref Guid keyType, [In] ref Guid riid, out IntPtr ppv);
        void GetAttributes(int attribFlags, uint sfgaoMask, out uint psfgaoAttribs);
        void GetCount(out uint pdwNumItems);
        void GetItemAt(uint dwIndex, out IShellItem ppsi);
        void EnumItems(out IntPtr ppenumShellItems);
    }

    [ComImport]
    [Guid("a08ce4d0-fa25-44ab-b57c-c7b1c323e0b9")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IExplorerCommand
    {
        [PreserveSig]
        int GetTitle(IShellItemArray psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);

        [PreserveSig]
        int GetIcon(IShellItemArray psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string ppszIcon);

        [PreserveSig]
        int GetToolTip(IShellItemArray psiItemArray, [MarshalAs(UnmanagedType.LPWStr)] out string ppszInfotip);

        [PreserveSig]
        int GetCanonicalName(out Guid pguidCommandName);

        [PreserveSig]
        int GetState(IShellItemArray psiItemArray, [MarshalAs(UnmanagedType.Bool)] bool fOkToBeSlow, out EXPCMDSTATE pCmdState);

        [PreserveSig]
        int Invoke(IShellItemArray psiItemArray, IBindCtx pbc);

        [PreserveSig]
        int GetFlags(out EXPCMDFLAGS pFlags);

        [PreserveSig]
        int EnumSubCommands(out IntPtr ppEnum);
    }

    [ComVisible(true)]
    [Guid("7F3A1D2B-8C4E-4B6A-9E12-5D8A3C7B9E01")]
    [ClassInterface(ClassInterfaceType.None)]
    public class TextCastExplorerCommand : IExplorerCommand
    {
        private const int S_OK = 0;
        private const int E_NOTIMPL = unchecked((int)0x80004001);
        private const int IpcPort = 8767;

        private static readonly Guid CanonicalGuid = new Guid("7F3A1D2B-8C4E-4B6A-9E12-5D8A3C7B9E02");

        private static string GetExePath()
        {
            string dllDir = Path.GetDirectoryName(typeof(TextCastExplorerCommand).Assembly.Location) ?? "";

            // 1. Dynamic path written by clipboard_server.exe on startup (works from any folder/PC)
            try
            {
                string[] pathHints =
                {
                    Path.Combine(dllDir, "exe_path.txt"),
                    Path.GetFullPath(Path.Combine(dllDir, "..", "..", "exe_path.txt"))
                };
                foreach (var hint in pathHints)
                {
                    if (File.Exists(hint))
                    {
                        string saved = File.ReadAllText(hint).Trim();
                        if (!string.IsNullOrEmpty(saved) && File.Exists(saved))
                            return saved;
                    }
                }
            }
            catch { }

            // 2. Relative fallbacks (repo layout or packaged layout)
            string candidate = Path.GetFullPath(Path.Combine(dllDir, "..", "..", "dist", "clipboard_server.exe"));
            if (File.Exists(candidate))
                return candidate;
            string sibling = Path.Combine(dllDir, "clipboard_server.exe");
            if (File.Exists(sibling))
                return sibling;
            return candidate;
        }

        private static string GetIconPath()
        {
            string exe = GetExePath();
            if (File.Exists(exe))
                return exe + ",0";
            string dllDir = Path.GetDirectoryName(typeof(TextCastExplorerCommand).Assembly.Location) ?? "";
            string ico = Path.GetFullPath(Path.Combine(dllDir, "..", "..", "icon.ico"));
            if (File.Exists(ico))
                return ico + ",0";
            return null;
        }

        public int GetTitle(IShellItemArray psiItemArray, out string ppszName)
        {
            ppszName = "Send with TextCast";
            return S_OK;
        }

        public int GetIcon(IShellItemArray psiItemArray, out string ppszIcon)
        {
            ppszIcon = GetIconPath();
            return ppszIcon != null ? S_OK : E_NOTIMPL;
        }

        public int GetToolTip(IShellItemArray psiItemArray, out string ppszInfotip)
        {
            ppszInfotip = "Send selected files or folders to Phone with TextCast";
            return S_OK;
        }

        public int GetCanonicalName(out Guid pguidCommandName)
        {
            pguidCommandName = CanonicalGuid;
            return S_OK;
        }

        public int GetState(IShellItemArray psiItemArray, bool fOkToBeSlow, out EXPCMDSTATE pCmdState)
        {
            pCmdState = EXPCMDSTATE.ECS_ENABLED;
            return S_OK;
        }

        public int GetFlags(out EXPCMDFLAGS pFlags)
        {
            pFlags = EXPCMDFLAGS.ECF_DEFAULT;
            return S_OK;
        }

        public int EnumSubCommands(out IntPtr ppEnum)
        {
            ppEnum = IntPtr.Zero;
            return E_NOTIMPL;
        }

        public int Invoke(IShellItemArray psiItemArray, IBindCtx pbc)
        {
            try
            {
                var paths = new List<string>();
                if (psiItemArray != null)
                {
                    psiItemArray.GetCount(out uint count);
                    for (uint i = 0; i < count; i++)
                    {
                        psiItemArray.GetItemAt(i, out IShellItem item);
                        if (item != null)
                        {
                            try
                            {
                                item.GetDisplayName(SIGDN.SIGDN_FILESYSPATH, out string path);
                                if (!string.IsNullOrEmpty(path))
                                    paths.Add(path);
                            }
                            finally
                            {
                                Marshal.ReleaseComObject(item);
                            }
                        }
                    }
                }

                if (paths.Count == 0)
                    return S_OK;

                if (TrySendViaIpc(paths))
                    return S_OK;

                string exe = GetExePath();
                if (File.Exists(exe))
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = exe,
                        UseShellExecute = false,
                        CreateNoWindow = true,
                        WorkingDirectory = Path.GetDirectoryName(exe) ?? ""
                    };
                    foreach (var p in paths)
                    {
                        psi.ArgumentList.Add(p);
                    }
                    Process.Start(psi);
                }
            }
            catch
            {
                // Avoid propagating unhandled managed exceptions back across COM boundary.
            }

            return S_OK;
        }

        private static bool TrySendViaIpc(List<string> paths)
        {
            try
            {
                using var client = new TcpClient();
                var connectTask = client.ConnectAsync("127.0.0.1", IpcPort);
                if (!connectTask.Wait(1500))
                    return false;

                using var stream = client.GetStream();
                stream.WriteTimeout = 2000;
                stream.ReadTimeout = 2000;

                var payload = JsonSerializer.Serialize(new { cmd = "SEND_FILES", paths });
                byte[] bytes = Encoding.UTF8.GetBytes(payload + "\n");
                stream.Write(bytes, 0, bytes.Length);
                stream.Flush();

                byte[] buf = new byte[256];
                _ = stream.Read(buf, 0, buf.Length);
                return true;
            }
            catch
            {
                return false;
            }
        }
    }
}
