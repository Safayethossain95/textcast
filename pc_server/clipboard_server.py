import asyncio
import json
import os
import socket
import subprocess
import sys
import threading
import time
import winreg
import pyperclip
import websockets
from datetime import datetime
from PIL import Image, ImageDraw
import pystray
import tkinter as tk
from tkinter import ttk, messagebox, filedialog
import traceback
import struct
import hashlib
import ctypes
from ctypes import wintypes

# Hide console window if run as packaged console exe
try:
    _console_hwnd = ctypes.windll.kernel32.GetConsoleWindow()
    if _console_hwnd and "--console" not in sys.argv:
        ctypes.windll.user32.ShowWindow(_console_hwnd, 0)  # SW_HIDE
except Exception:
    pass

# ---------------------------------------------------------
# Binary Transfer Protocol Helpers (17-byte Frame Header)
# [0x46 (1B)][transferIdHash (4B uint32 BE)][fileIndex (4B uint32 BE)][chunkIndex (4B uint32 BE)][payloadLength (4B uint32 BE)][Raw Bytes]
# ---------------------------------------------------------

def unpack_chunk(data: bytes):
    if len(data) < 17 or data[0] != 0x46:
        return None
    magic, tid_hash, file_idx, chunk_idx, payload_len = struct.unpack("!BIIII", data[:17])
    payload = data[17:17 + payload_len]
    return tid_hash, file_idx, chunk_idx, payload

def pack_chunk(tid_hash: int, file_idx: int, chunk_idx: int, payload: bytes) -> bytes:
    header = struct.pack("!BIIII", 0x46, tid_hash, file_idx, chunk_idx, len(payload))
    return header + payload

def hash_transfer_id(id_str: str) -> int:
    h = 5381
    for char in id_str:
        h = (((h << 5) + h) + ord(char)) & 0xFFFFFFFF
    return h

# Crash logging helper
def log_exception(exc_type, exc_value, exc_tb):
    try:
        log_dir = os.path.dirname(os.path.abspath(sys.argv[0])) if getattr(sys, "frozen", False) else os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(log_dir, "textcast_debug.log"), "a", encoding="utf-8") as f:
            f.write(f"\n--- Exception at {datetime.now()} ---\n")
            traceback.print_exception(exc_type, exc_value, exc_tb, file=f)
    except Exception:
        pass

sys.excepthook = log_exception

# Redirect stdout/stderr when built with PyInstaller --noconsole
if sys.stdout is None:
    sys.stdout = open(os.devnull, "w")
if sys.stderr is None:
    sys.stderr = open(os.devnull, "w")

WS_PORT = 8765
DISCOVERY_PORT = 8766
IPC_PORT = 8767
REG_RUN_KEY = r"Software\Microsoft\Windows\CurrentVersion\Run"
APP_REG_NAME = "TextCast"
REG_SHELL_FILE_KEY = r"Software\Classes\*\shell\TextCast"
REG_SHELL_DIR_KEY = r"Software\Classes\Directory\shell\TextCast"


def get_local_ip() -> str:
    """Detect the active local IPv4 address using UDP socket routing check."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
    except Exception:
        try:
            ip = socket.gethostbyname(socket.gethostname())
        except Exception:
            ip = "127.0.0.1"
    finally:
        s.close()
    return ip


def get_executable_command() -> str:
    """Get command to launch this app, whether packaged as exe or run from python."""
    if getattr(sys, "frozen", False):
        return f'"{os.path.abspath(sys.executable)}"'
    else:
        python_exe = os.path.abspath(sys.executable)
        pythonw = os.path.join(os.path.dirname(python_exe), "pythonw.exe")
        if os.path.exists(pythonw):
            python_exe = pythonw
        script_path = os.path.abspath(__file__)
        return f'"{python_exe}" "{script_path}"'


def get_context_menu_command() -> str:
    """Command invoked when user clicks 'Send to Phone with TextCast' in File Explorer."""
    return f'{get_executable_command()} "%1"'


def is_autostart_enabled() -> bool:
    """Check if TextCast is registered in Windows Startup registry."""
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, REG_RUN_KEY, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, APP_REG_NAME)
            return bool(val)
    except FileNotFoundError:
        return False
    except Exception:
        return False


def set_autostart(enable: bool) -> bool:
    """Enable or disable TextCast running on Windows startup."""
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, REG_RUN_KEY, 0, winreg.KEY_ALL_ACCESS) as key:
            if enable:
                cmd = f"{get_executable_command()} --hidden"
                winreg.SetValueEx(key, APP_REG_NAME, 0, winreg.REG_SZ, cmd)
            else:
                try:
                    winreg.DeleteValue(key, APP_REG_NAME)
                except FileNotFoundError:
                    pass
        return True
    except Exception as e:
        print(f"Error updating startup registry: {e}")
        return False


def get_sendto_shortcut_path() -> str:
    """Path to the TextCast shortcut inside Windows SendTo folder."""
    appdata = os.environ.get("APPDATA", os.path.join(os.path.expanduser("~"), "AppData", "Roaming"))
    return os.path.join(appdata, "Microsoft", "Windows", "SendTo", "TextCast (Send to Phone).lnk")


def is_sendto_enabled() -> bool:
    """Check if TextCast shortcut exists in the Windows SendTo folder."""
    return os.path.exists(get_sendto_shortcut_path())


def set_sendto_shortcut(enable: bool) -> bool:
    """Create or remove the TextCast shortcut in the Windows SendTo folder."""
    lnk_path = get_sendto_shortcut_path()
    try:
        if not enable:
            if os.path.exists(lnk_path):
                os.remove(lnk_path)
            return True

        os.makedirs(os.path.dirname(lnk_path), exist_ok=True)
        if getattr(sys, "frozen", False):
            target = os.path.abspath(sys.executable)
            arguments = ""
            workdir = os.path.dirname(target)
            icon_loc = f"{target},0"
        else:
            python_exe = os.path.abspath(sys.executable)
            pythonw = os.path.join(os.path.dirname(python_exe), "pythonw.exe")
            target = pythonw if os.path.exists(pythonw) else python_exe
            script_path = os.path.abspath(__file__)
            arguments = f'"{script_path}"'
            workdir = os.path.dirname(script_path)
            ico_path = os.path.join(workdir, "icon.ico")
            icon_loc = f"{ico_path},0" if os.path.exists(ico_path) else f"{target},0"

        def _ps_quote(s: str) -> str:
            return s.replace("'", "''")

        ps_script = (
            "$ws = New-Object -ComObject WScript.Shell; "
            f"$s = $ws.CreateShortcut('{_ps_quote(lnk_path)}'); "
            f"$s.TargetPath = '{_ps_quote(target)}'; "
            f"$s.Arguments = '{_ps_quote(arguments)}'; "
            f"$s.WorkingDirectory = '{_ps_quote(workdir)}'; "
            f"$s.IconLocation = '{_ps_quote(icon_loc)}'; "
            "$s.Description = 'Send files or folders to Phone with TextCast'; "
            "$s.Save()"
        )
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        subprocess.run(
            ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_script],
            check=True,
            creationflags=creationflags,
        )
        return os.path.exists(lnk_path)
    except Exception as e:
        print(f"Error updating SendTo shortcut: {e}")
        return False


def is_context_menu_enabled() -> bool:
    """Check if 'Send to Phone with TextCast' is in Windows Explorer context menu or SendTo."""
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, REG_SHELL_FILE_KEY, 0, winreg.KEY_READ) as key:
            val, _ = winreg.QueryValueEx(key, "")
            if val:
                return True
    except FileNotFoundError:
        pass
    except Exception:
        pass
    return is_sendto_enabled()


def set_context_menu(enable: bool) -> bool:
    """Add or remove 'Send to Phone with TextCast' in Explorer context menu and SendTo folder."""
    cmd = get_context_menu_command()
    icon_path = (
        os.path.abspath(sys.executable)
        if getattr(sys, "frozen", False)
        else os.path.join(os.path.dirname(os.path.abspath(__file__)), "icon.ico")
    )

    ok = True
    targets = [REG_SHELL_FILE_KEY, REG_SHELL_DIR_KEY]
    for key_path in targets:
        try:
            if enable:
                with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path) as k:
                    winreg.SetValueEx(k, "", 0, winreg.REG_SZ, "Send to Phone with TextCast")
                    if os.path.exists(icon_path):
                        winreg.SetValueEx(k, "Icon", 0, winreg.REG_SZ, icon_path)
                with winreg.CreateKey(winreg.HKEY_CURRENT_USER, key_path + r"\command") as k_cmd:
                    winreg.SetValueEx(k_cmd, "", 0, winreg.REG_SZ, cmd)
            else:
                try:
                    winreg.DeleteKey(winreg.HKEY_CURRENT_USER, key_path + r"\command")
                except FileNotFoundError:
                    pass
                try:
                    winreg.DeleteKey(winreg.HKEY_CURRENT_USER, key_path)
                except FileNotFoundError:
                    pass
        except Exception as e:
            print(f"Error updating context menu registry for {key_path}: {e}")
            ok = False

    if not set_sendto_shortcut(enable):
        ok = False
    return ok


def send_to_running_instance(paths: list, show_window: bool = True) -> bool:
    """Forward file paths or show command to an existing running TextCast instance."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(2.0)
        s.connect(("127.0.0.1", IPC_PORT))
        cmd = {"cmd": "SEND_FILES", "paths": paths} if paths else ({"cmd": "SHOW"} if show_window else {"cmd": "PING"})
        s.sendall(json.dumps(cmd).encode("utf-8") + b"\n")
        resp = s.recv(1024)
        s.close()
        return True
    except Exception:
        return False


class IPCServer:
    """Local loopback IPC server listening on 127.0.0.1:8767 for Explorer context menu CLI calls."""
    def __init__(self, callback):
        self.callback = callback
        self.sock = None
        self.stop_event = threading.Event()

    def start(self):
        t = threading.Thread(target=self._run, daemon=True)
        t.start()

    def _run(self):
        try:
            self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            self.sock.bind(("127.0.0.1", IPC_PORT))
            self.sock.listen(5)
            self.sock.settimeout(1.0)
        except Exception:
            return

        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
                with conn:
                    conn.settimeout(2.0)
                    data = conn.recv(65536)
                    if data:
                        conn.sendall(b'{"status":"ok"}\n')
                        msg = json.loads(data.decode("utf-8").strip())
                        self.callback(msg)
            except socket.timeout:
                continue
            except Exception:
                pass

    def stop(self):
        self.stop_event.set()
        if self.sock:
            try:
                self.sock.close()
            except Exception:
                pass


class Win32DnD:
    """Native Windows drag-and-drop hook (WM_DROPFILES) for Tkinter window."""
    def __init__(self, hwnd, on_drop_files):
        self.hwnd = hwnd
        self.on_drop_files = on_drop_files
        self._wndproc = None
        self._old_wndproc = None
        self._setup()

    def _setup(self):
        try:
            root_hwnd = ctypes.windll.user32.GetAncestor(self.hwnd, 2) or self.hwnd

            ctypes.windll.shell32.DragAcceptFiles(self.hwnd, True)
            if root_hwnd != self.hwnd:
                ctypes.windll.shell32.DragAcceptFiles(root_hwnd, True)

            c_intptr = ctypes.c_int64 if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_int32
            WNDPROC = ctypes.WINFUNCTYPE(c_intptr, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)

            GWLP_WNDPROC = -4
            GetWindowLong = getattr(ctypes.windll.user32, "GetWindowLongPtrW", ctypes.windll.user32.GetWindowLongW)
            GetWindowLong.argtypes = [wintypes.HWND, ctypes.c_int]
            GetWindowLong.restype = c_intptr

            SetWindowLong = getattr(ctypes.windll.user32, "SetWindowLongPtrW", ctypes.windll.user32.SetWindowLongW)
            SetWindowLong.argtypes = [wintypes.HWND, ctypes.c_int, c_intptr]
            SetWindowLong.restype = c_intptr

            CallWindowProc = ctypes.windll.user32.CallWindowProcW
            CallWindowProc.argtypes = [c_intptr, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
            CallWindowProc.restype = c_intptr

            target_hwnd = root_hwnd if root_hwnd else self.hwnd
            self._old_wndproc = GetWindowLong(target_hwnd, GWLP_WNDPROC)

            def wndproc(hwnd, msg, wparam, lparam):
                if msg == 0x0233:  # WM_DROPFILES
                    hdrop = wparam
                    count = ctypes.windll.shell32.DragQueryFileW(hdrop, 0xFFFFFFFF, None, 0)
                    files = []
                    for i in range(count):
                        length = ctypes.windll.shell32.DragQueryFileW(hdrop, i, None, 0)
                        buf = ctypes.create_unicode_buffer(length + 1)
                        ctypes.windll.shell32.DragQueryFileW(hdrop, i, buf, length + 1)
                        files.append(buf.value)
                    ctypes.windll.shell32.DragFinish(hdrop)
                    if files and self.on_drop_files:
                        self.on_drop_files(files)
                    return 0
                return CallWindowProc(self._old_wndproc, hwnd, msg, wparam, lparam)

            self._wndproc = WNDPROC(wndproc)
            SetWindowLong(target_hwnd, GWLP_WNDPROC, ctypes.cast(self._wndproc, ctypes.c_void_p).value)
        except Exception as e:
            print(f"Win32 DnD setup exception: {e}")


def create_tray_image():
    """Load the high-res 3D round icon or generate a crisp fallback."""
    icon_candidates = [
        os.path.join(os.path.dirname(os.path.abspath(sys.argv[0])), "icon.png"),
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "icon.png"),
        getattr(sys, "_MEIPASS", "") and os.path.join(getattr(sys, "_MEIPASS", ""), "icon.png"),
    ]
    for p in icon_candidates:
        if p and os.path.exists(p):
            try:
                return Image.open(p).convert("RGBA").resize((64, 64), Image.Resampling.LANCZOS)
            except Exception:
                pass

    size = 64
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.ellipse([2, 2, 61, 61], fill=(13, 71, 161, 255))
    d.rounded_rectangle([18, 18, 46, 52], radius=4, fill=(255, 255, 255, 255))
    d.rounded_rectangle([24, 12, 40, 20], radius=3, fill=(10, 25, 47, 255))
    d.rectangle([23, 27, 41, 30], fill=(0, 150, 255, 255))
    d.rectangle([23, 34, 41, 37], fill=(0, 150, 255, 255))
    d.rectangle([23, 41, 35, 44], fill=(0, 150, 255, 255))
    return img


class TextCastServer:
    def __init__(self, ui_callbacks):
        self.ui_callbacks = ui_callbacks
        self.hostname = socket.gethostname()
        self.local_ip = get_local_ip()
        self.connected_clients = set()
        self.connected_ips = []
        self.stop_event = threading.Event()
        self.loop = None
        self.last_text = ""

        # File transfer state
        self.recv_manifest = None
        self.recv_active_file = None
        self.recv_file_index = -1
        self.recv_sha = None
        self.recv_bytes_total = 0
        self.recv_start_time = 0
        self.transfer_accept_event = None
        self.transfer_accepted = False

        self.is_transfer_cancelling = False
        self.active_transfer_id = None

    def get_discovery_payload(self) -> bytes:
        payload = {
            "service": "textcast",
            "name": self.hostname,
            "ip": self.local_ip,
            "port": WS_PORT,
            "version": "1.0",
        }
        return json.dumps(payload).encode("utf-8")

    def run_udp_discovery(self):
        """UDP server listening on 8766 for probes and sending periodic beacons."""
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        if hasattr(socket, "SIO_UDP_CONNRESET"):
            try:
                sock.ioctl(socket.SIO_UDP_CONNRESET, False)
            except Exception:
                pass

        try:
            sock.bind(("", DISCOVERY_PORT))
        except Exception as e:
            self.ui_callbacks["log"](f"UDP Discovery bind error on {DISCOVERY_PORT}: {e}")
            return

        sock.settimeout(1.0)
        last_beacon = 0

        while not self.stop_event.is_set():
            now = time.time()
            if now - last_beacon >= 2.5:
                last_beacon = now
                try:
                    payload = self.get_discovery_payload()
                    sock.sendto(payload, ("255.255.255.255", DISCOVERY_PORT))
                except Exception:
                    pass

            try:
                data, addr = sock.recvfrom(65535)
                if data:
                    try:
                        packet_str = data.decode("utf-8", errors="ignore").strip()
                        if packet_str.startswith("{") and '"CLIPBOARD"' in packet_str:
                            msg = json.loads(packet_str)
                            if msg.get("cmd") == "CLIPBOARD":
                                text = msg.get("text", "")
                                if text and text != self.last_text:
                                    self.last_text = text
                                    try:
                                        pyperclip.copy(text)
                                    except Exception as e:
                                        self.ui_callbacks["log"](f"Clipboard write error: {e}")
                                        continue

                                    preview = text.replace("\r\n", " ").replace("\n", " ").strip()
                                    if len(preview) > 50:
                                        preview = preview[:47] + "..."
                                    self.ui_callbacks["log"](f"[<< AUTO-COPY FROM PHONE] ({len(text)} chars) -> Copied to PC: {preview}")
                                    self.ui_callbacks.get("notify", lambda *a: None)("Copied from Phone", preview)
                                continue
                    except Exception:
                        pass

                    payload = self.get_discovery_payload()
                    sock.sendto(payload, addr)
            except socket.timeout:
                continue
            except Exception:
                pass

        sock.close()

    async def register_client(self, websocket):
        client_ip = websocket.remote_address[0]
        self.connected_clients.add(websocket)
        self.connected_ips.append(client_ip)
        self.ui_callbacks["update_clients"](list(self.connected_ips))
        self.ui_callbacks["log"](f"[+] Android device connected: {client_ip} (Total: {len(self.connected_clients)})")

        try:
            async for raw_message in websocket:
                await self.handle_incoming_from_phone(websocket, raw_message)
        except Exception:
            pass
        finally:
            self.connected_clients.discard(websocket)
            if client_ip in self.connected_ips:
                self.connected_ips.remove(client_ip)
            self.ui_callbacks["update_clients"](list(self.connected_ips))
            self.ui_callbacks["log"](f"[-] Android device disconnected: {client_ip} (Total: {len(self.connected_clients)})")

    async def handle_incoming_from_phone(self, sender_ws, raw_message):
        """Process incoming text clipboard payloads and binary file chunks from Android."""
        try:
            # Handle binary file chunk frames
            if isinstance(raw_message, (bytes, bytearray)):
                chunk_info = unpack_chunk(raw_message)
                if chunk_info and self.recv_manifest:
                    tid_hash, file_idx, chunk_idx, payload = chunk_info
                    if file_idx != self.recv_file_index:
                        if self.recv_active_file:
                            try:
                                self.recv_active_file.close()
                            except Exception:
                                pass
                        self.recv_file_index = file_idx
                        items = self.recv_manifest.get("items", [])
                        if file_idx < len(items):
                            item = items[file_idx]
                            download_dir = os.path.join(os.path.expanduser("~"), "Downloads", "TextCast")
                            target_path = os.path.join(download_dir, item["relativePath"].replace("/", os.sep))
                            os.makedirs(os.path.dirname(target_path), exist_ok=True)
                            self.recv_active_file = open(target_path, "wb")
                            self.recv_sha = hashlib.sha256()

                    if self.recv_active_file:
                        self.recv_active_file.write(payload)
                        if self.recv_sha:
                            self.recv_sha.update(payload)
                        self.recv_bytes_total += len(payload)
                        elapsed = time.time() - self.recv_start_time
                        speed = (self.recv_bytes_total / (1024 * 1024)) / elapsed if elapsed > 0 else 0.0
                        items = self.recv_manifest.get("items", [])
                        item_name = items[self.recv_file_index]["relativePath"] if self.recv_file_index < len(items) else ""
                        self.ui_callbacks.get("on_transfer_progress", lambda *a: None)(
                            self.recv_bytes_total, self.recv_manifest["totalBytes"], item_name, speed, "receiving"
                        )

                if len(self.connected_clients) > 1:
                    for ws in list(self.connected_clients):
                        if ws != sender_ws:
                            try:
                                await ws.send(raw_message)
                            except Exception:
                                pass
                return

            text = ""
            if isinstance(raw_message, str):
                trimmed = raw_message.strip()

                # Keepalive heartbeat from mobile app
                if trimmed == "__TEXTCAST_PING__":
                    try:
                        await sender_ws.send("__TEXTCAST_PONG__")
                    except Exception:
                        pass
                    return
                if trimmed == "__TEXTCAST_PONG__":
                    return

                if trimmed.startswith("{") and '"FILE_OFFER"' in trimmed:
                    try:
                        manifest = json.loads(trimmed)
                        self.recv_manifest = manifest
                        self.recv_bytes_total = 0
                        self.recv_file_index = -1
                        self.recv_start_time = time.time()
                        self.ui_callbacks["log"](f"[📥 INCOMING FILE TRANSFER] {manifest.get('totalFiles', 0)} item(s) offered by phone")
                        accept_msg = json.dumps({"cmd": "FILE_ACCEPT", "transferId": manifest.get("transferId", "")})
                        await sender_ws.send(accept_msg)
                        self.ui_callbacks.get("on_transfer_progress", lambda *a: None)(
                            0, manifest.get("totalBytes", 1), f"Incoming {manifest.get('totalFiles')} item(s)...", 0.0, "receiving"
                        )
                    except Exception as e:
                        self.ui_callbacks["log"](f"Error accepting file offer: {e}")
                    return

                if trimmed.startswith("{") and '"FILE_ACCEPT"' in trimmed:
                    self.transfer_accepted = True
                    if self.transfer_accept_event:
                        self.transfer_accept_event.set()
                    return

                if trimmed.startswith("{") and '"FILE_REJECT"' in trimmed:
                    self.transfer_accepted = False
                    if self.transfer_accept_event:
                        self.transfer_accept_event.set()
                    return

                if trimmed.startswith("{") and '"FILE_FINISH"' in trimmed:
                    if self.recv_active_file:
                        try:
                            self.recv_active_file.close()
                        except Exception:
                            pass
                        self.recv_active_file = None
                    return

                if trimmed.startswith("{") and '"TRANSFER_COMPLETE"' in trimmed:
                    if self.recv_active_file:
                        try:
                            self.recv_active_file.close()
                        except Exception:
                            pass
                        self.recv_active_file = None
                    total_files = self.recv_manifest.get("totalFiles", 1) if self.recv_manifest else 1
                    self.ui_callbacks["log"](f"[✔ TRANSFER COMPLETE] Saved to Downloads\\TextCast")
                    self.ui_callbacks.get("on_transfer_complete", lambda *a: None)(f"Received {total_files} file(s) -> Downloads\\TextCast", True)
                    self.recv_manifest = None
                    return

                if trimmed.startswith("{") and '"TRANSFER_CANCEL"' in trimmed:
                    if self.recv_active_file:
                        try:
                            self.recv_active_file.close()
                        except Exception:
                            pass
                        self.recv_active_file = None
                    self.recv_manifest = None
                    self.ui_callbacks["log"](f"[✖ TRANSFER CANCELLED BY PHONE]")
                    self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Transfer cancelled by phone")
                    return

                if raw_message.startswith("{") and '"text"' in raw_message:
                    try:
                        data = json.loads(raw_message)
                        text = data.get("text", "")
                    except Exception:
                        text = raw_message
                else:
                    text = raw_message

            if text and text != self.last_text:
                self.last_text = text
                try:
                    pyperclip.copy(text)
                except Exception as e:
                    self.ui_callbacks["log"](f"Clipboard write error: {e}")
                    return

                preview = text.replace("\r\n", " ").replace("\n", " ").strip()
                if len(preview) > 50:
                    preview = preview[:47] + "..."
                self.ui_callbacks["log"](f"[<< FROM PHONE] ({len(text)} chars) -> Copied to PC: {preview}")
                self.ui_callbacks.get("notify", lambda *a: None)("Copied from Phone", preview)

                if len(self.connected_clients) > 1:
                    for ws in list(self.connected_clients):
                        if ws != sender_ws:
                            try:
                                await ws.send(text)
                            except Exception:
                                pass
        except Exception as e:
            self.ui_callbacks["log"](f"Error handling message from phone: {e}")

    def cancel_current_transfer(self):
        """Cancel ongoing transfer, whether currently sending or receiving."""
        self.is_transfer_cancelling = True
        if self.recv_manifest:
            tid = self.recv_manifest.get("transferId", "")
            cancel_msg = json.dumps({"cmd": "TRANSFER_CANCEL", "transferId": tid, "reason": "Cancelled by user"})
            if self.loop and self.loop.is_running():
                for ws in list(self.connected_clients):
                    asyncio.run_coroutine_threadsafe(ws.send(cancel_msg), self.loop)
            if self.recv_active_file:
                try:
                    self.recv_active_file.close()
                except Exception:
                    pass
                self.recv_active_file = None
            self.recv_manifest = None
            self.ui_callbacks["log"]("[✖] Incoming file transfer cancelled by user.")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Transfer cancelled")
        elif self.active_transfer_id:
            cancel_msg = json.dumps({"cmd": "TRANSFER_CANCEL", "transferId": self.active_transfer_id, "reason": "Cancelled by user"})
            if self.loop and self.loop.is_running():
                for ws in list(self.connected_clients):
                    asyncio.run_coroutine_threadsafe(ws.send(cancel_msg), self.loop)
            self.ui_callbacks["log"]("[✖] Outgoing file transfer cancelled by user.")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Transfer cancelled")
            self.active_transfer_id = None

    def trigger_send_files(self, paths: list):
        if not self.connected_clients:
            self.ui_callbacks["log"]("Cannot send files: No Android devices connected.")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("No Android devices connected", False)
            return
        if self.loop and self.loop.is_running():
            future = asyncio.run_coroutine_threadsafe(self.send_files_async(paths), self.loop)
            def _on_done(fut):
                try:
                    exc = fut.exception()
                    if exc:
                        self.ui_callbacks["log"](f"[!] File transfer error: {exc}")
                        self.ui_callbacks.get("on_transfer_complete", lambda *a: None)(f"Transfer error: {exc}", False)
                except Exception:
                    pass
            future.add_done_callback(_on_done)
        else:
            self.ui_callbacks["log"]("Cannot send files: Server event loop is not running.")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Server loop not running", False)

    async def send_files_async(self, paths: list):
        self.is_transfer_cancelling = False
        try:
            prepared = []
            for p in paths:
                if os.path.isfile(p):
                    try:
                        prepared.append((p, os.path.basename(p), os.path.getsize(p)))
                    except OSError as e:
                        self.ui_callbacks["log"](f"[!] Skipping unreadable file {p}: {e}")
                elif os.path.isdir(p):
                    base_dir = os.path.dirname(os.path.normpath(p))
                    for root, dirs, files in os.walk(p):
                        for f in files:
                            full_p = os.path.join(root, f)
                            try:
                                rel_p = os.path.relpath(full_p, base_dir).replace("\\", "/")
                                prepared.append((full_p, rel_p, os.path.getsize(full_p)))
                            except OSError as e:
                                self.ui_callbacks["log"](f"[!] Skipping unreadable file {full_p}: {e}")

            if not prepared:
                self.ui_callbacks["log"]("[!] No readable files found in selection.")
                self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("No readable files found", False)
                return

            total_bytes = sum(x[2] for x in prepared)
            transfer_id = hex(int(time.time() * 1000))[2:]
            self.active_transfer_id = transfer_id
            tid_hash = hash_transfer_id(transfer_id)

            manifest = {
                "cmd": "FILE_OFFER",
                "transferId": transfer_id,
                "totalFiles": len(prepared),
                "totalBytes": total_bytes,
                "items": [
                    {"index": i, "relativePath": item[1], "size": item[2], "sha256": ""}
                    for i, item in enumerate(prepared)
                ]
            }

            self.transfer_accept_event = asyncio.Event()
            self.transfer_accepted = False

            offer_payload = json.dumps(manifest)
            offer_sent_count = 0
            for ws in list(self.connected_clients):
                try:
                    await ws.send(offer_payload)
                    offer_sent_count += 1
                except Exception as e:
                    self.ui_callbacks["log"](f"[!] Failed to send offer to client: {e}")
                    self.connected_clients.discard(ws)

            if offer_sent_count == 0:
                self.ui_callbacks["log"]("[!] Cannot send files: Failed to reach connected device.")
                self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Device unreachable", False)
                self.active_transfer_id = None
                return

            self.ui_callbacks["log"](f"[*] Offered {len(prepared)} file(s) ({total_bytes / (1024*1024):.2f} MB) to phone...")

            try:
                await asyncio.wait_for(self.transfer_accept_event.wait(), timeout=30.0)
            except asyncio.TimeoutError:
                self.ui_callbacks["log"]("Transfer timed out: Receiver did not respond.")
                self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Receiver did not respond", False)
                self.active_transfer_id = None
                return

            if not self.transfer_accepted:
                self.ui_callbacks["log"]("Transfer rejected by receiver.")
                self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Transfer rejected", False)
                self.active_transfer_id = None
                return

            self.ui_callbacks["log"](f"[*] Starting streaming: {len(prepared)} file(s) ({total_bytes / (1024*1024):.2f} MB)")
            overall_bytes = 0
            start_t = time.time()
            last_ui_t = start_t

            for file_idx, (abs_path, rel_path, file_size) in enumerate(prepared):
                if self.is_transfer_cancelling:
                    break
                sha = hashlib.sha256()
                chunk_idx = 0
                with open(abs_path, "rb") as f:
                    while True:
                        if self.is_transfer_cancelling:
                            break
                        chunk = f.read(131072)
                        if not chunk:
                            break
                        sha.update(chunk)
                        frame = pack_chunk(tid_hash, file_idx, chunk_idx, chunk)
                        chunk_idx += 1
                        overall_bytes += len(chunk)

                        sent_any = False
                        for ws in list(self.connected_clients):
                            try:
                                await ws.send(frame)
                                sent_any = True
                            except Exception as e:
                                self.ui_callbacks["log"](f"[!] Send chunk error: {e}")
                                self.connected_clients.discard(ws)

                        if not sent_any:
                            raise ConnectionError("All connected Android devices disconnected during transfer.")

                        now = time.time()
                        if now - last_ui_t >= 0.25:
                            speed = (overall_bytes / (1024 * 1024)) / (now - start_t) if (now - start_t) > 0 else 0.0
                            self.ui_callbacks.get("on_transfer_progress", lambda *a: None)(overall_bytes, total_bytes, rel_path, speed, "sending")
                            last_ui_t = now
                        await asyncio.sleep(0)

                if self.is_transfer_cancelling:
                    break

                # Send FILE_FINISH
                finish_msg = json.dumps({
                    "cmd": "FILE_FINISH",
                    "transferId": transfer_id,
                    "fileIndex": file_idx,
                    "sha256": sha.hexdigest()
                })
                for ws in list(self.connected_clients):
                    try:
                        await ws.send(finish_msg)
                    except Exception as e:
                        self.ui_callbacks["log"](f"[!] Send FILE_FINISH error: {e}")
                        self.connected_clients.discard(ws)

            if self.is_transfer_cancelling:
                cancel_msg = json.dumps({
                    "cmd": "TRANSFER_CANCEL",
                    "transferId": transfer_id,
                    "reason": "Cancelled by user"
                })
                for ws in list(self.connected_clients):
                    try:
                        await ws.send(cancel_msg)
                    except Exception:
                        pass
                self.ui_callbacks["log"]("[✖] Transfer cancelled.")
                self.ui_callbacks.get("on_transfer_complete", lambda *a: None)("Transfer cancelled", False)
                self.active_transfer_id = None
                self.is_transfer_cancelling = False
                return

            # Send TRANSFER_COMPLETE
            complete_msg = json.dumps({
                "cmd": "TRANSFER_COMPLETE",
                "transferId": transfer_id,
                "totalBytes": overall_bytes
            })
            for ws in list(self.connected_clients):
                try:
                    await ws.send(complete_msg)
                except Exception as e:
                    self.ui_callbacks["log"](f"[!] Send TRANSFER_COMPLETE error: {e}")
                    self.connected_clients.discard(ws)

            elapsed = time.time() - start_t
            avg_speed = (overall_bytes / (1024 * 1024)) / elapsed if elapsed > 0 else 0.0
            self.ui_callbacks["log"](f"[✔ SENT TO PHONE] {len(prepared)} file(s) at {avg_speed:.2f} MB/s -> Downloads/TextCast")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)(f"Sent {len(prepared)} file(s) at {avg_speed:.2f} MB/s", True)
            self.active_transfer_id = None
        except Exception as e:
            self.ui_callbacks["log"](f"[!] Transfer failed: {e}")
            self.ui_callbacks.get("on_transfer_complete", lambda *a: None)(f"Transfer failed: {e}", False)
            self.active_transfer_id = None

    async def broadcast_text(self, text: str):
        if not self.connected_clients:
            return
        disconnected = set()
        for ws in list(self.connected_clients):
            try:
                await ws.send(text)
            except Exception:
                disconnected.add(ws)
        for ws in disconnected:
            self.connected_clients.discard(ws)

    async def clipboard_monitor(self):
        """Poll clipboard every 300ms and broadcast on change (PC -> Phone)."""
        try:
            self.last_text = pyperclip.paste() or ""
        except Exception:
            self.last_text = ""

        while not self.stop_event.is_set():
            try:
                current_text = pyperclip.paste()
                if current_text and current_text != self.last_text:
                    self.last_text = current_text
                    preview = current_text.replace("\r\n", " ").replace("\n", " ").strip()
                    if len(preview) > 50:
                        preview = preview[:47] + "..."
                    self.ui_callbacks["log"](f"[>> TO PHONE] ({len(current_text)} chars): {preview}")
                    await self.broadcast_text(current_text)
            except Exception:
                pass
            await asyncio.sleep(0.3)

    async def _async_main(self):
        async with websockets.serve(
            self.register_client,
            "0.0.0.0",
            WS_PORT,
            ping_interval=25,
            ping_timeout=60,
            close_timeout=10,
        ):
            self.ui_callbacks["log"](f"[*] WebSocket server listening on ws://{self.local_ip}:{WS_PORT}")
            self.ui_callbacks["log"](f"[*] UDP Wi-Fi discovery active on port {DISCOVERY_PORT}")
            self.ui_callbacks["log"]("[*] Zero-compression binary streaming active")
            await self.clipboard_monitor()

    def run_async_server(self):
        self.loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self._async_main())
        except Exception as e:
            self.ui_callbacks["log"](f"Server loop error: {e}")
        finally:
            try:
                self.loop.close()
            except Exception:
                pass

    def start(self):
        self.discovery_thread = threading.Thread(target=self.run_udp_discovery, daemon=True)
        self.discovery_thread.start()

        self.server_thread = threading.Thread(target=self.run_async_server, daemon=True)
        self.server_thread.start()

    def stop(self):
        self.stop_event.set()
        if self.loop and self.loop.is_running():
            self.loop.call_soon_threadsafe(self.loop.stop)


class TransferPopup:
    """Blip-style floating corner popup showing live send/receive file transfer progress."""
    def __init__(self, root: tk.Tk, on_cancel, on_open_downloads):
        self.root = root
        self.on_cancel = on_cancel
        self.on_open_downloads = on_open_downloads
        self.win = None
        self.hide_after_id = None
        self.direction_var = tk.StringVar(value="↑ Sending to Phone")
        self.file_var = tk.StringVar(value="Preparing...")
        self.meta_var = tk.StringVar(value="0%")
        self.pct_var = tk.StringVar(value="0%")
        self.status_color = "#00ADB5"

    def _ensure_window(self):
        if self.win is not None and self.win.winfo_exists():
            return

        win = tk.Toplevel(self.root)
        win.overrideredirect(True)
        win.attributes("-topmost", True)
        win.configure(bg="#1E2030", highlightbackground="#00ADB5", highlightthickness=1)

        width, height = 350, 146
        sw = win.winfo_screenwidth()
        sh = win.winfo_screenheight()
        x = max(12, sw - width - 18)
        y = max(12, sh - height - 64)
        win.geometry(f"{width}x{height}+{x}+{y}")

        self.card = tk.Frame(win, bg="#1E2030", padx=14, pady=10)
        self.card.pack(fill="both", expand=True)

        top = tk.Frame(self.card, bg="#1E2030")
        top.pack(fill="x")

        self.dir_lbl = tk.Label(
            top,
            textvariable=self.direction_var,
            font=("Segoe UI", 9, "bold"),
            fg="#00ADB5",
            bg="#1E2030",
        )
        self.dir_lbl.pack(side="left")

        close_btn = tk.Button(
            top,
            text="×",
            font=("Segoe UI", 11, "bold"),
            bg="#1E2030",
            fg="#9AA0B8",
            activebackground="#2E3352",
            activeforeground="#FFFFFF",
            relief="flat",
            bd=0,
            padx=4,
            pady=0,
            cursor="hand2",
            command=self.hide,
        )
        close_btn.pack(side="right")

        self.file_lbl = tk.Label(
            self.card,
            textvariable=self.file_var,
            font=("Segoe UI", 10, "bold"),
            fg="#F1F2F6",
            bg="#1E2030",
            anchor="w",
        )
        self.file_lbl.pack(fill="x", pady=(6, 4))

        self.pbar = ttk.Progressbar(self.card, orient="horizontal", length=100, mode="determinate")
        self.pbar.pack(fill="x", pady=(0, 6))

        bottom = tk.Frame(self.card, bg="#1E2030")
        bottom.pack(fill="x")

        self.meta_lbl = tk.Label(
            bottom,
            textvariable=self.meta_var,
            font=("Segoe UI", 8),
            fg="#9AA0B8",
            bg="#1E2030",
        )
        self.meta_lbl.pack(side="left")

        self.action_btn = tk.Button(
            bottom,
            text="Cancel",
            font=("Segoe UI", 8, "bold"),
            bg="#3F252E",
            fg="#FF7A8A",
            activebackground="#4E2E38",
            activeforeground="#FF9AA6",
            relief="flat",
            padx=10,
            pady=2,
            cursor="hand2",
            command=self.on_cancel,
        )
        self.action_btn.pack(side="right")

        self.win = win

    def _cancel_auto_hide(self):
        if self.hide_after_id is not None:
            try:
                self.root.after_cancel(self.hide_after_id)
            except Exception:
                pass
            self.hide_after_id = None

    def show_progress(self, bytes_transferred: int, total_bytes: int, current_file: str, speed_mbs: float, direction: str = "sending"):
        self._cancel_auto_hide()
        self._ensure_window()
        self.win.deiconify()
        self.win.lift()
        self.win.configure(highlightbackground="#00ADB5")

        if direction == "receiving":
            self.direction_var.set("↓ Receiving from Phone")
            self.dir_lbl.configure(fg="#00E676")
        else:
            self.direction_var.set("↑ Sending to Phone")
            self.dir_lbl.configure(fg="#00ADB5")

        disp = os.path.basename(current_file) if current_file else "Preparing..."
        if len(disp) > 36:
            disp = disp[:33] + "..."
        self.file_var.set(disp)

        pct = (bytes_transferred / total_bytes * 100) if total_bytes > 0 else 0.0
        self.pbar["value"] = max(0.0, min(100.0, pct))
        sent_mb = bytes_transferred / (1024 * 1024)
        total_mb = total_bytes / (1024 * 1024)
        eta = ""
        if speed_mbs > 0 and total_bytes > bytes_transferred:
            rem_s = ((total_bytes - bytes_transferred) / (1024 * 1024)) / speed_mbs
            eta = f" • {int(rem_s)}s left" if rem_s < 60 else f" • {int(rem_s // 60)}m {int(rem_s % 60)}s left"
        self.meta_var.set(f"{pct:.0f}% • {sent_mb:.1f}/{total_mb:.1f} MB • {speed_mbs:.1f} MB/s{eta}")

        self.action_btn.configure(
            text="Cancel",
            bg="#3F252E",
            fg="#FF7A8A",
            command=self.on_cancel,
        )

    def show_complete(self, message: str, success: bool = True, is_receive: bool = False):
        self._cancel_auto_hide()
        self._ensure_window()
        self.win.deiconify()
        self.win.lift()

        disp = message if len(message) <= 42 else message[:39] + "..."
        self.file_var.set(disp)

        if success:
            self.win.configure(highlightbackground="#00E676")
            self.direction_var.set("✓ Transfer Complete")
            self.dir_lbl.configure(fg="#00E676")
            self.pbar["value"] = 100
            self.meta_var.set("Saved in Downloads\\TextCast" if is_receive else "Delivered to Phone")
            if is_receive:
                self.action_btn.configure(
                    text="Open Folder",
                    bg="#15362E",
                    fg="#00E676",
                    command=lambda: (self.on_open_downloads(), self.hide()),
                )
            else:
                self.action_btn.configure(
                    text="Dismiss",
                    bg="#2E3352",
                    fg="#F1F2F6",
                    command=self.hide,
                )
        else:
            self.win.configure(highlightbackground="#FF7A8A")
            self.direction_var.set("✕ Transfer Stopped")
            self.dir_lbl.configure(fg="#FF7A8A")
            self.pbar["value"] = 0
            self.meta_var.set("Tap Dismiss to close")
            self.action_btn.configure(
                text="Dismiss",
                bg="#2E3352",
                fg="#F1F2F6",
                command=self.hide,
            )

        self.hide_after_id = self.root.after(5000, self.hide)

    def hide(self):
        self._cancel_auto_hide()
        if self.win is not None and self.win.winfo_exists():
            self.win.withdraw()


class TextCastAppUI:
    def __init__(self, root: tk.Tk, initial_paths=None):
        self.root = root
        self.initial_paths = initial_paths or []
        self.root.title("TextCast Server - High-Speed Transfers & Clipboard Sync")
        screen_w = self.root.winfo_screenwidth()
        screen_h = self.root.winfo_screenheight()
        win_h = max(460, int(screen_h * 0.60))
        win_w = min(max(700, int(screen_w * 0.44)), max(700, screen_w - 80))
        pos_x = max(0, (screen_w - win_w) // 2)
        pos_y = max(0, (screen_h - win_h) // 2)
        self.root.geometry(f"{win_w}x{win_h}+{pos_x}+{pos_y}")
        self.root.minsize(640, min(420, win_h))
        self.root.configure(bg="#161722")

        # Color palette
        self.bg_color = "#161722"
        self.card_bg = "#212338"
        self.card_border = "#2F324E"
        self.accent_color = "#00ADB5"
        self.text_primary = "#F1F2F6"
        self.text_secondary = "#9AA0B8"
        self.green_color = "#00E676"

        self.server = TextCastServer({
            "log": self.log_from_thread,
            "update_clients": self.update_clients_from_thread,
            "on_transfer_progress": self.update_transfer_progress_from_thread,
            "on_transfer_complete": self.update_transfer_complete_from_thread,
            "notify": self.notify_from_thread,
        })

        self.autostart_var = tk.BooleanVar(value=is_autostart_enabled())
        self.context_menu_var = tk.BooleanVar(value=is_context_menu_enabled())
        self.client_count_var = tk.StringVar(value="0 devices connected")
        self.clients_list_var = tk.StringVar(value="Waiting for Android devices to connect...")
        self.transfer_label_var = tk.StringVar(value="Ready for file transfers")
        self.transfer_percent_var = tk.StringVar(value="0%")
        self.transfer_popup = TransferPopup(
            self.root,
            on_cancel=self.on_cancel_transfer,
            on_open_downloads=self.on_open_downloads,
        )

        self._pending_ipc_paths = []
        self._ipc_flush_job = None

        self.build_ui()
        self.setup_tray()

        # Intercept window close button ('X') -> minimize to notification area
        self.root.protocol("WM_DELETE_WINDOW", self.hide_to_tray)

        # Start background server & IPC server
        self.server.start()
        self.ipc_server = IPCServer(self.on_ipc_message)
        self.ipc_server.start()

        # Hook native Win32 Drag-and-Drop
        self.root.update_idletasks()
        try:
            self.dnd = Win32DnD(self.root.winfo_id(), self.on_files_dropped)
        except Exception as e:
            self.log(f"Drag-and-drop hook info: {e}")

        self.log(f"TextCast started on {self.server.hostname} ({self.server.local_ip})")

        # Process any initial CLI arguments passed on startup
        if self.initial_paths:
            self.root.after(400, lambda: self.handle_dropped_or_cli_paths(self.initial_paths))

    def build_ui(self):
        # Header banner
        header = tk.Frame(self.root, bg="#1B1D2E", height=70, padx=20, pady=12)
        header.pack(fill="x", side="top")

        title_frame = tk.Frame(header, bg="#1B1D2E")
        title_frame.pack(side="left")

        title_lbl = tk.Label(
            title_frame,
            text="TextCast Server",
            font=("Segoe UI", 16, "bold"),
            fg=self.text_primary,
            bg="#1B1D2E",
        )
        title_lbl.pack(anchor="w")

        sub_lbl = tk.Label(
            title_frame,
            text="High-Speed Transfers & 2-Way Sync: PC <-> Android",
            font=("Segoe UI", 9),
            fg=self.text_secondary,
            bg="#1B1D2E",
        )
        sub_lbl.pack(anchor="w")

        status_badge = tk.Frame(header, bg="#15362E", padx=10, pady=4)
        status_badge.pack(side="right")
        tk.Label(
            status_badge,
            text="● Active",
            font=("Segoe UI", 10, "bold"),
            fg=self.green_color,
            bg="#15362E",
        ).pack()

        # Bottom Action Bar (packed before scroll area so it stays pinned at bottom)
        bottom_bar = tk.Frame(self.root, bg="#1B1D2E", padx=20, pady=10)
        bottom_bar.pack(fill="x", side="bottom")

        hide_btn = tk.Button(
            bottom_bar,
            text="Hide to Notification Area",
            font=("Segoe UI", 9, "bold"),
            bg="#00ADB5",
            fg="#FFFFFF",
            activebackground="#008B91",
            activeforeground="#FFFFFF",
            relief="flat",
            padx=14,
            pady=6,
            cursor="hand2",
            command=self.hide_to_tray,
        )
        hide_btn.pack(side="left")

        quit_btn = tk.Button(
            bottom_bar,
            text="Exit Server",
            font=("Segoe UI", 9),
            bg="#3F252E",
            fg="#FF7A8A",
            activebackground="#4E2E38",
            activeforeground="#FF9AA6",
            relief="flat",
            padx=14,
            pady=6,
            cursor="hand2",
            command=self.quit_app,
        )
        quit_btn.pack(side="right")

        # Scrollable container frame for main cards
        scroll_host = tk.Frame(self.root, bg=self.bg_color)
        scroll_host.pack(fill="both", expand=True)

        self.scroll_canvas = tk.Canvas(
            scroll_host,
            bg=self.bg_color,
            highlightthickness=0,
            borderwidth=0,
        )
        self.scroll_bar = ttk.Scrollbar(
            scroll_host,
            orient="vertical",
            command=self.scroll_canvas.yview,
        )
        self.scroll_canvas.configure(yscrollcommand=self.scroll_bar.set)
        self.scroll_canvas.pack(side="left", fill="both", expand=True)

        container = tk.Frame(self.scroll_canvas, bg=self.bg_color, padx=18, pady=12)
        self._canvas_window_id = self.scroll_canvas.create_window((0, 0), window=container, anchor="nw")

        def _update_scrollbar():
            bbox = self.scroll_canvas.bbox("all")
            if not bbox:
                return
            self.scroll_canvas.configure(scrollregion=bbox)
            content_h = bbox[3] - bbox[1]
            canvas_h = self.scroll_canvas.winfo_height()
            if content_h > canvas_h + 2:
                if not self.scroll_bar.winfo_ismapped():
                    self.scroll_bar.pack(side="right", fill="y")
            else:
                if self.scroll_bar.winfo_ismapped():
                    self.scroll_bar.pack_forget()
                    self.scroll_canvas.yview_moveto(0)

        def _on_container_configure(event):
            _update_scrollbar()

        def _on_canvas_configure(event):
            self.scroll_canvas.itemconfigure(self._canvas_window_id, width=event.width)
            _update_scrollbar()

        def _on_mousewheel(event):
            if hasattr(self, "log_text") and event.widget == self.log_text:
                return
            if self.scroll_bar.winfo_ismapped():
                self.scroll_canvas.yview_scroll(int(-1 * (event.delta / 120)), "units")

        container.bind("<Configure>", _on_container_configure)
        self.scroll_canvas.bind("<Configure>", _on_canvas_configure)
        self.root.bind_all("<MouseWheel>", _on_mousewheel)

        # Card 1: Network & Connection Info
        card1 = self.create_card(container)
        card1.pack(fill="x", pady=(0, 10))

        tk.Label(
            card1,
            text="NETWORK & DISCOVERY",
            font=("Segoe UI", 8, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(anchor="w")

        ip_row = tk.Frame(card1, bg=self.card_bg, pady=4)
        ip_row.pack(fill="x")

        tk.Label(
            ip_row,
            text="PC IPv4 Address:",
            font=("Segoe UI", 10),
            fg=self.text_secondary,
            bg=self.card_bg,
        ).pack(side="left")

        ip_val = tk.Label(
            ip_row,
            text=self.server.local_ip,
            font=("Consolas", 13, "bold"),
            fg="#FFFFFF",
            bg=self.card_bg,
            padx=8,
        )
        ip_val.pack(side="left")

        copy_btn = tk.Button(
            ip_row,
            text="Copy IP",
            font=("Segoe UI", 8),
            bg="#2E3352",
            fg="#FFFFFF",
            activebackground=self.accent_color,
            activeforeground="#FFFFFF",
            relief="flat",
            padx=8,
            pady=2,
            cursor="hand2",
            command=self.copy_ip_to_clipboard,
        )
        copy_btn.pack(side="right")

        details_row = tk.Frame(card1, bg=self.card_bg, pady=2)
        details_row.pack(fill="x")
        tk.Label(
            details_row,
            text=f"PC Name: {self.server.hostname}  •  WebSocket Port: {WS_PORT}  •  IPC: {IPC_PORT}",
            font=("Segoe UI", 9),
            fg=self.text_secondary,
            bg=self.card_bg,
        ).pack(anchor="w")

        # Card 2: Connected Devices
        card2 = self.create_card(container)
        card2.pack(fill="x", pady=(0, 10))

        tk.Label(
            card2,
            text="CONNECTED ANDROID DEVICES",
            font=("Segoe UI", 8, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(anchor="w")

        tk.Label(
            card2,
            textvariable=self.client_count_var,
            font=("Segoe UI", 11, "bold"),
            fg=self.text_primary,
            bg=self.card_bg,
            pady=2,
        ).pack(anchor="w")

        tk.Label(
            card2,
            textvariable=self.clients_list_var,
            font=("Consolas", 9),
            fg=self.text_secondary,
            bg=self.card_bg,
        ).pack(anchor="w")

        # Card 2.5: Zero-Compression File & Folder Transfer
        card_transfer = self.create_card(container)
        card_transfer.pack(fill="x", pady=(0, 10))

        tk.Label(
            card_transfer,
            text="ZERO-COMPRESSION FILE & FOLDER TRANSFER",
            font=("Segoe UI", 8, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(anchor="w")

        btn_row = tk.Frame(card_transfer, bg=self.card_bg, pady=6)
        btn_row.pack(fill="x")

        send_files_btn = tk.Button(
            btn_row,
            text="📁 Send Files to Phone",
            font=("Segoe UI", 9, "bold"),
            bg="#2E3352",
            fg="#FFFFFF",
            activebackground=self.accent_color,
            activeforeground="#FFFFFF",
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
            command=self.on_send_files,
        )
        send_files_btn.pack(side="left", padx=(0, 6))

        send_dir_btn = tk.Button(
            btn_row,
            text="📂 Send Folder to Phone",
            font=("Segoe UI", 9, "bold"),
            bg="#2E3352",
            fg="#FFFFFF",
            activebackground=self.accent_color,
            activeforeground="#FFFFFF",
            relief="flat",
            padx=10,
            pady=4,
            cursor="hand2",
            command=self.on_send_folder,
        )
        send_dir_btn.pack(side="left", padx=(0, 6))

        cancel_btn = tk.Button(
            btn_row,
            text="✖ Cancel",
            font=("Segoe UI", 9),
            bg="#3F252E",
            fg="#FF7A8A",
            activebackground="#4E2E38",
            activeforeground="#FF9AA6",
            relief="flat",
            padx=8,
            pady=4,
            cursor="hand2",
            command=self.on_cancel_transfer,
        )
        cancel_btn.pack(side="left", padx=(0, 6))

        open_dl_btn = tk.Button(
            btn_row,
            text="📥 Received Files",
            font=("Segoe UI", 9),
            bg="#2E3352",
            fg=self.text_secondary,
            activebackground=self.accent_color,
            activeforeground="#FFFFFF",
            relief="flat",
            padx=8,
            pady=4,
            cursor="hand2",
            command=self.on_open_downloads,
        )
        open_dl_btn.pack(side="right")

        # Visual Drag-and-Drop Target Zone
        drop_zone = tk.Frame(
            card_transfer,
            bg="#1B1D2E",
            highlightbackground="#00ADB5",
            highlightthickness=1,
            padx=12,
            pady=8,
            cursor="hand2",
        )
        drop_zone.pack(fill="x", pady=(4, 6))

        drop_label = tk.Label(
            drop_zone,
            text="📥 Drag & Drop Files or Folders Here to Send to Phone",
            font=("Segoe UI", 9, "bold"),
            fg=self.accent_color,
            bg="#1B1D2E",
        )
        drop_label.pack()

        drop_zone.bind("<Button-1>", lambda e: self.on_send_files())
        drop_label.bind("<Button-1>", lambda e: self.on_send_files())

        prog_header = tk.Frame(card_transfer, bg=self.card_bg)
        prog_header.pack(fill="x", pady=(4, 2))

        tk.Label(
            prog_header,
            textvariable=self.transfer_label_var,
            font=("Segoe UI", 9),
            fg=self.text_secondary,
            bg=self.card_bg,
        ).pack(side="left")

        tk.Label(
            prog_header,
            textvariable=self.transfer_percent_var,
            font=("Segoe UI", 9, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(side="right")

        self.transfer_progress_bar = ttk.Progressbar(
            card_transfer,
            orient="horizontal",
            length=100,
            mode="determinate",
        )
        self.transfer_progress_bar.pack(fill="x", pady=(2, 4))

        # Card 3: Windows Integration & Preferences
        card3 = self.create_card(container)
        card3.pack(fill="x", pady=(0, 10))

        tk.Label(
            card3,
            text="WINDOWS INTEGRATION & PREFERENCES",
            font=("Segoe UI", 8, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(anchor="w")

        startup_check = tk.Checkbutton(
            card3,
            text="Launch TextCast automatically on Windows startup",
            variable=self.autostart_var,
            font=("Segoe UI", 9),
            fg=self.text_primary,
            bg=self.card_bg,
            selectcolor="#1B1D2E",
            activebackground=self.card_bg,
            activeforeground=self.text_primary,
            command=self.on_toggle_startup,
            cursor="hand2",
        )
        startup_check.pack(anchor="w", pady=(2, 1))

        context_menu_check = tk.Checkbutton(
            card3,
            text="Add 'Send to Phone with TextCast' to Windows Explorer right-click menu",
            variable=self.context_menu_var,
            font=("Segoe UI", 9),
            fg=self.text_primary,
            bg=self.card_bg,
            selectcolor="#1B1D2E",
            activebackground=self.card_bg,
            activeforeground=self.text_primary,
            command=self.on_toggle_context_menu,
            cursor="hand2",
        )
        context_menu_check.pack(anchor="w", pady=(1, 2))

        # Card 4: Activity Log
        card4 = self.create_card(container)
        card4.pack(fill="both", expand=True, pady=(0, 10))

        log_hdr = tk.Frame(card4, bg=self.card_bg)
        log_hdr.pack(fill="x", pady=(0, 4))
        tk.Label(
            log_hdr,
            text="LIVE 2-WAY SYNC & TRANSFER ACTIVITY LOG",
            font=("Segoe UI", 8, "bold"),
            fg=self.accent_color,
            bg=self.card_bg,
        ).pack(side="left")

        clear_log_btn = tk.Button(
            log_hdr,
            text="Clear",
            font=("Segoe UI", 8),
            bg="#2E3352",
            fg=self.text_secondary,
            relief="flat",
            padx=6,
            pady=1,
            cursor="hand2",
            command=self.clear_log,
        )
        clear_log_btn.pack(side="right")

        self.log_text = tk.Text(
            card4,
            bg="#161722",
            fg="#AAB0CC",
            font=("Consolas", 9),
            relief="flat",
            wrap="word",
            height=6,
            padx=8,
            pady=8,
        )
        self.log_text.pack(fill="both", expand=True)

    def create_card(self, parent):
        return tk.Frame(
            parent,
            bg=self.card_bg,
            highlightbackground=self.card_border,
            highlightthickness=1,
            padx=14,
            pady=10,
        )

    def copy_ip_to_clipboard(self):
        pyperclip.copy(self.server.local_ip)
        self.log(f"Copied PC IP address ({self.server.local_ip}) to clipboard.")

    def on_toggle_startup(self):
        enabled = self.autostart_var.get()
        success = set_autostart(enabled)
        if success:
            state_str = "enabled" if enabled else "disabled"
            self.log(f"Windows startup launch {state_str}.")
        else:
            self.log("Failed to update Windows startup registry.")

    def on_toggle_context_menu(self):
        enabled = self.context_menu_var.get()
        success = set_context_menu(enabled)
        if success:
            state_str = "enabled" if enabled else "disabled"
            self.log(f"Windows Explorer context menu {state_str}.")
        else:
            self.log("Failed to update Windows Explorer context menu in registry.")

    def log_from_thread(self, message: str):
        try:
            self.root.after(0, lambda: self.log(message))
        except Exception:
            pass

    def log(self, message: str):
        try:
            now = datetime.now().strftime("%H:%M:%S")
            line = f"[{now}] {message}\n"
            self.log_text.insert("end", line)
            self.log_text.see("end")
        except Exception:
            pass

    def clear_log(self):
        self.log_text.delete("1.0", "end")

    def update_clients_from_thread(self, client_ips: list):
        try:
            self.root.after(0, lambda: self.update_clients(client_ips))
        except Exception:
            pass

    def update_clients(self, client_ips: list):
        count = len(client_ips)
        if count == 0:
            self.client_count_var.set("0 devices connected")
            self.clients_list_var.set("Waiting for Android devices to connect...")
        else:
            self.client_count_var.set(f"{count} device{'s' if count > 1 else ''} connected")
            self.clients_list_var.set("Active: " + ", ".join(client_ips))

    def update_transfer_progress_from_thread(self, bytes_transferred: int, total_bytes: int, current_file: str, speed_mbs: float, direction: str = "sending"):
        try:
            self.root.after(0, lambda: self._update_transfer_progress(bytes_transferred, total_bytes, current_file, speed_mbs, direction))
        except Exception:
            pass

    def _update_transfer_progress(self, bytes_transferred: int, total_bytes: int, current_file: str, speed_mbs: float, direction: str = "sending"):
        pct = (bytes_transferred / total_bytes * 100) if total_bytes > 0 else 0
        self.transfer_progress_bar["value"] = pct
        self.transfer_percent_var.set(f"{pct:.1f}%")
        disp_name = os.path.basename(current_file) if current_file else ""
        if len(disp_name) > 30:
            disp_name = disp_name[:27] + "..."
        self.transfer_label_var.set(f"{disp_name} • {speed_mbs:.2f} MB/s")
        self.transfer_popup.show_progress(bytes_transferred, total_bytes, current_file, speed_mbs, direction)

    def update_transfer_complete_from_thread(self, message: str, success: bool = True):
        try:
            self.root.after(0, lambda: self._update_transfer_complete(message, success))
        except Exception:
            pass

    def notify_from_thread(self, title: str, message: str):
        try:
            if hasattr(self, "tray_icon") and self.tray_icon is not None:
                clean_msg = (message or "").replace("\r", " ").replace("\n", " ").strip()
                if len(clean_msg) > 120:
                    clean_msg = clean_msg[:117] + "..."
                if not clean_msg:
                    clean_msg = title
                self.tray_icon.notify(clean_msg, title)
        except Exception:
            pass

    def _update_transfer_complete(self, message: str, success: bool = True):
        is_receive = message.lower().startswith("received")
        if success:
            self.transfer_progress_bar["value"] = 100
            self.transfer_percent_var.set("100%")
            if is_receive:
                self.notify_from_thread("Files Received from Phone", message)
            else:
                self.notify_from_thread("Files Sent to Phone", message)
        else:
            self.transfer_progress_bar["value"] = 0
            self.transfer_percent_var.set("0%")
            if "cancelled" not in message.lower():
                self.notify_from_thread("TextCast Transfer Failed", message)
        self.transfer_popup.show_complete(message, success=success, is_receive=is_receive)
        self.transfer_label_var.set(message)
        self.log(f"[Transfer] {message}")

    def on_send_files(self):
        files = filedialog.askopenfilenames(title="Select Files to Send to Phone")
        if files:
            self.handle_dropped_or_cli_paths(list(files))

    def on_send_folder(self):
        folder = filedialog.askdirectory(title="Select Folder to Send to Phone")
        if folder:
            self.handle_dropped_or_cli_paths([folder])

    def on_cancel_transfer(self):
        self.server.cancel_current_transfer()
        self.transfer_label_var.set("Transfer cancelled")
        self.transfer_percent_var.set("0%")
        self.transfer_progress_bar["value"] = 0

    def on_open_downloads(self):
        download_dir = os.path.join(os.path.expanduser("~"), "Downloads", "TextCast")
        os.makedirs(download_dir, exist_ok=True)
        try:
            os.startfile(download_dir)
        except Exception as e:
            self.log(f"Cannot open folder: {e}")

    def on_files_dropped(self, paths: list):
        self.root.after(0, lambda: self.handle_dropped_or_cli_paths(paths))

    def handle_dropped_or_cli_paths(self, paths: list):
        valid = [os.path.abspath(p) for p in paths if os.path.exists(p)]
        if not valid:
            return
        self._restore_window()
        self.transfer_progress_bar["value"] = 0
        self.transfer_percent_var.set("0%")
        self.transfer_label_var.set(f"Preparing {len(valid)} item(s)...")
        self.log(f"[Transfer Initiation] Received {len(valid)} item(s) to send to phone.")
        self.server.trigger_send_files(valid)

    def on_ipc_message(self, msg: dict):
        cmd = msg.get("cmd")
        if cmd == "SHOW":
            self.root.after(0, self._restore_window)
        elif cmd == "SEND_FILES":
            paths = msg.get("paths", [])
            self.root.after(0, lambda p=paths: self._queue_ipc_paths(p))

    def _queue_ipc_paths(self, paths: list):
        for p in paths:
            ap = os.path.abspath(p)
            if os.path.exists(ap) and ap not in self._pending_ipc_paths:
                self._pending_ipc_paths.append(ap)
        if self._ipc_flush_job is not None:
            try:
                self.root.after_cancel(self._ipc_flush_job)
            except Exception:
                pass
        self._ipc_flush_job = self.root.after(400, self._flush_ipc_paths)

    def _flush_ipc_paths(self):
        self._ipc_flush_job = None
        if not self._pending_ipc_paths:
            return
        batch = list(self._pending_ipc_paths)
        self._pending_ipc_paths.clear()
        self.handle_dropped_or_cli_paths(batch)

    def hide_to_tray(self):
        self.root.withdraw()

    def show_window(self, icon=None, item=None):
        self.root.after(0, self._restore_window)

    def _restore_window(self):
        self.root.deiconify()
        self.root.attributes("-topmost", True)
        self.root.update()
        self.root.attributes("-topmost", False)
        self.root.lift()
        self.root.focus_force()
        try:
            hwnd = ctypes.windll.user32.GetAncestor(self.root.winfo_id(), 2) or self.root.winfo_id()
            ctypes.windll.user32.ShowWindow(hwnd, 9)  # SW_RESTORE
            ctypes.windll.user32.SetForegroundWindow(hwnd)
        except Exception:
            pass

    def setup_tray(self):
        tray_image = create_tray_image()
        menu = pystray.Menu(
            pystray.MenuItem("Open TextCast", self.show_window, default=True),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("Send Files to Phone...", self.tray_send_files),
            pystray.MenuItem("Send Folder to Phone...", self.tray_send_folder),
            pystray.MenuItem("Open Received Files Folder", self.tray_open_downloads),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem(
                "Launch at Startup",
                self.tray_toggle_startup,
                checked=lambda item: is_autostart_enabled(),
            ),
            pystray.MenuItem(
                "Explorer Context Menu",
                self.tray_toggle_context_menu,
                checked=lambda item: is_context_menu_enabled(),
            ),
            pystray.Menu.SEPARATOR,
            pystray.MenuItem("Exit TextCast", self.tray_quit),
        )
        self.tray_icon = pystray.Icon(
            "TextCast",
            tray_image,
            f"TextCast Server ({self.server.local_ip}:{WS_PORT})",
            menu=menu,
        )
        self.tray_icon.run_detached()

    def tray_send_files(self, icon=None, item=None):
        self.root.after(0, lambda: (self._restore_window(), self.on_send_files()))

    def tray_send_folder(self, icon=None, item=None):
        self.root.after(0, lambda: (self._restore_window(), self.on_send_folder()))

    def tray_open_downloads(self, icon=None, item=None):
        self.root.after(0, self.on_open_downloads)

    def tray_toggle_startup(self, icon, item):
        new_val = not is_autostart_enabled()
        set_autostart(new_val)
        self.root.after(0, lambda: self.autostart_var.set(new_val))
        self.log(f"Windows startup launch {'enabled' if new_val else 'disabled'}.")

    def tray_toggle_context_menu(self, icon, item):
        new_val = not is_context_menu_enabled()
        set_context_menu(new_val)
        self.root.after(0, lambda: self.context_menu_var.set(new_val))
        self.log(f"Windows Explorer context menu {'enabled' if new_val else 'disabled'}.")

    def tray_quit(self, icon=None, item=None):
        self.root.after(0, self.quit_app)

    def quit_app(self):
        try:
            self.ipc_server.stop()
        except Exception:
            pass
        try:
            self.server.stop()
        except Exception:
            pass
        try:
            if hasattr(self, "tray_icon"):
                self.tray_icon.stop()
        except Exception:
            pass
        self.root.destroy()
        sys.exit(0)


def main():
    log_dir = os.path.dirname(os.path.abspath(sys.argv[0])) if getattr(sys, "frozen", False) else os.path.dirname(os.path.abspath(__file__))
    trace_path = os.path.join(log_dir, "startup.log")
    def trace(msg):
        try:
            with open(trace_path, "a", encoding="utf-8") as f:
                f.write(f"[{datetime.now()}] {msg}\n")
        except Exception:
            pass

    trace(f"main() entered with args: {sys.argv}")

    # Filter CLI file/folder arguments passed e.g. from Explorer right-click context menu
    initial_paths = []
    for arg in sys.argv[1:]:
        if arg.startswith("-"):
            continue
        cleaned = arg.strip(' "\'')
        if os.path.exists(cleaned):
            initial_paths.append(os.path.abspath(cleaned))

    is_hidden = "--hidden" in sys.argv or "--minimized" in sys.argv or "--tray" in sys.argv
    trace(f"is_hidden: {is_hidden}, initial_paths: {initial_paths}")

    # Single-instance check: If another instance is running on port 8767, forward arguments or show window and exit
    if initial_paths:
        if send_to_running_instance(initial_paths, show_window=True):
            trace("Forwarded paths to running instance, exiting.")
            sys.exit(0)
    elif not is_hidden:
        trace("Testing if running instance exists...")
        if send_to_running_instance([], show_window=True):
            trace("Show window forwarded to running instance, exiting.")
            sys.exit(0)

    trace("Creating Tk root...")
    root = tk.Tk()
    trace("Creating TextCastAppUI...")
    app = TextCastAppUI(root, initial_paths=initial_paths)

    # Show window on screen when double-clicked, hide only if explicitly started with --hidden / --tray
    if is_hidden and not initial_paths:
        trace("Hiding window...")
        root.withdraw()
    else:
        trace("Showing window on foreground...")
        root.deiconify()
        root.attributes("-topmost", True)
        root.update()
        root.attributes("-topmost", False)
        root.lift()
        root.focus_force()
        try:
            hwnd = ctypes.windll.user32.GetAncestor(root.winfo_id(), 2) or root.winfo_id()
            ctypes.windll.user32.ShowWindow(hwnd, 9)  # SW_RESTORE
            ctypes.windll.user32.SetForegroundWindow(hwnd)
        except Exception:
            pass

    trace("Entering mainloop()...")
    root.mainloop()
    trace("mainloop() exited.")


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log_exception(*sys.exc_info())
        try:
            messagebox.showerror("TextCast Error", f"Fatal error starting TextCast:\n{e}")
        except Exception:
            pass
