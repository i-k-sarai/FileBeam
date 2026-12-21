/// Chunked file transfer over a "send/receive bytes" interface.
///
/// - 64 KB chunks with backpressure.
/// - Incremental SHA-256 verification on the receiver side.
/// - Per-file and total progress, speed, ETA.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'crypto.dart';

// Keep the encrypted frame below WebRTC SCTP's 256 KiB message limit.
// encryptFrame adds framing/authentication bytes to each plaintext chunk.
const chunkSize = 190 * 1024;
const _bufferedAmountLow = 1024 * 1024; // 1 MB network window
const _pipelineDepth = 8; // bounded encrypted look-ahead (~1 MB)
const _drainPollMs = 10; // poll bufferedAmount every 10ms
const _drainTimeoutMs = 30000; // give up after 30s of no drain

// ---------------------------------------------------------------------------
// Transport Interface
// ---------------------------------------------------------------------------

abstract class Transport {
  Future<void> send(Uint8List data);
  int get bufferedAmount;
  set bufferedAmountLowThreshold(int value);
  void onBufferedAmountLow(void Function() callback);
}

abstract interface class CurrentBufferedAmountTransport {
  Future<int> getCurrentBufferedAmount();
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
  final Uint8List? data;
  final String? path;
  RandomAccessFile? _source;

  TransferFile({
    required this.name,
    required this.size,
    required this.type,
    this.data,
    this.path,
  }) : assert(data != null || path != null);

  Future<Uint8List> readRange(int start, int end) async {
    final memory = data;
    if (memory != null) return memory.sublist(start, end);
    final handle = _source ??= await File(path!).open(mode: FileMode.read);
    await handle.setPosition(start);
    return await handle.read(end - start);
  }

  Future<void> closeSource() async {
    final handle = _source;
    _source = null;
    await handle?.close();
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
  void Function(String message)? onLog;
  void Function(String error)? onError;
  final _sendCounter = CounterManager();
  bool _cancelled = false;
  int _totalBytes = 0;
  int _totalSent = 0;
  late DateTime _startTime;
  DateTime _lastProgressTime = DateTime.now();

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

  Future<int> _currentBufferedAmount() {
    final transport = _transport;
    if (transport is CurrentBufferedAmountTransport) {
      return (transport as CurrentBufferedAmountTransport)
          .getCurrentBufferedAmount();
    }
    return Future.value(transport.bufferedAmount);
  }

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
    await _transport.send(frame);
  }

  Future<void> sendFiles() async {
    _startTime = DateTime.now();
    _lastProgressTime = DateTime.now();
    _transport.bufferedAmountLowThreshold = _bufferedAmountLow;

    for (var fi = 0; fi < _files.length; fi++) {
      if (_cancelled) break;
      onLog?.call(
        'Starting file ${fi + 1}/${_files.length}: ${_files[fi].name} '
        '(${formatBytes(_files[fi].size)})',
      );
      try {
        await _sendFile(fi);
        if (!_cancelled) {
          onLog?.call(
            'Completed file ${fi + 1}/${_files.length}: ${_files[fi].name}',
          );
        }
      } catch (e) {
        if (_cancelled) break;
        final msg =
            'Failed sending ${_files[fi].name} '
            '(chunk offset $_totalSent/$_totalBytes, '
            'buffered ${_transport.bufferedAmount}): $e';
        onLog?.call(msg);
        onError?.call(msg);
        _cancelled = true;
        break;
      }
    }

    if (!_cancelled) {
      onLog?.call('All files sent, sending done signal');
      try {
        final frame = await encryptFrame(
          _keys.senderKey,
          FrameType.done,
          0,
          0,
          _sendCounter.next(),
          Uint8List(0),
        );
        await _transport.send(frame);
      } catch (e) {
        final msg = 'Failed to send done signal: $e';
        onLog?.call(msg);
        onError?.call(msg);
      }
    }
    for (final file in _files) {
      await file.closeSource();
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
      await _transport.send(frame);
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
    await _transport.send(frame);
  }

  Future<void> _sendFile(int fileIndex) async {
    final file = _files[fileIndex];
    var offset = 0;
    final totalChunks = (file.size + chunkSize - 1) ~/ chunkSize;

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
        final chunk = await file.readRange(encOffset, end);
        try {
          final frame = await encryptFrame(
            _keys.senderKey,
            FrameType.fileChunk,
            fileIndex,
            encChunkIdx,
            _sendCounter.next(),
            chunk,
          );
          pendingFrames.add((frame, chunk.length));
        } catch (e) {
          throw StateError(
            'Encryption failed for ${file.name} chunk $encChunkIdx: $e',
          );
        }
        encOffset = end;
        encChunkIdx++;
      }
    }

    await fillPipeline();
    var chunksSent = 0;

    while (pendingFrames.isNotEmpty && !_cancelled) {
      // Wait for buffer to drain before sending (with timeout)
      final nextFrameSize = pendingFrames.first.$1.length;
      if (await _currentBufferedAmount() + nextFrameSize >
          _bufferedAmountLow) {
        await _waitForDrain(file.name, nextFrameSize);
      }

      // Send all ready frames that fit in the buffer
      while (pendingFrames.isNotEmpty &&
          !_cancelled) {
        final (frame, chunkLen) = pendingFrames.first;
        if (await _currentBufferedAmount() + frame.length >
            _bufferedAmountLow) {
          break;
        }
        pendingFrames.removeAt(0);
        try {
          await _transport.send(frame);
        } catch (e) {
          throw StateError(
            'Data channel send failed for ${file.name} '
            'chunk $chunksSent/$totalChunks '
            '(buffered: ${_transport.bufferedAmount}): $e',
          );
        }
        offset += chunkLen;
        _totalSent += chunkLen;
        chunksSent++;
        _lastProgressTime = DateTime.now();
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

  /// Polls bufferedAmount until it drops below threshold.
  /// Times out after [_drainTimeoutMs] to avoid hanging forever.
  Future<void> _waitForDrain(String fileName, int nextFrameSize) async {
    final deadline = DateTime.now().add(
      const Duration(milliseconds: _drainTimeoutMs),
    );
    var logged = false;

    while (await _currentBufferedAmount() + nextFrameSize >
            _bufferedAmountLow &&
        !_cancelled) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError(
          'Send buffer did not drain for ${_drainTimeoutMs ~/ 1000}s '
          'while sending $fileName '
          '(buffered: ${await _currentBufferedAmount()}, '
          'threshold: $_bufferedAmountLow, '
          'sent: ${formatBytes(_totalSent)}/${formatBytes(_totalBytes)}). '
          'The connection may have stalled.',
        );
      }
      if (!logged &&
          DateTime.now().difference(_lastProgressTime).inSeconds > 5) {
        onLog?.call(
          'Waiting for buffer to drain ($fileName): '
          'buffered=${_transport.bufferedAmount}, '
          'threshold=$_bufferedAmountLow',
        );
        logged = true;
      }
      await Future.delayed(const Duration(milliseconds: _drainPollMs));
    }
  }
}

// ---------------------------------------------------------------------------
// Receiver
// ---------------------------------------------------------------------------

class ReceivedFile {
  final String name;
  final int size;
  final String type;
  final Uint8List? _data;
  final String? path;
  final String hash;

  /// Loads the file only when a caller explicitly requests in-memory bytes.
  Uint8List get data => _data ?? File(path!).readAsBytesSync();

  ReceivedFile({
    required this.name,
    required this.size,
    required this.type,
    Uint8List? data,
    this.path,
    required this.hash,
  }) : _data = data;
}

class FileReceiver {
  final Transport _transport;
  final DerivedKeys _keys;
  final _recvCounter = CounterManager();
  final _sendCounter = CounterManager();
  bool _cancelled = false;
  FileManifest? _manifest;
  final Map<int, Set<int>> _fileChunks = {};
  final Map<int, File> _filePaths = {};
  final Map<int, RandomAccessFile> _fileHandles = {};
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
  void Function(int fileIndex, int totalFiles, int bytesVerified, int totalBytes)?
  onVerifyProgressCb;
  Future<void> Function(List<ReceivedFile>)? onCompleteCb;
  void Function()? onAwaitingConfirmationCb;
  void Function(List<ReceivedFile>)? onVerifiedCb;
  void Function(String)? onErrorCb;
  void Function()? onCancelCb;
  void Function(String message)? onLog;

  FileReceiver({required Transport transport, required DerivedKeys keys})
    : _transport = transport,
      _keys = keys;

  void cancel() {
    _cancelled = true;
    unawaited(_closeFileHandles());
  }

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
    await _transport.send(frame);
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
    await _transport.send(frame);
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
    await _transport.send(frame);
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
      await _transport.send(frame);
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
        final message =
            'Replay or reordering detected (counter=${result.counter}). '
            'Transfer aborted.';
        onLog?.call(message);
        onErrorCb?.call(message);
        await _sendTransferResult(FrameType.transferFailed, message);
        return;
      }

      switch (result.type) {
        case FrameType.manifest:
          _handleManifest(result.plaintext);
          break;
        case FrameType.fileChunk:
          await _handleChunk(
            result.fileIndex,
            result.chunkIndex,
            result.plaintext,
          );
          break;
        case FrameType.done:
          onLog?.call(
            'Received done signal. '
            'Total received: ${formatBytes(_totalReceived)}/${formatBytes(_totalBytes)}',
          );
          await _handleDone();
          break;
        case FrameType.transferCompleteConfirm:
          onLog?.call('Sender confirmed transfer complete');
          if (_completedFiles.isNotEmpty) {
            onVerifiedCb?.call(_completedFiles);
          }
          break;
        case FrameType.cancel:
          onLog?.call('Sender cancelled');
          _handleRemoteCancel();
          break;
      }
    } catch (e) {
      final msg =
          'Failed to decrypt message '
          '(${data.length} bytes, '
          'received ${formatBytes(_totalReceived)}/${formatBytes(_totalBytes)}): $e';
      onLog?.call(msg);
      onErrorCb?.call(msg);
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
    onLog?.call(
      'Manifest received: ${_manifest!.length} file(s), '
      'total ${formatBytes(_totalBytes)}',
    );
    for (final f in _manifest!) {
      onLog?.call('  ${f.name} (${formatBytes(f.size)})');
    }
    onManifestCb?.call(_manifest!);
  }

  Future<void> _handleChunk(
    int fileIndex,
    int chunkIndex,
    Uint8List plaintext,
  ) async {
    if (_manifest == null) {
      onLog?.call(
        'Received chunk (file=$fileIndex, chunk=$chunkIndex) '
        'but manifest is null — dropping',
      );
      return;
    }

    final file = _filePaths.putIfAbsent(
      fileIndex,
      () => File(
        '${Directory.systemTemp.path}/filebeam_receive_${DateTime.now().microsecondsSinceEpoch}_$fileIndex',
      ),
    );
    var handle = _fileHandles[fileIndex];
    if (handle == null) {
      handle = await file.open(mode: FileMode.write);
      _fileHandles[fileIndex] = handle;
    }
    await handle.setPosition(chunkIndex * chunkSize);
    await handle.writeFrom(plaintext);
    _fileChunks.putIfAbsent(fileIndex, () => <int>{}).add(chunkIndex);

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
    await _closeFileHandles();
    if (_manifest == null || _manifest!.isEmpty) {
      const message = 'Transfer arrived without a valid file manifest.';
      onLog?.call(message);
      onErrorCb?.call(message);
      await _sendTransferResult(FrameType.transferFailed, message);
      return;
    }

    // Log per-file receive completeness before verifying
    for (var i = 0; i < _manifest!.length; i++) {
      final entry = _manifest![i];
      final received = _fileBytesReceived[i] ?? 0;
      final expectedChunks = (entry.size + chunkSize - 1) ~/ chunkSize;
      final gotChunks = _fileChunks[i]?.length ?? 0;
      onLog?.call(
        'File $i (${entry.name}): '
        '${formatBytes(received)}/${formatBytes(entry.size)}, '
        '$gotChunks/$expectedChunks chunks',
      );
      if (received != entry.size) {
        onLog?.call(
          '  WARNING: size mismatch — '
          'expected ${entry.size}, received $received '
          '(${entry.size - received} bytes missing)',
        );
      }
      if (gotChunks != expectedChunks) {
        final expectedIndices = List.generate(expectedChunks, (j) => j).toSet();
        final gotIndices = _fileChunks[i] ?? <int>{};
        final missing = expectedIndices.difference(gotIndices).toList()..sort();
        onLog?.call('  Missing chunk indices: $missing');
      }
    }

    try {
      // Verify files one by one so the UI can show per-file progress.
      final total = _manifest!.length;
      final receivedFiles = <ReceivedFile>[];
      var verifiedBytes = 0;
      for (var i = 0; i < total; i++) {
        onVerifyProgressCb?.call(i, total, verifiedBytes, _totalBytes);
        onLog?.call('Verifying ${_manifest![i].name}...');
        final file = await _assembleAndVerify(
          i,
          onHashProgress: (bytes) {
            onVerifyProgressCb?.call(
              i,
              total,
              verifiedBytes + bytes,
              _totalBytes,
            );
          },
        );
        if (file == null) {
          final message =
              'Verification failed for ${_manifest![i].name} '
              '(file ${i + 1}/$total).';
          onLog?.call(message);
          await _sendTransferResult(FrameType.transferFailed, message);
          return;
        }
        onLog?.call('Verified ${_manifest![i].name} OK');
        receivedFiles.add(file);
        verifiedBytes += _manifest![i].size;
      }

      // Signal verification complete
      onVerifyProgressCb?.call(total, total, _totalBytes, _totalBytes);
      onLog?.call('All $total file(s) verified successfully');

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
      _completedFiles = receivedFiles;
      onAwaitingConfirmationCb?.call();
      try {
        await _sendTransferResult(FrameType.transferComplete);
      } catch (error) {
        // The files are already verified and saved. A late channel close can
        // prevent the final acknowledgement without invalidating those files.
        onLog?.call(
          'Files verified and saved, but the completion notice could not be '
          'sent to the sender: $error',
        );
        onVerifiedCb?.call(_completedFiles);
      }
    } catch (error) {
      final message = 'The received files could not be saved. $error';
      onLog?.call(message);
      onErrorCb?.call(message);
      await _sendTransferResult(FrameType.transferFailed, message);
    }
  }

  List<ReceivedFile> _completedFiles = [];

  Future<void> _closeFileHandles() async {
    final handles = _fileHandles.values.toList();
    _fileHandles.clear();
    for (final handle in handles) {
      try {
        await handle.close();
      } catch (_) {}
    }
  }

  Future<ReceivedFile?> _assembleAndVerify(
    int i, {
    required void Function(int bytes) onHashProgress,
  }) async {
    final entry = _manifest![i];
    var file = _filePaths[i];
    if (file == null && entry.size == 0) {
      file = File(
        '${Directory.systemTemp.path}/filebeam_receive_${DateTime.now().microsecondsSinceEpoch}_$i',
      );
      await file.create(exclusive: true);
      _filePaths[i] = file;
    }
    final totalLen = file == null ? 0 : await file.length();
    final hash = file == null
        ? ''
        : await computeFileHashFromStream(
            file.openRead(),
            onProgress: onHashProgress,
          );
    if (hash != entry.hash || totalLen != entry.size) {
      // Build a concise, copyable diagnostic report
      final expectedChunks = (entry.size + chunkSize - 1) ~/ chunkSize;
      final chunkIndices = _fileChunks[i] ?? <int>{};
      final receivedChunks = chunkIndices.length;

      // Detect missing & duplicate indices
      final expectedIndices = List.generate(expectedChunks, (j) => j).toSet();
      final receivedIndices = chunkIndices;
      final missing = expectedIndices.difference(receivedIndices).toList()
        ..sort();
      final extra = receivedIndices.difference(expectedIndices).toList()
        ..sort();

      // Per-chunk sizes
      final chunkSizes = <String>[];
      for (final k in (chunkIndices.toList()..sort())) {
        chunkSizes.add('$k:${math.min(chunkSize, math.max(0, totalLen - k * chunkSize))}');
      }

      // First 32 hex chars of each hash for quick visual comparison
      final expectedShort = entry.hash.length > 32
          ? entry.hash.substring(0, 32)
          : entry.hash;
      final computedShort = hash.length > 32 ? hash.substring(0, 32) : hash;

      final diag = StringBuffer()
        ..writeln('--- INTEGRITY FAILURE ---')
        ..writeln('file: ${entry.name} (index $i)')
        ..writeln('manifest size: ${entry.size}')
        ..writeln('received size: $totalLen')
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
      path: file!.path,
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
