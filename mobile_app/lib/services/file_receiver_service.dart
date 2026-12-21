import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'transfer_models.dart';
import 'android_storage_share_service.dart';

class DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

class FileReceiverService {
  final void Function(dynamic message) sendToSocket;
  final String? Function()? getPeerIp;
  final StreamController<TransferProgress> _progressController =
      StreamController<TransferProgress>.broadcast();
  StreamSubscription<Map<dynamic, dynamic>>? _tcpSub;

  Stream<TransferProgress> get progressStream => _progressController.stream;

  TransferManifest? _currentManifest;
  int _currentFileIndex = -1;
  IOSink? _currentFileSink;
  File? _currentActiveFile;
  int? _androidMediaStoreSinkId;
  DigestSink? _digestSink;
  ByteConversionSink? _shaSink;

  int _bytesTransferredTotal = 0;
  final Stopwatch _stopwatch = Stopwatch();
  int _lastSampleTime = 0;
  int _lastSampleBytes = 0;
  double _currentSpeedMBs = 0.0;
  bool _isCancelled = false;
  String? _lastError;
  int _filesSaved = 0;
  String _lastSavedLocation = 'Downloads/TextCast';

  // Serialize all incoming control messages and binary chunks in FIFO order
  Future<void> _opQueue = Future.value();

  Future<void> _enqueue(Future<void> Function() task) {
    final next = _opQueue.then((_) => task()).catchError((Object e) {
      _lastError = e.toString();
      _emitProgress(
        state: TransferState.failed,
        currentFileIndex: _currentFileIndex >= 0 ? _currentFileIndex + 1 : 0,
        totalFiles: _currentManifest?.totalFiles ?? 0,
        currentFileName: _currentActiveFile?.path ?? '',
        bytesTransferred: _bytesTransferredTotal,
        totalBytes: _currentManifest?.totalBytes ?? 0,
        speedMBs: 0,
        errorMessage: 'Save error: $e',
      );
    });
    _opQueue = next;
    return next;
  }

  FileReceiverService({required this.sendToSocket, this.getPeerIp}) {
    if (Platform.isAndroid) {
      _tcpSub = AndroidStorageShareService.onTcpProgress.listen((map) {
        if (map['direction'] != 'receive') return;
        final stateStr = map['state']?.toString() ?? 'transferring';
        TransferState state;
        switch (stateStr) {
          case 'negotiating':
            state = TransferState.negotiating;
            break;
          case 'completed':
            state = TransferState.completed;
            break;
          case 'cancelled':
            state = TransferState.cancelled;
            break;
          case 'failed':
            state = TransferState.failed;
            break;
          default:
            state = TransferState.transferring;
        }
        _emitProgress(
          state: state,
          currentFileIndex: (map['currentFileIndex'] as num?)?.toInt() ?? 0,
          totalFiles: (map['totalFiles'] as num?)?.toInt() ?? 0,
          currentFileName: map['currentFileName']?.toString() ?? '',
          bytesTransferred: (map['bytesTransferred'] as num?)?.toInt() ?? 0,
          totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
          speedMBs: (map['speedMBs'] as num?)?.toDouble() ?? 0.0,
          errorMessage: map['errorMessage']?.toString(),
        );
      });
    }
  }

  /// Resolve default storage directory for incoming files
  Future<String> getDefaultDownloadDir() async {
    if (Platform.isWindows) {
      final userProfile = Platform.environment['USERPROFILE'] ?? 'C:\\Users\\Public';
      final downloadPath = p.join(userProfile, 'Downloads', 'TextCast');
      final dir = Directory(downloadPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return downloadPath;
    } else if (Platform.isAndroid) {
      // Primary shared Downloads folder on Android: /storage/emulated/0/Download/TextCast
      final standardDownload = Directory('/storage/emulated/0/Download/TextCast');
      try {
        if (!await standardDownload.exists()) {
          await standardDownload.create(recursive: true);
        }
        return standardDownload.path;
      } catch (_) {
        // Fallback to app documents or external storage if restricted
        final extDir = await getExternalStorageDirectory();
        if (extDir != null) {
          final target = Directory(p.join(extDir.path, 'TextCast'));
          if (!await target.exists()) {
            await target.create(recursive: true);
          }
          return target.path;
        }
        final docDir = await getApplicationDocumentsDirectory();
        return docDir.path;
      }
    }
    final docDir = await getApplicationDocumentsDirectory();
    return docDir.path;
  }

  /// Process incoming text or JSON control messages (serialized in FIFO order)
  Future<void> handleControlMessage(Map<String, dynamic> msg) {
    return _enqueue(() => _processControlMessage(msg));
  }

  Future<void> _processControlMessage(Map<String, dynamic> msg) async {
    final cmd = msg['cmd']?.toString();

    if (cmd == 'FILE_OFFER') {
      try {
        await _closeCurrentSink();
        _currentManifest = TransferManifest.fromJson(msg);
        _bytesTransferredTotal = 0;
        _currentFileIndex = -1;
        _isCancelled = false;
        _lastError = null;
        _filesSaved = 0;
        _lastSavedLocation = 'Downloads/TextCast';
        _stopwatch.reset();
        _stopwatch.start();
        _lastSampleTime = 0;
        _lastSampleBytes = 0;

        _emitProgress(
          state: TransferState.negotiating,
          currentFileIndex: 0,
          totalFiles: _currentManifest!.totalFiles,
          currentFileName: 'Incoming offer: ${_currentManifest!.totalFiles} items (${_formatBytes(_currentManifest!.totalBytes)})',
          bytesTransferred: 0,
          totalBytes: _currentManifest!.totalBytes,
          speedMBs: 0,
        );

        final peerIp = getPeerIp?.call();
        final tcpPort = (msg['tcpPort'] as num?)?.toInt();
        if (Platform.isAndroid &&
            msg['transport'] == 'tcp' &&
            tcpPort != null &&
            peerIp != null &&
            peerIp.isNotEmpty) {
          final tcpItems = _currentManifest!.items
              .map((it) => {
                    'index': it.index,
                    'relativePath': it.relativePath,
                    'size': it.size,
                  })
              .toList();
          await AndroidStorageShareService.startTcpReceive(
            host: peerIp,
            port: tcpPort,
            transferId: _currentManifest!.transferId,
            items: tcpItems,
            totalBytes: _currentManifest!.totalBytes,
          );
          return;
        }

        // Auto-accept transfer and send acceptance back (WebSocket fallback)
        sendToSocket(jsonEncode({
          'cmd': 'FILE_ACCEPT',
          'transferId': _currentManifest!.transferId,
        }));

        _emitProgress(
          state: TransferState.transferring,
          currentFileIndex: 0,
          totalFiles: _currentManifest!.totalFiles,
          currentFileName: 'Starting transfer...',
          bytesTransferred: 0,
          totalBytes: _currentManifest!.totalBytes,
          speedMBs: 0,
        );
      } catch (e) {
        sendToSocket(jsonEncode({
          'cmd': 'FILE_REJECT',
          'transferId': msg['transferId'],
          'reason': e.toString(),
        }));
      }
    } else if (cmd == 'FILE_FINISH') {
      final fileIdx = (msg['fileIndex'] as num?)?.toInt();
      if (fileIdx != null && fileIdx != _currentFileIndex && _currentManifest != null && fileIdx < _currentManifest!.items.length) {
        // Handle 0-byte files for which no binary chunk was sent
        await _openSinkForFile(fileIdx);
      }
      await _finalizeCurrentFile(msg['sha256']?.toString() ?? '');
    } else if (cmd == 'TRANSFER_COMPLETE') {
      await _closeCurrentSink();
      _stopwatch.stop();

      if (_lastError != null) {
        _emitProgress(
          state: TransferState.failed,
          currentFileIndex: _filesSaved,
          totalFiles: _currentManifest?.totalFiles ?? 0,
          currentFileName: '',
          bytesTransferred: _bytesTransferredTotal,
          totalBytes: _currentManifest?.totalBytes ?? _bytesTransferredTotal,
          speedMBs: 0,
          errorMessage: _lastError,
        );
      } else {
        _emitProgress(
          state: TransferState.completed,
          currentFileIndex: _filesSaved,
          totalFiles: _currentManifest?.totalFiles ?? 0,
          currentFileName: 'Saved $_filesSaved file(s) to $_lastSavedLocation',
          bytesTransferred: _bytesTransferredTotal,
          totalBytes: _currentManifest?.totalBytes ?? _bytesTransferredTotal,
          speedMBs: _currentSpeedMBs,
        );
      }
    } else if (cmd == 'TRANSFER_CANCEL') {
      await _cancelInternal(notifyRemote: false);
    }
  }

  Future<void> _openSinkForFile(int fileIndex) async {
    await _closeCurrentSink();
    _currentFileIndex = fileIndex;

    if (_currentManifest == null || fileIndex < 0 || fileIndex >= _currentManifest!.items.length) {
      return;
    }

    final item = _currentManifest!.items[fileIndex];

    if (Platform.isAndroid) {
      try {
        _androidMediaStoreSinkId = await AndroidStorageShareService.createMediaStoreDownload(
          item.relativePath,
          mimeType: 'application/octet-stream',
        );
        if (_androidMediaStoreSinkId != null) {
          _lastSavedLocation = 'Downloads/TextCast';
          _filesSaved++;
        }
      } catch (e) {
        _androidMediaStoreSinkId = null;
        _lastError = 'MediaStore create failed: $e';
      }
    }

    if (_androidMediaStoreSinkId == null) {
      final baseDir = await getDefaultDownloadDir();
      final targetPath = p.join(baseDir, item.relativePath);

      final targetFile = File(targetPath);
      final parentDir = targetFile.parent;
      if (!await parentDir.exists()) {
        await parentDir.create(recursive: true);
      }

      _currentActiveFile = targetFile;
      _currentFileSink = targetFile.openWrite();
      _lastSavedLocation = baseDir;
      _lastError = null; // Fallback succeeded
      _filesSaved++;
    }

    _digestSink = DigestSink();
    _shaSink = sha256.startChunkedConversion(_digestSink!);
  }

  /// Process an incoming binary chunk directly to disk (serialized in FIFO order)
  Future<void> handleBinaryChunk(Uint8List bytes) {
    return _enqueue(() => _processBinaryChunk(bytes));
  }

  Future<void> _processBinaryChunk(Uint8List bytes) async {
    if (_isCancelled || _currentManifest == null) return;

    final chunk = FileChunk.fromBytes(bytes);
    if (chunk == null) return;

    // Check if we need to open a new file sink
    if (chunk.fileIndex != _currentFileIndex) {
      await _openSinkForFile(chunk.fileIndex);
    }

    // Direct write to disk / MediaStore sink without buffering in RAM
    if (_androidMediaStoreSinkId != null) {
      final ok = await AndroidStorageShareService.writeMediaStoreChunk(_androidMediaStoreSinkId!, chunk.payload);
      if (!ok) {
        throw StateError('Failed to write chunk to MediaStore sink $_androidMediaStoreSinkId');
      }
      _shaSink?.add(chunk.payload);
      _bytesTransferredTotal += chunk.payload.length;
    } else if (_currentFileSink != null) {
      _currentFileSink!.add(chunk.payload);
      _shaSink?.add(chunk.payload);
      _bytesTransferredTotal += chunk.payload.length;
    } else {
      throw StateError('No open file sink for chunk ${chunk.fileIndex}:${chunk.chunkIndex}');
    }

    // Update speed calculations every 250ms
    final elapsedMs = _stopwatch.elapsedMilliseconds;
    if (elapsedMs - _lastSampleTime >= 250) {
      final bytesDelta = _bytesTransferredTotal - _lastSampleBytes;
      final timeDeltaSec = (elapsedMs - _lastSampleTime) / 1000.0;
      _currentSpeedMBs = timeDeltaSec > 0 ? (bytesDelta / (1024 * 1024)) / timeDeltaSec : 0.0;
      _lastSampleTime = elapsedMs;
      _lastSampleBytes = _bytesTransferredTotal;

      final item = _currentFileIndex < _currentManifest!.items.length
          ? _currentManifest!.items[_currentFileIndex]
          : null;

      _emitProgress(
        state: TransferState.transferring,
        currentFileIndex: _currentFileIndex + 1,
        totalFiles: _currentManifest!.totalFiles,
        currentFileName: item?.relativePath ?? '',
        bytesTransferred: _bytesTransferredTotal,
        totalBytes: _currentManifest!.totalBytes,
        speedMBs: _currentSpeedMBs,
      );
    }
  }

  Future<void> _finalizeCurrentFile(String expectedSha256) async {
    if (_currentFileSink == null && _androidMediaStoreSinkId == null) return;

    _shaSink?.close();
    final calculatedSha256 = _digestSink?.value?.toString() ?? '';

    await _closeCurrentSink();

    if (expectedSha256.isNotEmpty &&
        calculatedSha256.isNotEmpty &&
        expectedSha256.toLowerCase() != calculatedSha256.toLowerCase()) {
      _emitProgress(
        state: TransferState.failed,
        currentFileIndex: _currentFileIndex + 1,
        totalFiles: _currentManifest?.totalFiles ?? 0,
        currentFileName: _currentActiveFile?.path ?? '',
        bytesTransferred: _bytesTransferredTotal,
        totalBytes: _currentManifest?.totalBytes ?? 0,
        speedMBs: 0,
        errorMessage: 'Checksum verification failed on ${_currentActiveFile?.path}',
      );
    }
  }

  Future<void> _closeCurrentSink() async {
    if (_androidMediaStoreSinkId != null) {
      final sinkId = _androidMediaStoreSinkId!;
      _androidMediaStoreSinkId = null;
      try {
        final ok = await AndroidStorageShareService.finishMediaStoreDownload(sinkId);
        if (!ok) {
          _lastError = 'Failed to finalize MediaStore file (sink $sinkId)';
        }
      } catch (e) {
        _lastError = 'MediaStore finalize failed: $e';
      }
    }
    if (_currentFileSink != null) {
      final sink = _currentFileSink!;
      _currentFileSink = null;
      try {
        await sink.flush();
        await sink.close();
      } catch (e) {
        _lastError = 'File close failed: $e';
      }
    }
  }

  Future<void> cancel() {
    _isCancelled = true;
    return _enqueue(() => _cancelInternal(notifyRemote: true));
  }

  Future<void> _cancelInternal({required bool notifyRemote}) async {
    _isCancelled = true;
    if (_androidMediaStoreSinkId != null) {
      try {
        await AndroidStorageShareService.cancelMediaStoreDownload(_androidMediaStoreSinkId!);
      } catch (_) {}
      _androidMediaStoreSinkId = null;
    }
    await _closeCurrentSink();
    if (_currentActiveFile != null && await _currentActiveFile!.exists()) {
      try {
        await _currentActiveFile!.delete();
      } catch (_) {}
    }

    if (Platform.isAndroid) {
      await AndroidStorageShareService.cancelTcpTransfer();
    }
    if (notifyRemote && _currentManifest != null) {
      sendToSocket(jsonEncode({
        'cmd': 'TRANSFER_CANCEL',
        'transferId': _currentManifest!.transferId,
      }));
    }

    _emitProgress(
      state: TransferState.cancelled,
      currentFileIndex: 0,
      totalFiles: 0,
      currentFileName: '',
      bytesTransferred: 0,
      totalBytes: 0,
      speedMBs: 0,
      errorMessage: 'Transfer cancelled',
    );
  }

  void _emitProgress({
    required TransferState state,
    required int currentFileIndex,
    required int totalFiles,
    required String currentFileName,
    required int bytesTransferred,
    required int totalBytes,
    required double speedMBs,
    String? errorMessage,
  }) {
    if (!_progressController.isClosed) {
      _progressController.add(TransferProgress(
        transferId: _currentManifest?.transferId ?? '',
        state: state,
        currentFileIndex: currentFileIndex,
        totalFiles: totalFiles,
        currentFileName: currentFileName,
        bytesTransferred: bytesTransferred,
        totalBytes: totalBytes,
        speedMBs: speedMBs,
        errorMessage: errorMessage,
      ));
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  void dispose() {
    _tcpSub?.cancel();
    _progressController.close();
  }
}
