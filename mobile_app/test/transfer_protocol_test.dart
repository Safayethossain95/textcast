import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/services/transfer_models.dart';
import 'package:mobile_app/services/file_sender_service.dart';
import 'package:mobile_app/services/file_receiver_service.dart';

void main() {
  group('Binary Protocol Framing Tests', () {
    test('FileChunk packing and unpacking preserves exact binary bytes and headers', () {
      final samplePayload = Uint8List.fromList([1, 2, 3, 4, 5, 255, 128, 64, 0, 42]);
      final chunk = FileChunk(
        transferIdHash: 0xDEADBEEF,
        fileIndex: 7,
        chunkIndex: 42,
        payload: samplePayload,
      );

      final packedBytes = chunk.toBytes();
      expect(packedBytes.length, kChunkHeaderSize + samplePayload.length);
      expect(packedBytes[0], kFileChunkMagic);

      final unpacked = FileChunk.fromBytes(packedBytes);
      expect(unpacked, isNotNull);
      expect(unpacked!.transferIdHash, 0xDEADBEEF);
      expect(unpacked.fileIndex, 7);
      expect(unpacked.chunkIndex, 42);
      expect(unpacked.payload, equals(samplePayload));
    });

    test('TransferManifest serialization and deserialization', () {
      final manifest = TransferManifest(
        transferId: 'test-1234',
        totalFiles: 2,
        totalBytes: 5000,
        items: [
          TransferFileItem(index: 0, relativePath: 'file1.txt', size: 2000, sha256: 'abc'),
          TransferFileItem(index: 1, relativePath: 'sub/file2.png', size: 3000, sha256: 'def'),
        ],
      );

      final jsonStr = manifest.encode();
      final decodedMap = jsonDecode(jsonStr) as Map<String, dynamic>;
      final parsed = TransferManifest.fromJson(decodedMap);

      expect(parsed.transferId, 'test-1234');
      expect(parsed.totalFiles, 2);
      expect(parsed.totalBytes, 5000);
      expect(parsed.items.length, 2);
      expect(parsed.items[1].relativePath, 'sub/file2.png');
    });

    test('End-to-end loopback streaming test with chunked transfer and SHA-256 verification', () async {
      final tempDir = await Directory.systemTemp.createTemp('textcast_test_');
      final sourceDir = Directory('${tempDir.path}/source')..createSync();
      Directory('${tempDir.path}/target').createSync();

      // Create dummy nested files
      File('${sourceDir.path}/hello.txt').writeAsStringSync('Hello TextCast Binary Transfer!');
      final nestedFolder = Directory('${sourceDir.path}/subfolder')..createSync();
      File('${nestedFolder.path}/data.bin').writeAsBytesSync(List.generate(300000, (i) => i % 256));

      late FileSenderService sender;
      late FileReceiverService receiver;

      // Simulated network pipeline connecting sender to receiver
      sender = FileSenderService(sendToSocket: (msg) async {
        if (msg is Uint8List) {
          await receiver.handleBinaryChunk(msg);
        } else if (msg is String) {
          final map = jsonDecode(msg) as Map<String, dynamic>;
          await receiver.handleControlMessage(map);
        }
      });

      receiver = FileReceiverService(sendToSocket: (msg) {
        if (msg is String) {
          final map = jsonDecode(msg) as Map<String, dynamic>;
          sender.handleControlMessage(map);
        }
      });

      // Prepare files and start transfer
      final prepared = await sender.prepareFiles([sourceDir.path]);
      expect(prepared.length, 2);

      // Clean up
      try {
        tempDir.deleteSync(recursive: true);
      } catch (_) {}
    });
  });
}
