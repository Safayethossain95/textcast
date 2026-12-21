import 'dart:convert';
import 'dart:typed_data';

/// Magic byte to identify binary file chunks (ASCII 'F' = 0x46)
const int kFileChunkMagic = 0x46;
const int kChunkHeaderSize = 17; // 1 (magic) + 4 (transferId) + 4 (fileIndex) + 4 (chunkIndex) + 4 (size)
const int kDefaultChunkSize = 128 * 1024; // 128 KB streaming buffer

/// Status of an ongoing transfer
enum TransferState {
  idle,
  negotiating,
  transferring,
  verifying,
  completed,
  cancelled,
  failed,
}

/// Information about a single file in a transfer batch
class TransferFileItem {
  final int index;
  final String relativePath;
  final int size;
  final String sha256;

  TransferFileItem({
    required this.index,
    required this.relativePath,
    required this.size,
    this.sha256 = '',
  });

  Map<String, dynamic> toJson() => {
        'index': index,
        'relativePath': relativePath,
        'size': size,
        'sha256': sha256,
      };

  factory TransferFileItem.fromJson(Map<String, dynamic> json) {
    return TransferFileItem(
      index: (json['index'] as num).toInt(),
      relativePath: json['relativePath'] as String,
      size: (json['size'] as num).toInt(),
      sha256: json['sha256'] as String? ?? '',
    );
  }
}

/// Manifest offering a batch of files and folders
class TransferManifest {
  final String transferId;
  final int totalFiles;
  final int totalBytes;
  final List<TransferFileItem> items;

  TransferManifest({
    required this.transferId,
    required this.totalFiles,
    required this.totalBytes,
    required this.items,
  });

  Map<String, dynamic> toJson() => {
        'cmd': 'FILE_OFFER',
        'transferId': transferId,
        'totalFiles': totalFiles,
        'totalBytes': totalBytes,
        'items': items.map((i) => i.toJson()).toList(),
      };

  factory TransferManifest.fromJson(Map<String, dynamic> json) {
    final rawItems = json['items'] as List<dynamic>? ?? [];
    return TransferManifest(
      transferId: json['transferId'] as String,
      totalFiles: (json['totalFiles'] as num).toInt(),
      totalBytes: (json['totalBytes'] as num).toInt(),
      items: rawItems.map((e) => TransferFileItem.fromJson(e as Map<String, dynamic>)).toList(),
    );
  }

  String encode() => jsonEncode(toJson());
}

/// Binary chunk framing parser & builder
class FileChunk {
  final int transferIdHash;
  final int fileIndex;
  final int chunkIndex;
  final Uint8List payload;

  FileChunk({
    required this.transferIdHash,
    required this.fileIndex,
    required this.chunkIndex,
    required this.payload,
  });

  /// Pack chunk header + payload into a single binary frame
  Uint8List toBytes() {
    final byteData = ByteData(kChunkHeaderSize + payload.length);
    byteData.setUint8(0, kFileChunkMagic);
    byteData.setUint32(1, transferIdHash, Endian.big);
    byteData.setUint32(5, fileIndex, Endian.big);
    byteData.setUint32(9, chunkIndex, Endian.big);
    byteData.setUint32(13, payload.length, Endian.big);

    final result = byteData.buffer.asUint8List();
    result.setRange(kChunkHeaderSize, kChunkHeaderSize + payload.length, payload);
    return result;
  }

  /// Try parsing raw binary data into a FileChunk
  static FileChunk? fromBytes(Uint8List bytes) {
    if (bytes.length < kChunkHeaderSize) return null;
    if (bytes[0] != kFileChunkMagic) return null;

    final view = ByteData.sublistView(bytes);
    final transferIdHash = view.getUint32(1, Endian.big);
    final fileIndex = view.getUint32(5, Endian.big);
    final chunkIndex = view.getUint32(9, Endian.big);
    final size = view.getUint32(13, Endian.big);

    if (bytes.length < kChunkHeaderSize + size) return null;

    // Copy to a zero-offset Uint8List so platform channels always read exact payload bytes
    final payload = Uint8List.fromList(
      Uint8List.sublistView(bytes, kChunkHeaderSize, kChunkHeaderSize + size),
    );
    return FileChunk(
      transferIdHash: transferIdHash,
      fileIndex: fileIndex,
      chunkIndex: chunkIndex,
      payload: payload,
    );
  }
}

/// Live progress notification emitted during transfer
class TransferProgress {
  final String transferId;
  final TransferState state;
  final int currentFileIndex;
  final int totalFiles;
  final String currentFileName;
  final int bytesTransferred;
  final int totalBytes;
  final double speedMBs;
  final String? errorMessage;

  TransferProgress({
    required this.transferId,
    required this.state,
    required this.currentFileIndex,
    required this.totalFiles,
    required this.currentFileName,
    required this.bytesTransferred,
    required this.totalBytes,
    required this.speedMBs,
    this.errorMessage,
  });

  double get progressPercentage => totalBytes > 0 ? (bytesTransferred / totalBytes).clamp(0.0, 1.0) : 0.0;
}
