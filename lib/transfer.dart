/// Chunked file transfer over a "send/receive bytes" interface.
///
/// - 16 KB chunks with backpressure.
/// - Incremental SHA-256 verification on the receiver side.
/// - Per-file and total progress, speed, ETA.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'crypto.dart';

const chunkSize = 64 * 1024; // 64 KB
const _bufferedAmountLow = 256 * 1024; // 256 KB threshold
const _pipelineDepth = 4; // pre-encrypt this many chunks ahead

// ---------------------------------------------------------------------------
// Transport Interface
// ---------------------------------------------------------------------------

abstract class Transport {
  void send(Uint8List data);
  int get bufferedAmount;
  set bufferedAmountLowThreshold(int value);
  void onBufferedAmountLow(void Function() callback);
}

// ---------------------------------------------------------------------------
// Progress
// ---------------------------------------------------------------------------

class TransferProgress {
  final int fileIndex;
  final String fileName;
  final int fileBytesTransferred;
  final int fileTotalBytes;
  final int totalBytesTransferred;
  final int totalBytes;
  final double speedBps;
  final double etaSeconds;
  final String phase;

  TransferProgress({
    required this.fileIndex,
    required this.fileName,
    required this.fileBytesTransferred,
    required this.fileTotalBytes,
    required this.totalBytesTransferred,
    required this.totalBytes,
    required this.speedBps,
    required this.etaSeconds,
    required this.phase,
  });
}

// ---------------------------------------------------------------------------
// File abstraction for sender
// ---------------------------------------------------------------------------

class TransferFile {
  final String name;
  final int size;
  final String type;
  final Uint8List data;

  TransferFile({
    required this.name,
    required this.size,
    required this.type,
    required this.data,
  });

  Uint8List slice(int start, int end) {
    return data.sublist(start, end);
  }
}

// ---------------------------------------------------------------------------
// Sender
// ---------------------------------------------------------------------------

class FileSender {
  final Transport _transport;
  final DerivedKeys _keys;
  final List<TransferFile> _files;
  final FileManifest _manifest;
  final void Function(TransferProgress) _onProgress;
  final _sendCounter = CounterManager();
  bool _cancelled = false;
  int _totalBytes = 0;
  int _totalSent = 0;
  late DateTime _startTime;

  FileSender({
    required Transport transport,
    required DerivedKeys keys,
    required List<TransferFile> files,
    required FileManifest manifest,
    required void Function(TransferProgress) onProgress,
  }) : _transport = transport,
       _keys = keys,
       _files = files,
       _manifest = manifest,
       _onProgress = onProgress {
    _totalBytes = _files.fold(0, (sum, f) => sum + f.size);
  }

  void cancel() => _cancelled = true;

  Future<void> sendManifest() async {
    final data = Uint8List.fromList(
      utf8.encode(jsonEncode(_manifest.map((e) => e.toJson()).toList())),
    );
    final frame = await encryptFrame(
      _keys.senderKey,
      FrameType.manifest,
      0,
      0,
      _sendCounter.next(),
      data,
    );
    _transport.send(frame);
  }

  Future<void> sendFiles() async {
    _startTime = DateTime.now();
    _transport.bufferedAmountLowThreshold = _bufferedAmountLow;

    for (var fi = 0; fi < _files.length; fi++) {
      if (_cancelled) break;
      await _sendFile(fi);
    }

    if (!_cancelled) {
      final frame = await encryptFrame(
        _keys.senderKey,
        FrameType.done,
        0,
        0,
        _sendCounter.next(),
        Uint8List(0),
      );
      _transport.send(frame);
    }
  }

  Future<void> sendCancel() async {
    _cancelled = true;
    try {
      final frame = await encryptFrame(
        _keys.senderKey,
        FrameType.cancel,
        0,
        0,
        _sendCounter.next(),
        Uint8List(0),
      );
      _transport.send(frame);
    } catch (_) {}
  }

  Future<void> sendCompletionConfirm() async {
    final frame = await encryptFrame(
      _keys.senderKey,
      FrameType.transferCompleteConfirm,
      0,
      0,
      _sendCounter.next(),
      Uint8List(0),
    );
    _transport.send(frame);
  }

  Future<void> _sendFile(int fileIndex) async {
    final file = _files[fileIndex];
    var offset = 0;

    // Pipeline: pre-encrypt chunks ahead while sending
    final pendingFrames = <(Uint8List frame, int chunkLen)>[];
    var encOffset = 0;
    var encChunkIdx = 0;

    // Pre-encrypt first batch
    Future<void> fillPipeline() async {
      while (pendingFrames.length < _pipelineDepth &&
          encOffset < file.size &&
          !_cancelled) {
        final end = math.min(encOffset + chunkSize, file.size);
        final chunk = file.slice(encOffset, end);
        final frame = await encryptFrame(
          _keys.senderKey,
          FrameType.fileChunk,
          fileIndex,
          encChunkIdx,
          _sendCounter.next(),
          chunk,
        );
        pendingFrames.add((frame, chunk.length));
        encOffset = end;
        encChunkIdx++;
      }
    }

    await fillPipeline();

    while (pendingFrames.isNotEmpty && !_cancelled) {
      // Wait for buffer to drain before sending
      while (_transport.bufferedAmount > _bufferedAmountLow) {
        await _waitForDrain();
      }

      // Send all ready frames that fit in the buffer
      while (pendingFrames.isNotEmpty &&
          _transport.bufferedAmount <= _bufferedAmountLow) {
        final (frame, chunkLen) = pendingFrames.removeAt(0);
        _transport.send(frame);
        offset += chunkLen;
        _totalSent += chunkLen;
      }

      // Report progress
      final elapsed =
          DateTime.now().difference(_startTime).inMilliseconds / 1000;
      final speed = elapsed > 0 ? _totalSent / elapsed : 0.0;
      final remaining = _totalBytes - _totalSent;
      final eta = speed > 0 ? remaining / speed : 0.0;

      _onProgress(
        TransferProgress(
          fileIndex: fileIndex,
          fileName: file.name,
          fileBytesTransferred: offset,
          fileTotalBytes: file.size,
          totalBytesTransferred: _totalSent,
          totalBytes: _totalBytes,
          speedBps: speed,
          etaSeconds: eta,
          phase: 'sending',
        ),
      );

      // Pre-encrypt next batch while network drains
      await fillPipeline();
    }
  }

  Future<void> _waitForDrain() {
    final completer = Completer<void>();
    _transport.onBufferedAmountLow(() => completer.complete());
    return completer.future;
  }
}

// ---------------------------------------------------------------------------
// Receiver
// ---------------------------------------------------------------------------

class ReceivedFile {
  final String name;
  final int size;
  final String type;
  final Uint8List data;
  final String hash;

  ReceivedFile({
    required this.name,
    required this.size,
    required this.type,
    required this.data,
    required this.hash,
  });
}

class FileReceiver {
  final Transport _transport;
  final DerivedKeys _keys;
  final _recvCounter = CounterManager();
  final _sendCounter = CounterManager();
  bool _cancelled = false;
  FileManifest? _manifest;
  final Map<int, Map<int, Uint8List>> _fileBuffers = {};
  final Map<int, int> _fileBytesReceived = {};
  int _totalBytes = 0;
  int _totalReceived = 0;
  DateTime? _startTime;
  // Serializes async message processing so decryptFrame calls cannot
  // race (e.g. a 'done' frame finishing before the last chunk).
  Future<void> _msgQueue = Future.value();

  void Function(FileManifest)? onManifestCb;
  void Function(TransferProgress)? onProgressCb;
  /// Called when all chunks have been received and verification begins.
  /// Passes (fileIndex, totalFiles) for each file being verified.
  void Function(int fileIndex, int totalFiles)? onVerifyProgressCb;
  Future<void> Function(List<ReceivedFile>)? onCompleteCb;
  void Function()? onAwaitingConfirmationCb;
  void Function(List<ReceivedFile>)? onVerifiedCb;
  void Function(String)? onErrorCb;
  void Function()? onCancelCb;

  FileReceiver({required Transport transport, required DerivedKeys keys})
    : _transport = transport,
      _keys = keys;

  void cancel() => _cancelled = true;

  Future<void> sendAccept() async {
    _startTime = DateTime.now();
    final frame = await encryptFrame(
      _keys.receiverKey,
      FrameType.accept,
      0,
      0,
      _sendCounter.next(),
      Uint8List(0),
    );
    _transport.send(frame);
  }

  Future<void> sendReject() async {
    final frame = await encryptFrame(
      _keys.receiverKey,
      FrameType.reject,
      0,
      0,
      _sendCounter.next(),
      Uint8List(0),
    );
    _transport.send(frame);
  }

  Future<void> _sendTransferResult(int type, [String message = '']) async {
    final frame = await encryptFrame(
      _keys.receiverKey,
      type,
      0,
      0,
      _sendCounter.next(),
      Uint8List.fromList(utf8.encode(message)),
    );
    _transport.send(frame);
  }

  Future<void> sendCancel() async {
    _cancelled = true;
    try {
      final frame = await encryptFrame(
        _keys.receiverKey,
        FrameType.cancel,
        0,
        0,
        _sendCounter.next(),
        Uint8List(0),
      );
      _transport.send(frame);
    } catch (_) {}
  }

  Future<void> handleMessage(Uint8List data) {
    // Chain onto _msgQueue so each message is fully processed
    // (decrypt + handle) before the next one starts.
    _msgQueue = _msgQueue.then((_) => _processMessage(data));
    return _msgQueue;
  }

  Future<void> _processMessage(Uint8List data) async {
    if (_cancelled) return;

    try {
      final result = await decryptFrame(_keys.senderKey, data);

      if (!_recvCounter.validate(result.counter)) {
        const message = 'Replay or reordering detected. Transfer aborted.';
        onErrorCb?.call(message);
        await _sendTransferResult(FrameType.transferFailed, message);
        return;
      }

      switch (result.type) {
        case FrameType.manifest:
          _handleManifest(result.plaintext);
          break;
        case FrameType.fileChunk:
          _handleChunk(result.fileIndex, result.chunkIndex, result.plaintext);
          break;
        case FrameType.done:
          await _handleDone();
          break;
        case FrameType.transferCompleteConfirm:
          if (_completedFiles.isNotEmpty) {
            onVerifiedCb?.call(_completedFiles);
          }
          break;
        case FrameType.cancel:
          _handleRemoteCancel();
          break;
      }
    } catch (e) {
      onErrorCb?.call('Failed to decrypt message: $e');
      try {
        await _sendTransferResult(
          FrameType.transferFailed,
          'The receiver could not process the transfer.',
        );
      } catch (_) {}
    }
  }

  void _handleManifest(Uint8List plaintext) {
    final text = utf8.decode(plaintext);
    final list = jsonDecode(text) as List;
    _manifest = list
        .map((e) => FileManifestEntry.fromJson(e as Map<String, dynamic>))
        .toList();
    _totalBytes = _manifest!.fold(0, (sum, f) => sum + f.size);
    onManifestCb?.call(_manifest!);
  }

  void _handleChunk(int fileIndex, int chunkIndex, Uint8List plaintext) {
    if (_manifest == null) return;

    _fileBuffers.putIfAbsent(fileIndex, () => {});
    _fileBuffers[fileIndex]![chunkIndex] = Uint8List.fromList(plaintext);

    final received = (_fileBytesReceived[fileIndex] ?? 0) + plaintext.length;
    _fileBytesReceived[fileIndex] = received;
    _totalReceived += plaintext.length;

    final elapsed = _startTime != null
        ? DateTime.now().difference(_startTime!).inMilliseconds / 1000
        : 0.0;
    final speed = elapsed > 0 ? _totalReceived / elapsed : 0.0;
    final remaining = _totalBytes - _totalReceived;
    final eta = speed > 0 ? remaining / speed : 0.0;

    onProgressCb?.call(
      TransferProgress(
        fileIndex: fileIndex,
        fileName: _manifest![fileIndex].name,
        fileBytesTransferred: received,
        fileTotalBytes: _manifest![fileIndex].size,
        totalBytesTransferred: _totalReceived,
        totalBytes: _totalBytes,
        speedBps: speed,
        etaSeconds: eta,
        phase: 'receiving',
      ),
    );
  }

  Future<void> _handleDone() async {
    if (_manifest == null || _manifest!.isEmpty) {
      const message = 'Transfer arrived without a valid file manifest.';
      onErrorCb?.call(message);
      await _sendTransferResult(FrameType.transferFailed, message);
      return;
    }

    try {
      // Verify files one by one so the UI can show per-file progress.
      final total = _manifest!.length;
      final receivedFiles = <ReceivedFile>[];
      for (var i = 0; i < total; i++) {
        onVerifyProgressCb?.call(i, total);
        final file = await _assembleAndVerify(i);
        if (file == null) {
          const message = 'File verification failed on the receiving device.';
          await _sendTransferResult(FrameType.transferFailed, message);
          return;
        }
        receivedFiles.add(file);
      }

      // Signal verification complete
      onVerifyProgressCb?.call(total, total);

      final lastFileIndex = _manifest!.length - 1;
      onProgressCb?.call(
        TransferProgress(
          fileIndex: lastFileIndex,
          fileName: _manifest![lastFileIndex].name,
          fileBytesTransferred: _manifest![lastFileIndex].size,
          fileTotalBytes: _manifest![lastFileIndex].size,
          totalBytesTransferred: _totalBytes,
          totalBytes: _totalBytes,
          speedBps: 0,
          etaSeconds: 0,
          phase: 'done',
        ),
      );

      await onCompleteCb?.call(receivedFiles);
      await _sendTransferResult(FrameType.transferComplete);
      _completedFiles = receivedFiles;
      onAwaitingConfirmationCb?.call();
    } catch (error) {
      const message = 'The received files could not be saved.';
      onErrorCb?.call('$message $error');
      await _sendTransferResult(FrameType.transferFailed, message);
    }
  }

  List<ReceivedFile> _completedFiles = [];

  Future<ReceivedFile?> _assembleAndVerify(int i) async {
    final entry = _manifest![i];
    final chunkMap = _fileBuffers[i] ?? {};
    // Sort chunks by their index to ensure correct order
    final sortedKeys = chunkMap.keys.toList()..sort();
    final totalLen = sortedKeys.fold<int>(0, (s, k) => s + chunkMap[k]!.length);
    final data = Uint8List(totalLen);
    var offset = 0;
    for (final key in sortedKeys) {
      final chunk = chunkMap[key]!;
      data.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }

    final hash = await computeFileHash(data);
    if (hash != entry.hash) {
      // Build a concise, copyable diagnostic report
      final expectedChunks = (entry.size + chunkSize - 1) ~/ chunkSize;
      final receivedChunks = chunkMap.length;

      // Detect missing & duplicate indices
      final expectedIndices = List.generate(expectedChunks, (j) => j).toSet();
      final receivedIndices = chunkMap.keys.toSet();
      final missing = expectedIndices.difference(receivedIndices).toList()
        ..sort();
      final extra = receivedIndices.difference(expectedIndices).toList()..sort();

      // Per-chunk sizes
      final chunkSizes = <String>[];
      for (final k in sortedKeys) {
        chunkSizes.add('$k:${chunkMap[k]!.length}');
      }

      // First 32 hex chars of each hash for quick visual comparison
      final expectedShort = entry.hash.length > 32
          ? entry.hash.substring(0, 32)
          : entry.hash;
      final computedShort =
          hash.length > 32 ? hash.substring(0, 32) : hash;

      final diag = StringBuffer()
        ..writeln('--- INTEGRITY FAILURE ---')
        ..writeln('file: ${entry.name} (index $i)')
        ..writeln('manifest size: ${entry.size}')
        ..writeln('assembled size: $totalLen')
        ..writeln('size match: ${totalLen == entry.size}')
        ..writeln('expected chunks: $expectedChunks')
        ..writeln('received chunks: $receivedChunks')
        ..writeln('missing indices: ${missing.isEmpty ? 'none' : missing}')
        ..writeln('extra indices: ${extra.isEmpty ? 'none' : extra}')
        ..writeln('expected hash: ${entry.hash}')
        ..writeln('computed hash: $hash')
        ..writeln('hash prefix match: ${expectedShort == computedShort}')
        ..writeln('chunk sizes: ${chunkSizes.join(", ")}')
        ..write('--- END ---');

      onErrorCb?.call(diag.toString());
      return null;
    }

    return ReceivedFile(
      name: entry.name,
      size: entry.size,
      type: entry.type,
      data: data,
      hash: hash,
    );
  }

  void _handleRemoteCancel() {
    _cancelled = true;
    onCancelCb?.call();
  }
}

// ---------------------------------------------------------------------------
// Utility
// ---------------------------------------------------------------------------

String formatBytes(int bytes) {
  if (bytes == 0) return '0 B';
  const k = 1024;
  const sizes = ['B', 'KB', 'MB', 'GB', 'TB'];
  final i = (bytes > 0) ? (math.log(bytes) / math.log(k)).floor() : 0;
  return '${(bytes / math.pow(k, i)).toStringAsFixed(1)} ${sizes[i]}';
}

String formatSpeed(double bytesPerSec) =>
    '${formatBytes(bytesPerSec.toInt())}/s';

String formatEta(double seconds) {
  if (seconds <= 0 || seconds.isInfinite || seconds.isNaN) return '--';
  if (seconds < 60) return '${seconds.ceil()}s';
  if (seconds < 3600) {
    final m = (seconds / 60).floor();
    final s = (seconds % 60).ceil();
    return '${m}m ${s}s';
  }
  final h = (seconds / 3600).floor();
  final m = ((seconds % 3600) / 60).ceil();
  return '${h}h ${m}m';
}
