import 'dart:io';

class WindowsRegistryService {
  static const String menuName = 'Send to Phone with TextCast';

  /// Get the current executable path
  static String getExecutablePath() {
    return Platform.resolvedExecutable;
  }

  /// Check whether the Explorer context menu item is registered
  static Future<bool> isContextMenuRegistered() async {
    if (!Platform.isWindows) return false;
    try {
      final res = await Process.run('reg', [
        'query',
        r'HKCU\Software\Classes\*\shell\TextCast',
      ]);
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Register "Send to Phone" for files and directories in HKCU
  static Future<bool> registerContextMenu() async {
    if (!Platform.isWindows) return false;
    try {
      final exe = getExecutablePath();

      // 1. Files: HKCU\Software\Classes\*\shell\TextCast
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\*\shell\TextCast',
        '/ve',
        '/d',
        menuName,
        '/f',
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\*\shell\TextCast',
        '/v',
        'Icon',
        '/d',
        exe,
        '/f',
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\*\shell\TextCast\command',
        '/ve',
        '/d',
        '"$exe" "%1"',
        '/f',
      ]);

      // 2. Directories: HKCU\Software\Classes\Directory\shell\TextCast
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\Directory\shell\TextCast',
        '/ve',
        '/d',
        menuName,
        '/f',
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\Directory\shell\TextCast',
        '/v',
        'Icon',
        '/d',
        exe,
        '/f',
      ]);
      await Process.run('reg', [
        'add',
        r'HKCU\Software\Classes\Directory\shell\TextCast\command',
        '/ve',
        '/d',
        '"$exe" "%1"',
        '/f',
      ]);

      return true;
    } catch (_) {
      return false;
    }
  }

  /// Remove "Send to Phone" from context menus
  static Future<bool> unregisterContextMenu() async {
    if (!Platform.isWindows) return false;
    try {
      await Process.run('reg', [
        'delete',
        r'HKCU\Software\Classes\*\shell\TextCast',
        '/f',
      ]);
      await Process.run('reg', [
        'delete',
        r'HKCU\Software\Classes\Directory\shell\TextCast',
        '/f',
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Generate a standalone .reg file string for manual user import
  static String generateRegFileContent([String? customExePath]) {
    final exe = (customExePath ?? getExecutablePath()).replaceAll(r'\', r'\\');
    return 'Windows Registry Editor Version 5.00\r\n\r\n'
        '; TextCast Context Menu: Send to Phone (Files)\r\n'
        '[HKEY_CURRENT_USER\\Software\\Classes\\*\\shell\\TextCast]\r\n'
        '@="Send to Phone with TextCast"\r\n'
        '"Icon"="\\"$exe\\""\r\n\r\n'
        '[HKEY_CURRENT_USER\\Software\\Classes\\*\\shell\\TextCast\\command]\r\n'
        '@="\\"$exe\\" \\"%1\\""\r\n\r\n'
        '; TextCast Context Menu: Send to Phone (Directories)\r\n'
        '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\TextCast]\r\n'
        '@="Send to Phone with TextCast"\r\n'
        '"Icon"="\\"$exe\\""\r\n\r\n'
        '[HKEY_CURRENT_USER\\Software\\Classes\\Directory\\shell\\TextCast\\command]\r\n'
        '@="\\"$exe\\" \\"%1\\""\r\n';
  }
}
