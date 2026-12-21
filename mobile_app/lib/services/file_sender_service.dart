import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'transfer_models.dart';
import 'android_storage_share_service.dart';

class DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

class PreparedFile {
  final File file;
  final String relativePath;
  final int size;

  PreparedFile({
    required this.file,
    required this.relativePath,
    required this.size,
  });
}

class PreparedTransferItem {
  final String relativePath;
  final int size;
  final Stream<List<int>> Function() openRead;
  final String? sourcePath;
  final String? sourceUri;

  PreparedTransferItem({
    required this.relativePath,
    required this.size,
    required this.openRead,
    this.sourcePath,
    this.sourceUri,
  });
}

class FileSenderService {
  final void Function(dynamic message) sendToSocket;
  final String? Function()? getPeerIp;
  final StreamController<TransferProgress> _progressController =
      StreamController<TransferProgress>.broadcast();

  Stream<TransferProgress> get progressStream => _progressController.stream;

  bool _isCancelled = false;
  String? _activeTransferId;
  Completer<bool>? _acceptCompleter;
  int? _acceptedTcpPort;
  StreamSubscription<Map<dynamic, dynamic>>? _tcpSub;

  FileSenderService({required this.sendToSocket, this.getPeerIp});

  /// 32-bit hash of a string ID for binary chunk header
  static int hashTransferId(String id) {
    int hash = 5381;
    for (int i = 0; i < id.length; i++) {
      hash = ((hash << 5) + hash) + id.codeUnitAt(i);
      hash = hash & 0xFFFFFFFF;
    }
    return hash;
  }

  /// Scan a list of file and directory paths recursively and construct file items
  Future<List<PreparedFile>> prepareFiles(List<String> paths) async {
    final List<PreparedFile> prepared = [];

    for (final rawPath in paths) {
      final type = await FileSystemEntity.type(rawPath);
      if (type == FileSystemEntityType.file) {
        final f = File(rawPath);
        final size = await f.length();
        prepared.add(PreparedFile(
          file: f,
          relativePath: p.basename(rawPath),
          size: size,
        ));
      } else if (type == FileSystemEntityType.directory) {
        final dir = Directory(rawPath);

        await for (final entity in dir.list(recursive: true, followLinks: false)) {
          if (entity is File) {
            final size = await entity.length();
            final rel = p.relative(entity.path, from: p.dirname(rawPath));
            // Normalize path separators to forward slashes for cross-platform consistency
            final normalizedRel = rel.replaceAll(r'\', '/');
            prepared.add(PreparedFile(
              file: entity,
              relativePath: normalizedRel,
              size: size,
            ));
          }
        }
      }
    }
    return prepared;
  }

  /// Handle incoming control message from peer
  void handleControlMessage(Map<String, dynamic> msg) {
    final cmd = msg['cmd']?.toString();
    final transferId = msg['transferId']?.toString();

    if (transferId != _activeTransferId) return;

    if (cmd == 'FILE_ACCEPT') {
      final transport = msg['transport']?.toString();
      final tcpPort = (msg['tcpPort'] as num?)?.toInt();
      if (transport == 'tcp' && tcpPort != null) {
        _acceptedTcpPort = tcpPort;
      } else {
        _acceptedTcpPort = null;
      }
      if (!(_acceptCompleter?.isCompleted ?? true)) {
        _acceptCompleter?.complete(true);
      }
    } else if (cmd == 'FILE_REJECT') {
      if (!(_acceptCompleter?.isCompleted ?? true)) {
        _acceptCompleter?.complete(false);
      }
    } else if (cmd == 'TRANSFER_CANCEL') {
      cancel();
    }
  }

  /// Cancel any currently active transfer
  void cancel() {
    _isCancelled = true;
    if (Platform.isAndroid) {
      AndroidStorageShareService.cancelTcpTransfer();
    }
    if (_activeTransferId != null) {
      sendToSocket(jsonEncode({
        'cmd': 'TRANSFER_CANCEL',
        'transferId': _activeTransferId,
      }));
      _emitProgress(
        state: TransferState.cancelled,
        currentFileIndex: 0,
        totalFiles: 0,
        currentFileName: '',
        bytesTransferred: 0,
        totalBytes: 0,
        speedMBs: 0,
        errorMessage: 'Transfer cancelled by user',
      );
    }
  }

  /// Initiate transfer for a list of paths
  Future<bool> startTransfer(List<String> rawPaths) async {
    _emitProgress(
      state: TransferState.negotiating,
      currentFileIndex: 0,
      totalFiles: 0,
      currentFileName: 'Scanning files...',
      bytesTransferred: 0,
      totalBytes: 0,
      speedMBs: 0,
    );

    final preparedFiles = await prepareFiles(rawPaths);
    if (preparedFiles.isEmpty) {
      _emitProgress(
        state: TransferState.failed,
        currentFileIndex: 0,
        totalFiles: 0,
        currentFileName: '',
        bytesTransferred: 0,
        totalBytes: 0,
        speedMBs: 0,
        errorMessage: 'No files found to transfer',
      );
      return false;
    }

    final items = preparedFiles.map((p) => PreparedTransferItem(
      relativePath: p.relativePath,
      size: p.size,
      openRead: p.file.openRead,
      sourcePath: p.file.path,
    )).toList();

    return startTransferWithItems(items);
  }

  /// Core transfer engine for both standard disk files and Android content:// streams
  Future<bool> startTransferWithItems(List<PreparedTransferItem> items) async {
    _isCancelled = false;
    final transferId = DateTime.now().millisecondsSinceEpoch.toRadixString(16);
    _activeTransferId = transferId;
    final transferIdHash = hashTransferId(transferId);

    if (items.isEmpty) {
      _emitProgress(
        state: TransferState.failed,
        currentFileIndex: 0,
        totalFiles: 0,
        currentFileName: '',
        bytesTransferred: 0,
        totalBytes: 0,
        speedMBs: 0,
        errorMessage: 'No items to transfer',
      );
      return false;
    }

    final int totalBytes = items.fold<int>(0, (sum, f) => sum + f.size);
    final manifestItems = <TransferFileItem>[];

    for (int i = 0; i < items.length; i++) {
      manifestItems.add(TransferFileItem(
        index: i,
        relativePath: items[i].relativePath,
        size: items[i].size,
      ));
    }

    final manifest = TransferManifest(
      transferId: transferId,
      totalFiles: items.length,
      totalBytes: totalBytes,
      items: manifestItems,
    );

    // 2. Send FILE_OFFER to peer (advertise native raw TCP channel on Android)
    final peerIp = getPeerIp?.call();
    final canUseTcp = Platform.isAndroid &&
        peerIp != null &&
        peerIp.isNotEmpty &&
        items.every((it) => (it.sourcePath != null && it.sourcePath!.isNotEmpty) || (it.sourceUri != null && it.sourceUri!.isNotEmpty));

    _acceptedTcpPort = null;
    _acceptCompleter = Completer<bool>();
    final offerMap = jsonDecode(manifest.encode()) as Map<String, dynamic>;
    if (canUseTcp) {
      offerMap['transport'] = 'tcp';
      offerMap['tcpPort'] = 8768;
    }
    sendToSocket(jsonEncode(offerMap));

    // Wait for peer acceptance (with a 30s timeout)
    bool accepted = false;
    try {
      accepted = await _acceptCompleter!.future.timeout(const Duration(seconds: 30));
    } catch (_) {
      accepted = false;
    }

    if (!accepted || _isCancelled) {
      _emitProgress(
        state: _isCancelled ? TransferState.cancelled : TransferState.failed,
        currentFileIndex: 0,
        totalFiles: items.length,
        currentFileName: '',
        bytesTransferred: 0,
        totalBytes: totalBytes,
        speedMBs: 0,
        errorMessage: _isCancelled ? 'Transfer cancelled' : 'Receiver rejected or did not respond',
      );
      return false;
    }

    // Fast path: stream natively in Kotlin over raw TCP socket (Blip-style)
    if (canUseTcp && _acceptedTcpPort != null) {
      await _tcpSub?.cancel();
      final tcpDone = Completer<bool>();
      _tcpSub = AndroidStorageShareService.onTcpProgress.listen((map) {
        if (map['direction'] != 'send') return;
        final stateStr = map['state']?.toString() ?? 'transferring';
        final state = _parseState(stateStr);
        _emitProgress(
          state: state,
          currentFileIndex: (map['currentFileIndex'] as num?)?.toInt() ?? 0,
          totalFiles: (map['totalFiles'] as num?)?.toInt() ?? items.length,
          currentFileName: map['currentFileName']?.toString() ?? '',
          bytesTransferred: (map['bytesTransferred'] as num?)?.toInt() ?? 0,
          totalBytes: (map['totalBytes'] as num?)?.toInt() ?? totalBytes,
          speedMBs: (map['speedMBs'] as num?)?.toDouble() ?? 0.0,
          errorMessage: map['errorMessage']?.toString(),
        );
        if (!tcpDone.isCompleted &&
            (state == TransferState.completed || state == TransferState.failed || state == TransferState.cancelled)) {
          tcpDone.complete(state == TransferState.completed);
        }
      });

      final tcpItems = <Map<String, dynamic>>[];
      for (int i = 0; i < items.length; i++) {
        tcpItems.add({
          'index': i,
          'relativePath': items[i].relativePath,
          'size': items[i].size,
          'path': items[i].sourcePath,
          'uri': items[i].sourceUri,
        });
      }

      await AndroidStorageShareService.startTcpSend(
        host: peerIp,
        port: _acceptedTcpPort!,
        transferId: transferId,
        items: tcpItems,
        totalBytes: totalBytes,
      );

      final ok = await tcpDone.future;
      await _tcpSub?.cancel();
      _tcpSub = null;
      return ok;
    }

    // 3. Stream files chunk by chunk
    int overallBytesTransferred = 0;
    final stopwatch = Stopwatch()..start();
    int lastSampleTime = 0;
    int lastSampleBytes = 0;
    double currentSpeedMBs = 0.0;

    for (int fileIdx = 0; fileIdx < items.length; fileIdx++) {
      if (_isCancelled) break;

      final prep = items[fileIdx];
      int chunkIdx = 0;
      final digestSink = DigestSink();
      final shaSink = sha256.startChunkedConversion(digestSink);

      // Open read stream with direct chunking
      Stream<List<int>> readStream = prep.openRead();

      await for (final List<int> rawChunk in readStream) {
        if (_isCancelled) break;

        final chunkBytes = rawChunk is Uint8List ? rawChunk : Uint8List.fromList(rawChunk);
        shaSink.add(chunkBytes);

        final chunkFrame = FileChunk(
          transferIdHash: transferIdHash,
          fileIndex: fileIdx,
          chunkIndex: chunkIdx++,
          payload: chunkBytes,
        );

        // Send binary frame directly to socket
        sendToSocket(chunkFrame.toBytes());

        overallBytesTransferred += chunkBytes.length;

        // Speed sampling every 250ms
        final elapsedMs = stopwatch.elapsedMilliseconds;
        if (elapsedMs - lastSampleTime >= 250) {
          final bytesDelta = overallBytesTransferred - lastSampleBytes;
          final timeDeltaSec = (elapsedMs - lastSampleTime) / 1000.0;
          currentSpeedMBs = timeDeltaSec > 0 ? (bytesDelta / (1024 * 1024)) / timeDeltaSec : 0.0;
          lastSampleTime = elapsedMs;
          lastSampleBytes = overallBytesTransferred;

          _emitProgress(
            state: TransferState.transferring,
            currentFileIndex: fileIdx + 1,
            totalFiles: items.length,
            currentFileName: prep.relativePath,
            bytesTransferred: overallBytesTransferred,
            totalBytes: totalBytes,
            speedMBs: currentSpeedMBs,
          );
        }
      }

      shaSink.close();
      final calculatedSha256 = digestSink.value?.toString() ?? '';

      // Send FILE_FINISH with verified SHA-256 for this file
      sendToSocket(jsonEncode({
        'cmd': 'FILE_FINISH',
        'transferId': transferId,
        'fileIndex': fileIdx,
        'sha256': calculatedSha256,
      }));
    }

    if (_isCancelled) {
      return false;
    }

    // 4. Send TRANSFER_COMPLETE
    sendToSocket(jsonEncode({
      'cmd': 'TRANSFER_COMPLETE',
      'transferId': transferId,
      'totalBytes': overallBytesTransferred,
    }));

    _emitProgress(
      state: TransferState.completed,
      currentFileIndex: items.length,
      totalFiles: items.length,
      currentFileName: 'Transfer complete',
      bytesTransferred: totalBytes,
      totalBytes: totalBytes,
      speedMBs: currentSpeedMBs,
    );

    return true;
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
        transferId: _activeTransferId ?? '',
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

  TransferState _parseState(String s) {
    switch (s) {
      case 'negotiating':
        return TransferState.negotiating;
      case 'transferring':
        return TransferState.transferring;
      case 'completed':
        return TransferState.completed;
      case 'cancelled':
        return TransferState.cancelled;
      case 'failed':
        return TransferState.failed;
      default:
        return TransferState.transferring;
    }
  }

  void dispose() {
    _tcpSub?.cancel();
    _progressController.close();
  }
}
