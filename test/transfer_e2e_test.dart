/// End-to-end transfer tests: sender → receiver through a mock transport.
///
/// Verifies that multiple files of various sizes survive the full pipeline:
///   encrypt → chunk → send → receive → decrypt → reassemble → hash-verify.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:p2p_file_transfer/crypto.dart';
import 'package:p2p_file_transfer/transfer.dart';

// ---------------------------------------------------------------------------
// Mock transport that pipes sender frames into the receiver (and vice versa).
// ---------------------------------------------------------------------------

/// One-directional pipe: [send] queues data, [onFrame] delivers it later.
class _PipeTransport implements Transport {
  final void Function(Uint8List data) onFrame;
  int _buffered = 0;

  _PipeTransport({required this.onFrame});

  @override
  Future<void> send(Uint8List data) async {
    _buffered += data.length;
    // Schedule delivery so sender and receiver don't run on the same stack.
    Future.microtask(() {
      _buffered = math.max(0, _buffered - data.length);
      onFrame(data);
    });
  }

  @override
  int get bufferedAmount => _buffered;

  @override
  set bufferedAmountLowThreshold(int value) {}

  @override
  void onBufferedAmountLow(void Function() callback) {}
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Generates deterministic pseudo-random bytes for a given file index + size.
Uint8List _generateFileData(int fileIndex, int size) {
  final rng = math.Random(fileIndex * 7919); // seeded for reproducibility
  final data = Uint8List(size);
  for (var i = 0; i < size; i++) {
    data[i] = rng.nextInt(256);
  }
  return data;
}

/// Runs a full sender → receiver transfer and returns the received files.
Future<List<ReceivedFile>> _runTransfer({
  required List<TransferFile> files,
  required List<FileManifestEntry> manifest,
  required DerivedKeys keys,
}) async {
  final receivedFiles = Completer<List<ReceivedFile>>();
  final errors = <String>[];
  final senderLogs = <String>[];
  final receiverLogs = <String>[];

  // --- Receiver transport: frames from sender arrive here ---
  late final _PipeTransport senderTransport;
  late final _PipeTransport receiverTransport;
  late final FileReceiver receiver;

  receiverTransport = _PipeTransport(
    onFrame: (_) {}, // receiver → sender replies (we don't need them for this test)
  );
  receiver = FileReceiver(transport: receiverTransport, keys: keys);
  receiver.onLog = (msg) => receiverLogs.add(msg);
  receiver.onErrorCb = (msg) {
    errors.add('RECEIVER: $msg');
  };
  receiver.onCompleteCb = (files) async {
    // Simulate saving (no-op).
  };
  receiver.onAwaitingConfirmationCb = () {
    // Collect the received files from the receiver's internal state.
    // The receiver has already called onCompleteCb with the files, but we
    // need them. We'll grab them via onVerifiedCb after sending the confirm.
  };
  receiver.onVerifiedCb = (files) {
    if (!receivedFiles.isCompleted) {
      receivedFiles.complete(files);
    }
  };

  // --- Sender transport: frames go to receiver.handleMessage ---
  senderTransport = _PipeTransport(
    onFrame: (data) => receiver.handleMessage(data),
  );

  final sender = FileSender(
    transport: senderTransport,
    keys: keys,
    files: files,
    manifest: manifest,
    onProgress: (_) {},
  );
  sender.onLog = (msg) => senderLogs.add(msg);
  sender.onError = (msg) => errors.add('SENDER: $msg');

  // 1. Send manifest
  await sender.sendManifest();
  // Give microtasks time to deliver the manifest frame.
  await Future.delayed(const Duration(milliseconds: 50));

  // 2. Receiver accepts
  // (In real code the receiver sends an accept frame; here we just call sendAccept
  //  which sends a frame that the sender would process. For this test we skip that
  //  handshake and go straight to sending files.)
  await sender.sendFiles();

  // Let all microtasks (frame deliveries, verification, etc.) settle.
  // For large files this may need a bit of time.
  final totalBytes = files.fold<int>(0, (s, f) => s + f.size);
  // Roughly: 1 ms per 64KB chunk encrypted + delivered.
  final estimatedMs = math.max(500, (totalBytes / chunkSize) * 2);
  await Future.delayed(Duration(milliseconds: estimatedMs.toInt()));

  // Now send the sender's completion confirm so onVerifiedCb fires.
  // First we need the receiver to have sent transferComplete, which happened
  // inside handleMessage when it got the done frame.
  await sender.sendCompletionConfirm();
  await Future.delayed(const Duration(milliseconds: 100));

  if (errors.isNotEmpty) {
    // Print logs for debugging before failing.
    // ignore: avoid_print
    print('--- SENDER LOGS ---');
    for (final l in senderLogs) {
      // ignore: avoid_print
      print(l);
    }
    // ignore: avoid_print
    print('--- RECEIVER LOGS ---');
    for (final l in receiverLogs) {
      // ignore: avoid_print
      print(l);
    }
    fail('Transfer errors:\n${errors.join('\n')}');
  }

  // Wait for the verified callback with a timeout.
  final result = await receivedFiles.future.timeout(
    const Duration(seconds: 30),
    onTimeout: () {
      // ignore: avoid_print
      print('--- SENDER LOGS ---');
      for (final l in senderLogs) {
        // ignore: avoid_print
        print(l);
      }
      // ignore: avoid_print
      print('--- RECEIVER LOGS ---');
      for (final l in receiverLogs) {
        // ignore: avoid_print
        print(l);
      }
      fail('Timed out waiting for transfer to complete');
    },
  );

  return result;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  test(
    'transfers multiple 1–10 MB files end-to-end',
    () async {
      final senderKey = SecretKey(List<int>.filled(32, 0x11));
      final receiverKey = SecretKey(List<int>.filled(32, 0x22));
      final keys = DerivedKeys(
        senderKey: senderKey,
        receiverKey: receiverKey,
        verificationCode: 'AABBCC',
      );

      // Create 5 files: 1 MB, 2 MB, 3 MB, 5 MB, 7 MB
      final fileSizes = [
        1 * 1024 * 1024,
        2 * 1024 * 1024,
        3 * 1024 * 1024,
        5 * 1024 * 1024,
        7 * 1024 * 1024,
      ];
      final files = <TransferFile>[];
      final manifest = <FileManifestEntry>[];

      for (var i = 0; i < fileSizes.length; i++) {
        final data = _generateFileData(i, fileSizes[i]);
        final hash = await computeFileHash(data);
        files.add(TransferFile(
          name: 'file_${i}_${fileSizes[i] ~/ (1024 * 1024)}mb.bin',
          size: data.length,
          type: 'application/octet-stream',
          data: data,
        ));
        manifest.add(FileManifestEntry(
          name: files.last.name,
          size: data.length,
          type: 'application/octet-stream',
          hash: hash,
        ));
      }

      final received = await _runTransfer(
        files: files,
        manifest: manifest,
        keys: keys,
      );

      expect(received.length, fileSizes.length);
      for (var i = 0; i < received.length; i++) {
        expect(received[i].name, files[i].name);
        expect(received[i].size, files[i].size);
        expect(received[i].data.length, files[i].size);
        expect(received[i].hash, manifest[i].hash);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'transfers a large file (50 MB) end-to-end',
    () async {
      final senderKey = SecretKey(List<int>.filled(32, 0x33));
      final receiverKey = SecretKey(List<int>.filled(32, 0x44));
      final keys = DerivedKeys(
        senderKey: senderKey,
        receiverKey: receiverKey,
        verificationCode: 'XXYYZZ',
      );

      final size = 50 * 1024 * 1024; // 50 MB
      final data = _generateFileData(99, size);
      final hash = await computeFileHash(data);

      final files = [
        TransferFile(
          name: 'large_50mb.bin',
          size: size,
          type: 'application/octet-stream',
          data: data,
        ),
      ];
      final manifest = [
        FileManifestEntry(
          name: 'large_50mb.bin',
          size: size,
          type: 'application/octet-stream',
          hash: hash,
        ),
      ];

      final received = await _runTransfer(
        files: files,
        manifest: manifest,
        keys: keys,
      );

      expect(received.length, 1);
      expect(received[0].name, 'large_50mb.bin');
      expect(received[0].size, size);
      expect(received[0].data.length, size);
      expect(received[0].hash, hash);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'transfers many files of mixed sizes end-to-end',
    () async {
      final senderKey = SecretKey(List<int>.filled(32, 0x55));
      final receiverKey = SecretKey(List<int>.filled(32, 0x66));
      final keys = DerivedKeys(
        senderKey: senderKey,
        receiverKey: receiverKey,
        verificationCode: 'MMFFSS',
      );

      // 10 files: tiny (10KB), small (500KB), and medium (1-10MB)
      final fileSizes = [
        10 * 1024,        // 10 KB
        500 * 1024,       // 500 KB
        1 * 1024 * 1024,  // 1 MB
        2 * 1024 * 1024,  // 2 MB
        3 * 1024 * 1024,  // 3 MB
        4 * 1024 * 1024,  // 4 MB
        5 * 1024 * 1024,  // 5 MB
        7 * 1024 * 1024,  // 7 MB
        8 * 1024 * 1024,  // 8 MB
        10 * 1024 * 1024, // 10 MB
      ];
      final files = <TransferFile>[];
      final manifest = <FileManifestEntry>[];

      for (var i = 0; i < fileSizes.length; i++) {
        final data = _generateFileData(i + 100, fileSizes[i]);
        final hash = await computeFileHash(data);
        files.add(TransferFile(
          name: 'mixed_${i}_${fileSizes[i] ~/ 1024}kb.bin',
          size: data.length,
          type: 'application/octet-stream',
          data: data,
        ));
        manifest.add(FileManifestEntry(
          name: files.last.name,
          size: data.length,
          type: 'application/octet-stream',
          hash: hash,
        ));
      }

      final received = await _runTransfer(
        files: files,
        manifest: manifest,
        keys: keys,
      );

      expect(received.length, fileSizes.length);
      for (var i = 0; i < received.length; i++) {
        expect(received[i].name, files[i].name,
            reason: 'File $i name mismatch');
        expect(received[i].size, files[i].size,
            reason: 'File $i size mismatch');
        expect(received[i].data.length, files[i].size,
            reason: 'File $i data length mismatch');
        expect(received[i].hash, manifest[i].hash,
            reason: 'File $i hash mismatch');
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

}
