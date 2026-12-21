import 'dart:async';
import 'dart:convert';
import 'dart:io';

class SingleInstanceService {
  static const int ipcPort = 8767;
  static ServerSocket? _serverSocket;

  /// Clean argument list to remove Flutter internal CLI flags and keep file/folder paths
  static List<String> extractFilePaths(List<String> rawArgs) {
    final List<String> paths = [];
    for (final arg in rawArgs) {
      if (arg.startsWith('--') || arg.startsWith('-')) continue;
      final clean = arg.trim().replaceAll('"', '');
      if (clean.isNotEmpty && (File(clean).existsSync() || Directory(clean).existsSync())) {
        paths.add(clean);
      }
    }
    return paths;
  }

  /// Initialize single-instance guard.
  /// Returns `true` if this is the primary instance.
  /// Returns `false` if another instance is already running (forwarded args & should exit).
  static Future<bool> init(
    List<String> args,
    void Function(List<String> paths) onFilesReceived,
  ) async {
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      return true;
    }

    final targetPaths = extractFilePaths(args);

    try {
      // Attempt to bind loopback IPC port.
      _serverSocket = await ServerSocket.bind(InternetAddress.loopbackIPv4, ipcPort);

      // Primary instance successfully acquired port
      _serverSocket!.listen((Socket client) {
        client
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
          try {
            final data = jsonDecode(line) as Map<String, dynamic>;
            if (data['cmd'] == 'SEND_FILES') {
              final rawList = data['paths'] as List<dynamic>? ?? [];
              final receivedPaths = rawList.map((e) => e.toString()).toList();
              if (receivedPaths.isNotEmpty) {
                onFilesReceived(receivedPaths);
              }
            }
          } catch (_) {}
          client.write('${jsonEncode({'status': 'OK'})}\n');
        });
      });

      // If initial launch had target paths, trigger them now
      if (targetPaths.isNotEmpty) {
        Future.microtask(() => onFilesReceived(targetPaths));
      }

      return true;
    } on SocketException {
      // Port is already occupied -> A primary instance is already running!
      try {
        final client = await Socket.connect(InternetAddress.loopbackIPv4, ipcPort,
            timeout: const Duration(seconds: 2));

        if (targetPaths.isNotEmpty) {
          client.write('${jsonEncode({
                'cmd': 'SEND_FILES',
                'paths': targetPaths,
              })}\n');
          await client.flush();
        }
        await client.close();
      } catch (_) {}

      // Secondary instance exits immediately
      exit(0);
    }
  }

  static void dispose() {
    try {
      _serverSocket?.close();
    } catch (_) {}
    _serverSocket = null;
  }
}
