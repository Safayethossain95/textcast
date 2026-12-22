# -*- mode: python ; coding: utf-8 -*-

a = Analysis(
    ['clipboard_server.py'],
    pathex=[],
    binaries=[],
    datas=[
        ('icon.ico', '.'),
        ('icon.png', '.'),
        ('shell_ext/TextCastShellExt.msix', 'shell_ext'),
        ('shell_ext/cert/TextCastDev.cer', 'shell_ext/cert'),
        ('shell_ext/install_top_level_menu.ps1', 'shell_ext'),
        ('shell_ext/uninstall_top_level_menu.ps1', 'shell_ext'),
        ('shell_ext/dist/TextCastShellExt.comhost.dll', 'shell_ext/dist'),
        ('shell_ext/dist/TextCastShellExt.dll', 'shell_ext/dist'),
        ('shell_ext/dist/TextCastShellExt.deps.json', 'shell_ext/dist'),
        ('shell_ext/dist/TextCastShellExt.runtimeconfig.json', 'shell_ext/dist'),
    ],
    hiddenimports=['pystray', 'PIL', 'websockets', 'pyperclip', 'tkinter'],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name='clipboard_server',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=False,
    icon='icon.ico',
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
