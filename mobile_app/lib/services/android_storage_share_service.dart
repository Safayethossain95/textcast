import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';

class SharedItem {
  final String type; // 'file' or 'text'
  final String? uri;
  final String? name;
  final int size;
  final String? mime;
  final String? text;

  SharedItem({
    required this.type,
    this.uri,
    this.name,
    this.size = 0,
    this.mime,
    this.text,
  });

  factory SharedItem.fromMap(Map<dynamic, dynamic> map) {
    return SharedItem(
      type: map['type']?.toString() ?? 'file',
      uri: map['uri']?.toString(),
      name: map['name']?.toString(),
      size: (map['size'] as num?)?.toInt() ?? 0,
      mime: map['mime']?.toString(),
      text: map['text']?.toString(),
    );
  }
}

class AndroidStorageShareService {
  static const MethodChannel _channel = MethodChannel('com.textcast.mobile_app/storage_share');
  static final StreamController<List<SharedItem>> _shareController =
      StreamController<List<SharedItem>>.broadcast();
  static final StreamController<Map<dynamic, dynamic>> _tcpProgressController =
      StreamController<Map<dynamic, dynamic>>.broadcast();

  static Stream<List<SharedItem>> get onShareReceived => _shareController.stream;
  static Stream<Map<dynamic, dynamic>> get onTcpProgress => _tcpProgressController.stream;
  static bool _initialized = false;

  static void init() {
    if (!Platform.isAndroid || _initialized) return;
    _initialized = true;

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onShareReceived') {
        final rawList = call.arguments as List<dynamic>? ?? [];
        final items = rawList
            .whereType<Map<dynamic, dynamic>>()
            .map((m) => SharedItem.fromMap(m))
            .toList();
        if (items.isNotEmpty && !_shareController.isClosed) {
          _shareController.add(items);
        }
      } else if (call.method == 'onTcpTransferProgress') {
        final map = call.arguments;
        if (map is Map && !_tcpProgressController.isClosed) {
          _tcpProgressController.add(map);
        }
      }
    });
  }

  /// Check if the app was launched by sharing files from another app
  static Future<List<SharedItem>> getInitialSharedFiles() async {
    if (!Platform.isAndroid) return [];
    try {
      final dynamic res = await _channel.invokeMethod('getInitialSharedFiles');
      if (res is List) {
        return res
            .whereType<Map<dynamic, dynamic>>()
            .map((m) => SharedItem.fromMap(m))
            .toList();
      }
    } catch (_) {}
    return [];
  }

  /// Stream chunks directly from an Android content:// URI with zero RAM caching
  static Stream<List<int>> openUriStream(String uriStr, {int chunkSize = 131072}) async* {
    if (!Platform.isAndroid) return;

    int? streamId;
    try {
      final res = await _channel.invokeMethod<int>('openUriReadStream', {'uri': uriStr});
      streamId = res;
      if (streamId == null) return;

      while (true) {
        final Uint8List? chunk = await _channel.invokeMethod<Uint8List>(
          'readUriChunk',
          {'streamId': streamId, 'chunkSize': chunkSize},
        );

        if (chunk == null || chunk.isEmpty) {
          // EOF reached
          break;
        }

        yield chunk;
      }
    } finally {
      if (streamId != null) {
        try {
          await _channel.invokeMethod('closeUriReadStream', {'streamId': streamId});
        } catch (_) {}
      }
    }
  }

  /// Create a pending entry in Android MediaStore Downloads folder
  static Future<int?> createMediaStoreDownload(String relativePath, {String mimeType = 'application/octet-stream'}) async {
    if (!Platform.isAndroid) return null;
    return await _channel.invokeMethod<int>('createDownloadFile', {
      'relativePath': relativePath,
      'mimeType': mimeType,
    });
  }

  /// Write chunk directly to MediaStore OutputStream
  static Future<bool> writeMediaStoreChunk(int sinkId, Uint8List bytes) async {
    if (!Platform.isAndroid) return false;
    final res = await _channel.invokeMethod<bool>('writeDownloadChunk', {
      'sinkId': sinkId,
      'bytes': bytes,
    });
    return res ?? false;
  }

  /// Finalize file: closes stream and marks IS_PENDING = 0
  static Future<bool> finishMediaStoreDownload(int sinkId) async {
    if (!Platform.isAndroid) return false;
    final res = await _channel.invokeMethod<bool>('finishDownloadFile', {
      'sinkId': sinkId,
    });
    return res ?? false;
  }

  /// Cancel and delete pending download
  static Future<void> cancelMediaStoreDownload(int sinkId) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('cancelDownloadFile', {
        'sinkId': sinkId,
      });
    } catch (_) {}
  }

  /// Start native Kotlin raw TCP receive (Blip-style fast path)
  static Future<bool> startTcpReceive({
    required String host,
    required int port,
    required String transferId,
    required List<Map<String, dynamic>> items,
    required int totalBytes,
  }) async {
    if (!Platform.isAndroid) return false;
    final res = await _channel.invokeMethod<bool>('startTcpReceive', {
      'host': host,
      'port': port,
      'transferId': transferId,
      'items': items,
      'totalBytes': totalBytes,
    });
    return res ?? false;
  }

  /// Start native Kotlin raw TCP send (Blip-style fast path)
  static Future<bool> startTcpSend({
    required String host,
    required int port,
    required String transferId,
    required List<Map<String, dynamic>> items,
    required int totalBytes,
  }) async {
    if (!Platform.isAndroid) return false;
    final res = await _channel.invokeMethod<bool>('startTcpSend', {
      'host': host,
      'port': port,
      'transferId': transferId,
      'items': items,
      'totalBytes': totalBytes,
    });
    return res ?? false;
  }

  /// Cancel any active native TCP transfer immediately
  static Future<void> cancelTcpTransfer() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('cancelTcpTransfer');
    } catch (_) {}
  }
}
