import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:file_picker/file_picker.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../crypto.dart';
import '../firebase_service.dart';
import '../services/foreground_service.dart';
import '../services/history_service.dart';
import '../services/transfer_log.dart';
import '../services/gallery_picker.dart';
import '../services/app_feedback.dart';
import '../services/user_service.dart';
import '../signaling.dart';
import '../peer.dart';
import '../transfer.dart';
import '../widgets/log_viewer.dart';

class SendToFriendScreen extends StatefulWidget {
  final UserProfile friend;
  const SendToFriendScreen({super.key, required this.friend});

  @override
  State<SendToFriendScreen> createState() => _SendToFriendScreenState();
}

enum _State {
  pickFiles,
  creating,
  waiting,
  connecting,
  handshake,
  ready,
  sending,
  awaitingConfirmation,
  done,
  error,
  rejected,
  connectionLost,
}

class _SendToFriendScreenState extends State<SendToFriendScreen> {
  _State _state = _State.pickFiles;
  List<TransferFile> _files = [];
  bool _isPickingFiles = false;
  int _pickCompleted = 0;
  int _pickTotal = 0;
  String _pickCurrentName = '';
  String _verificationCode = '';
  TransferProgress? _progress;
  String _error = '';
  final _log = TransferLog();

  PeerManager? _peer;
  FileSender? _sender;
  DerivedKeys? _keys;
  String _sid = '';
  StreamSubscription? _cleanupSub;
  bool _peerCreated = false;
  Timer? _completionTimer;

  EcdhKeyPairWrapper? _keyPair;
  Uint8List? _pubKeyRaw;
  Uint8List? _secretBytes;

  @override
  void dispose() {
    _cleanup();
    super.dispose();
  }

  void _cleanup() {
    _completionTimer?.cancel();
    _completionTimer = null;
    _cleanupSub?.cancel();
    _cleanupSub = null;
    _peer?.close();
    _peer = null;
    _sender = null;
    _keys = null;
    TransferForegroundService.stop();
  }

  void _showPickerOptions() {
    final cs = Theme.of(context).colorScheme;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Add files from',
                style: Theme.of(ctx).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 16),
              ListTile(
                leading: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(
                    Icons.folder_outlined,
                    color: cs.onPrimaryContainer,
                    size: 22,
                  ),
                ),
                title: const Text('Files'),
                subtitle: Text(
                  'Browse documents, archives, and other files',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickFromStorage();
                },
              ),
              const SizedBox(height: 6),
              ListTile(
                leading: Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: cs.secondaryContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Icon(
                    Icons.photo_library_outlined,
                    color: cs.onSecondaryContainer,
                    size: 22,
                  ),
                ),
                title: const Text('Gallery'),
                subtitle: Text(
                  'Pick photos and videos from your gallery',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickFromGallery();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickFromStorage() async {
    if (_isPickingFiles) return;
    setState(() {
      _isPickingFiles = true;
      _pickCompleted = 0;
      _pickTotal = 0;
      _pickCurrentName = '';
    });
    try {
      final pickedFiles = await FilePicker.pickFiles();
      if (pickedFiles.isEmpty) return;
      setState(() => _pickTotal = pickedFiles.length);
      for (final pickedFile in pickedFiles) {
        if (!mounted) return;
        setState(() => _pickCurrentName = pickedFile.name);
        await WidgetsBinding.instance.endOfFrame;
        final bytes = await pickedFile.readAsBytes();
        if (!mounted) return;
        setState(() {
          _files.add(
            TransferFile(
              name: pickedFile.name,
              size: bytes.length,
              type: pickedFile.extension ?? '',
              data: bytes,
            ),
          );
          _pickCompleted++;
          _pickCurrentName = '';
        });
      }
    } catch (error) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not prepare selected files: $error',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPickingFiles = false;
          _pickCurrentName = '';
        });
      }
    }
  }

  Future<void> _pickFromGallery() async {
    if (_isPickingFiles) return;
    setState(() {
      _isPickingFiles = true;
      _pickCompleted = 0;
      _pickTotal = 0;
      _pickCurrentName = '';
    });
    try {
      final images = await GalleryPicker.pickMultipleMedia();
      if (images.isEmpty) return;
      setState(() => _pickTotal = images.length);
      for (final image in images) {
        if (!mounted) return;
        setState(() => _pickCurrentName = image.name);
        await WidgetsBinding.instance.endOfFrame;
        final bytes = await File(image.path).readAsBytes();
        if (!mounted) return;
        final ext = image.name.split('.').length > 1
            ? image.name.split('.').last
            : '';
        setState(() {
          _files.add(
            TransferFile(
              name: image.name,
              size: bytes.length,
              type: ext,
              data: bytes,
            ),
          );
          _pickCompleted++;
          _pickCurrentName = '';
        });
      }
    } catch (error) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not prepare selected media: $error',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isPickingFiles = false;
          _pickCurrentName = '';
        });
      }
    }
  }

  void _onDataChannelOpen() {
    if (!mounted) return;
    _log.info('Data channel opened');
    setState(() => _state = _State.handshake);
    _sendHandshake();
  }

  Future<void> _sendHandshake() async {
    final secretBytes = _secretBytes;
    final pubKeyRaw = _pubKeyRaw;
    if (secretBytes == null || pubKeyRaw == null) return;

    final hmac = await computeHandshakeHMAC(
      secretBytes,
      'sender',
      _sid,
      pubKeyRaw,
    );
    final msg = encodeHandshakeMessage(
      HandshakeMessage(publicKey: pubKeyRaw, hmac: hmac),
    );
    await _peer?.send(msg);
  }

  void _onDataChannelClose() {
    _log.warn('Data channel closed (state: $_state)');
    if (!mounted ||
        _state == _State.done ||
        _state == _State.error ||
        _state == _State.rejected ||
        _state == _State.connectionLost) {
      return;
    }
    if (_state == _State.awaitingConfirmation) return;

    if (_state == _State.sending ||
        _state == _State.ready ||
        _state == _State.handshake) {
      _sender?.cancel();
      _completionTimer?.cancel();
      _completionTimer = null;
      WakelockPlus.disable();
      try {
        TransferForegroundService.stop();
      } catch (_) {}
      _peer?.close();
      _peer = null;
      _peerCreated = false;
      _sender = null;
      _keys = null;
      _log.warn('Connection lost — ready to reconnect');
      setState(() => _state = _State.connectionLost);
      return;
    }
    _failTransfer('Connection lost before the recipient confirmed the files.');
  }

  Future<void> _onDataChannelMessage(Uint8List data) async {
    if (!mounted) return;

    if (_keys == null) {
      try {
        _log.info('Received handshake from receiver');
        final msg = decodeHandshakeMessage(data);
        final valid = await verifyHandshakeHMAC(
          _secretBytes!,
          'receiver',
          _sid,
          msg.publicKey,
          msg.hmac,
        );
        if (!valid) {
          _log.error('HMAC verification failed');
          setState(() {
            _state = _State.error;
            _error = 'Handshake verification failed.';
          });
          _peer?.close();
          return;
        }

        final peerPubKey = importPublicKey(msg.publicKey);
        final derived = await deriveKeys(
          _keyPair!,
          peerPubKey,
          _secretBytes!,
          _sid,
        );
        _keys = derived;
        _log.info('Keys derived, code: ${derived.verificationCode}');

        setState(() {
          _verificationCode = derived.verificationCode;
          _state = _State.ready;
        });

        _log.info('Computing file hashes...');
        final manifest = <FileManifestEntry>[];
        for (final file in _files) {
          final hash = await computeFileHash(file.data);
          manifest.add(
            FileManifestEntry(
              name: file.name,
              size: file.size,
              type: file.type,
              hash: hash,
            ),
          );
          _log.info('Hashed ${file.name} (${formatBytes(file.size)})');
        }

        final transport = _PeerTransport(_peer!);
        _sender = FileSender(
          transport: transport,
          keys: derived,
          files: _files,
          manifest: manifest,
          onProgress: (p) {
            if (mounted) {
              setState(() => _progress = p);
              TransferForegroundService.update(
                body:
                    'Sending ${p.fileName} · ${(p.totalBytesTransferred / p.totalBytes * 100).toInt()}%',
              );
            }
          },
        );
        _sender!.onLog = (msg) => _log.info(msg);
        _sender!.onError = (msg) {
          _log.error(msg);
          if (mounted && _state == _State.sending) {
            _failTransfer(msg);
          }
        };
        _log.info('Manifest sent with ${_files.length} file(s)');
        await _sender!.sendManifest();
      } catch (e) {
        _log.error('Handshake failed: $e');
        if (mounted) {
          setState(() {
            _state = _State.error;
            _error = 'Handshake failed: $e';
          });
        }
        _peer?.close();
      }
      return;
    }

    try {
      final result = await decryptFrame(_keys!.receiverKey, data);

      if (result.type == FrameType.accept) {
        _log.info('Receiver accepted — starting file transfer');
        setState(() => _state = _State.sending);
        WakelockPlus.enable();
        await TransferForegroundService.start(
          title: 'Sending files',
          body: 'Sending to ${widget.friend.displayName}...',
        );
        final sender = _sender;
        if (sender == null) {
          throw StateError('Transfer sender is not ready.');
        }
        await sender.sendFiles();
        if (mounted && _state == _State.sending) {
          _log.info('All chunks sent, awaiting receiver confirmation');
          setState(() => _state = _State.awaitingConfirmation);
          _completionTimer = Timer(const Duration(seconds: 45), () {
            _failTransfer(
              'The recipient did not confirm the completed transfer.',
            );
          });
        }
      } else if (result.type == FrameType.transferComplete) {
        _log.info('Receiver confirmed transfer complete');
        _completionTimer?.cancel();
        _completionTimer = null;
        final sender = _sender;
        if (sender == null) {
          throw StateError('Transfer sender is not ready.');
        }
        await sender.sendCompletionConfirm();
        WakelockPlus.disable();
        try {
          await TransferForegroundService.stop();
        } catch (_) {}
        try {
          await updateSessionStatus(_sid, 'done');
        } catch (_) {}

        String? historyError;
        for (final file in _files) {
          try {
            await HistoryService.addSentRecord(
              fileName: file.name,
              fileSize: file.size,
              fileData: file.data,
            );
          } catch (error) {
            historyError = error.toString();
            break;
          }
        }

        if (mounted) {
          setState(() => _state = _State.done);
          AppFeedback.show(
            context,
            message: historyError == null
                ? 'Files delivered and verified.'
                : 'Transfer completed, but a history copy could not be saved.',
            type: historyError == null
                ? FeedbackType.success
                : FeedbackType.error,
          );
        }
      } else if (result.type == FrameType.transferFailed) {
        final reason = String.fromCharCodes(result.plaintext);
        final msg = reason.isEmpty
            ? 'The recipient could not verify the files.'
            : reason;
        _log.error('Transfer failed: $msg');
        await _failTransfer(msg);
      } else if (result.type == FrameType.reject) {
        _completionTimer?.cancel();
        setState(() => _state = _State.rejected);
        await TransferForegroundService.stop();
        if (!mounted) return;
        AppFeedback.show(
          context,
          message: 'The recipient declined this transfer.',
          type: FeedbackType.info,
        );
      } else if (result.type == FrameType.cancel) {
        _log.warn('Receiver cancelled the transfer');
        await _failTransfer('The recipient cancelled the transfer.');
      }
    } catch (error) {
      _log.error('Message processing error: $error');
      await _failTransfer('Transfer could not be completed. $error');
    }
  }

  void _onConnectionFailed(String reason) {
    _log.error('Connection failed: $reason');
    _failTransfer(reason);
  }

  Future<void> _failTransfer(String reason) async {
    if (!mounted ||
        _state == _State.done ||
        _state == _State.error ||
        _state == _State.connectionLost) {
      return;
    }

    final isConnectionIssue =
        reason.contains('buffer did not drain') ||
        reason.contains('Data channel') ||
        reason.contains('Connection lost') ||
        reason.contains('connection may have stalled');
    final wasSending =
        _state == _State.sending ||
        _state == _State.ready ||
        _state == _State.handshake;

    if (isConnectionIssue && wasSending) {
      _sender?.cancel();
      _completionTimer?.cancel();
      _completionTimer = null;
      WakelockPlus.disable();
      try {
        await TransferForegroundService.stop();
      } catch (_) {}
      if (!mounted) return;
      _peer?.close();
      _peer = null;
      _peerCreated = false;
      _sender = null;
      _keys = null;
      _log.warn('Connection issue: $reason');
      setState(() {
        _state = _State.connectionLost;
        _error = reason;
      });
      return;
    }

    _completionTimer?.cancel();
    _completionTimer = null;
    WakelockPlus.disable();
    try {
      await TransferForegroundService.stop();
    } catch (_) {}
    if (!mounted) return;
    _peer?.close();
    setState(() {
      _state = _State.error;
      _error = reason;
    });
    if (_sid.isNotEmpty) {
      try {
        await updateSessionStatus(_sid, 'failed');
      } catch (_) {}
    }
    if (mounted) {
      AppFeedback.show(context, message: reason, type: FeedbackType.error);
    }
  }

  Future<void> _startSession() async {
    if (_files.isEmpty) return;
    _log.clear();
    _log.info(
      'Starting session with ${_files.length} file(s) to ${widget.friend.displayName}',
    );
    setState(() {
      _state = _State.creating;
      _error = '';
    });

    try {
      late final String uid;
      try {
        uid = await FirebaseService.ensureAnonymousAuth();
      } catch (e) {
        throw Exception('Auth failed: $e');
      }

      final sid = generateSid();
      final secret = generateSecret();
      _sid = sid;

      try {
        await createSession(sid, uid);
      } catch (e) {
        throw Exception('createSession failed: $e');
      }

      _keyPair = await generateECDHKeyPair();
      _pubKeyRaw = exportPublicKey(_keyPair!);
      _secretBytes = base64urlDecode(secret);

      // Send transfer notification to friend
      final fileInfos = _files
          .map((f) => {'name': f.name, 'size': f.size, 'type': f.type})
          .toList();
      try {
        await UserService.createTransferRequest(
          toUid: widget.friend.uid,
          sid: sid,
          secret: secret,
          files: fileInfos,
        );
      } catch (e) {
        throw Exception('createTransferRequest failed: $e');
      }
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Request sent to ${widget.friend.displayName}.',
          type: FeedbackType.success,
        );
      }

      setState(() => _state = _State.waiting);

      _cleanupSub = onSessionChange(sid, (session) async {
        if (!mounted) return;
        if (session == null) {
          setState(() {
            _state = _State.error;
            _error = 'Session was deleted.';
          });
          return;
        }

        if (session.status == 'joined' && !_peerCreated) {
          _peerCreated = true;
          setState(() => _state = _State.connecting);

          _peer = PeerManager(
            sid: sid,
            uid: uid,
            role: 'sender',
            callbacks: PeerCallbacks(
              onDataChannelOpen: _onDataChannelOpen,
              onDataChannelClose: _onDataChannelClose,
              onDataChannelMessage: _onDataChannelMessage,
              onConnectionFailed: _onConnectionFailed,
              onConnectionStateChange: (_) {},
              onDiagnostic: _log.info,
            ),
          );

          try {
            await _peer!.createAsSender();
          } catch (error) {
            _log.error('Failed to create sender peer connection: $error');
            await _failTransfer('WebRTC setup failed: $error');
          }
        }
        if (session.status == 'rejected' && mounted) {
          _completionTimer?.cancel();
          setState(() => _state = _State.rejected);
          AppFeedback.show(
            context,
            message: '${widget.friend.displayName} declined.',
            type: FeedbackType.info,
          );
        } else if (session.status == 'failed' && _state != _State.error) {
          _failTransfer('Transfer failed on the recipient\u2019s device.');
        }
      }, onError: (error, stackTrace) {
        _log.error('Firestore session listener failed: $error');
        _failTransfer('Signaling failed while waiting for the receiver: $error');
      });
    } catch (e, stack) {
      debugPrint('[SendToFriend] ERROR: $e');
      debugPrint('[SendToFriend] STACK: $stack');
      if (mounted) {
        setState(() {
          _state = _State.error;
          _error = e.toString();
        });
      }
    }
  }

  void _handleReset() {
    _cleanup();
    _peerCreated = false;
    WakelockPlus.disable();
    setState(() {
      _state = _State.pickFiles;
      _files = [];
      _verificationCode = '';
      _progress = null;
      _error = '';
    });
  }

  void _handleReconnect() {
    _cleanup();
    _peerCreated = false;
    _log.info('Reconnecting with ${_files.length} file(s)...');
    setState(() {
      _verificationCode = '';
      _progress = null;
      _error = '';
    });
    _startSession();
  }

  int get _totalSize => _files.fold(0, (s, f) => s + f.size);

  void _previewFile(TransferFile file) {
    final isImage = [
      'jpg',
      'jpeg',
      'png',
      'gif',
      'webp',
      'bmp',
    ].contains(file.type.toLowerCase());
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isImage)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 300),
                      child: Image.memory(file.data, fit: BoxFit.contain),
                    ),
                  )
                else
                  Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Icon(
                      _fileIcon(file.type),
                      size: 34,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                const SizedBox(height: 16),
                Text(
                  file.name,
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 4),
                Text(
                  '${file.type.toUpperCase()} \u00b7 ${formatBytes(file.size)}',
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      setState(() => _files.remove(file));
                    },
                    icon: Icon(Icons.delete_outline, color: cs.error, size: 18),
                    label: Text('Remove', style: TextStyle(color: cs.error)),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  static IconData _fileIcon(String ext) {
    switch (ext.toLowerCase()) {
      case 'jpg':
      case 'jpeg':
      case 'png':
      case 'gif':
      case 'webp':
      case 'bmp':
        return Icons.image_outlined;
      case 'mp4':
      case 'mov':
      case 'avi':
      case 'mkv':
        return Icons.videocam_outlined;
      case 'mp3':
      case 'wav':
      case 'aac':
      case 'ogg':
        return Icons.audiotrack_outlined;
      case 'pdf':
        return Icons.picture_as_pdf_outlined;
      case 'zip':
      case 'rar':
      case '7z':
      case 'tar':
        return Icons.folder_zip_outlined;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            CircleAvatar(
              radius: 16,
              backgroundColor: cs.primaryContainer,
              foregroundColor: cs.onPrimaryContainer,
              child: Text(
                widget.friend.displayName.isEmpty
                    ? '?'
                    : widget.friend.displayName[0].toUpperCase(),
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.friend.displayName,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    '@${widget.friend.username}',
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          if (_state != _State.pickFiles)
            ListenableBuilder(
              listenable: _log,
              builder: (ctx, _) => IconButton(
                icon: Badge(
                  isLabelVisible: _log.entries.any(
                    (e) => e.level == LogLevel.error,
                  ),
                  smallSize: 8,
                  child: const Icon(Icons.terminal_rounded, size: 20),
                ),
                tooltip: 'Transfer log',
                onPressed: () => showTransferLog(context, _log),
              ),
            ),
        ],
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        scrolledUnderElevation: 0,
      ),
      body: SafeArea(
        child: _state == _State.pickFiles
            ? SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: _buildBody(),
                  ),
                ),
              )
            : Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: _buildBody(),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildBody() {
    switch (_state) {
      case _State.pickFiles:
        return _buildFilePicker();
      case _State.creating:
        return _buildSpinner('Setting up secure channel\u2026');
      case _State.waiting:
        return _buildWaiting();
      case _State.connecting:
        return _buildSpinner('Connecting\u2026');
      case _State.handshake:
        return _buildSpinner('Encryption handshake\u2026');
      case _State.ready:
        return _buildVerification();
      case _State.sending:
        return _buildSending();
      case _State.awaitingConfirmation:
        return _buildAwaitingConfirmation();
      case _State.done:
        return _buildDone();
      case _State.rejected:
        return _buildResult(
          icon: Icons.block_rounded,
          title: 'Declined',
          subtitle: '${widget.friend.displayName} declined the transfer.',
        );
      case _State.error:
        return _buildErrorResult();
      case _State.connectionLost:
        return _buildConnectionLost();
    }
  }

  Widget _buildFilePicker() {
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Info row
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: cs.primaryContainer.withValues(alpha: 0.35),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              Icon(Icons.lock_outline, size: 16, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Direct end-to-end encrypted transfer',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.65),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        // File picker card
        GestureDetector(
          onTap: _isPickingFiles ? null : _showPickerOptions,
          child: Container(
            padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              border: Border.all(color: cs.outlineVariant),
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    Icons.drive_folder_upload_outlined,
                    size: 24,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Choose files to share',
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                Text(
                  'Select from files or gallery.',
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: _isPickingFiles ? null : _showPickerOptions,
                    icon: const Icon(Icons.add_rounded),
                    label: Text(_files.isEmpty ? 'Add files' : 'Add more'),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_isPickingFiles) ...[
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _pickTotal == 0
                              ? 'Opening file picker…'
                              : 'Preparing file ${_pickCompleted + 1} of $_pickTotal',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  if (_pickCurrentName.isNotEmpty) ...[
                    const SizedBox(height: 7),
                    Text(
                      _pickCurrentName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurface.withValues(alpha: 0.55),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  LinearProgressIndicator(
                    value: _pickTotal == 0 ? null : _pickCompleted / _pickTotal,
                  ),
                ],
              ),
            ),
          ),
        ],
        if (_files.isNotEmpty) ...[
          const SizedBox(height: 14),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 200),
            child: Card(
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: _files.length,
                separatorBuilder: (_, _) => const Divider(height: 1),
                itemBuilder: (_, i) => ListTile(
                  dense: true,
                  leading: Icon(_fileIcon(_files[i].type), color: cs.primary),
                  title: Text(
                    _files[i].name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                  subtitle: Text(
                    formatBytes(_files[i].size),
                    style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurface.withValues(alpha: 0.5),
                    ),
                  ),
                  trailing: IconButton(
                    icon: Icon(Icons.close_rounded, size: 18, color: cs.error),
                    tooltip: 'Remove file',
                    onPressed: _isPickingFiles ? null : () {
                      setState(() => _files.removeAt(i));
                    },
                  ),
                  onTap: () => _previewFile(_files[i]),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '${_files.length} file${_files.length == 1 ? '' : 's'} \u00b7 ${formatBytes(_totalSize)}',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _isPickingFiles ? null : _startSession,
              icon: const Icon(Icons.send_rounded, size: 18),
              label: Text('Send to ${widget.friend.displayName}'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSpinner(String msg) {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 64),
      child: Column(
        children: [
          SizedBox(
            width: 36,
            height: 36,
            child: CircularProgressIndicator(strokeWidth: 3, color: cs.primary),
          ),
          const SizedBox(height: 18),
          Text(
            msg,
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWaiting() {
    final cs = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            SizedBox(
              width: 36,
              height: 36,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                color: cs.primary,
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'Request sent',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'Waiting for ${widget.friend.displayName} to accept the transfer.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.insert_drive_file_outlined,
                    size: 16,
                    color: cs.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '${_files.length} file${_files.length == 1 ? '' : 's'} \u00b7 ${formatBytes(_totalSize)}',
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurface.withValues(alpha: 0.6),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            TextButton(
              onPressed: _handleReset,
              child: Text('Cancel', style: TextStyle(color: cs.error)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildVerification() {
    final cs = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Icon(
                Icons.verified_user_outlined,
                color: cs.onPrimaryContainer,
                size: 26,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              'Verify this connection',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Ask ${widget.friend.displayName} to confirm this code matches theirs.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
            ),
            const SizedBox(height: 18),
            _verificationCodePill(context, _verificationCode),
            const SizedBox(height: 14),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: cs.onSurface.withValues(alpha: 0.4),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  'Waiting for acceptance\u2026',
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withValues(alpha: 0.55),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _verificationCodePill(BuildContext context, String code) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Text(
        code,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 34,
          fontWeight: FontWeight.w700,
          fontFamily: 'monospace',
          letterSpacing: 9,
          color: cs.onPrimaryContainer,
        ),
      ),
    );
  }

  Widget _buildAwaitingConfirmation() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'All files sent',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: cs.tertiary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '${widget.friend.displayName} is verifying the files...',
          style: TextStyle(
            fontSize: 13,
            color: cs.onSurface.withValues(alpha: 0.55),
          ),
        ),
        if (_verificationCode.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            'Verified: $_verificationCode',
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.5),
            ),
          ),
        ],
        const SizedBox(height: 14),
        ..._files.map(
          (file) => Card(
            margin: const EdgeInsets.symmetric(vertical: 4),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(Icons.check_circle, size: 16, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      file.name,
                      style: const TextStyle(fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    formatBytes(file.size),
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.4),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: const LinearProgressIndicator(value: 1.0, minHeight: 8),
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              p != null
                  ? '${formatBytes(p.totalBytes)} / ${formatBytes(p.totalBytes)}'
                  : formatBytes(_totalSize),
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
            Text(
              'Verifying',
              style: TextStyle(fontSize: 12, color: cs.tertiary),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildSending() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;
    if (p == null) return _buildSpinner('Preparing\u2026');

    final totalPct = p.totalBytes > 0
        ? p.totalBytesTransferred / p.totalBytes
        : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Sending to ${widget.friend.displayName}',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Text(
              '${(totalPct * 100).toInt()}%',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(value: totalPct, minHeight: 8),
        ),
        const SizedBox(height: 10),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              '${formatBytes(p.totalBytesTransferred)} / ${formatBytes(p.totalBytes)}',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
            Text(
              formatSpeed(p.speedBps),
              style: TextStyle(fontSize: 12, color: cs.tertiary),
            ),
            Text(
              'ETA: ${formatEta(p.etaSeconds)}',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        // Per-file list
        ..._files.asMap().entries.map((entry) {
          final i = entry.key;
          final file = entry.value;
          final isCurrentFile = i == p.fileIndex;
          final isCompleted = i < p.fileIndex;

          final filePct = isCompleted
              ? 1.0
              : (isCurrentFile && p.fileTotalBytes > 0
                    ? p.fileBytesTransferred / p.fileTotalBytes
                    : 0.0);

          return Card(
            margin: const EdgeInsets.symmetric(vertical: 4),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (isCompleted)
                        Icon(Icons.check_circle, size: 16, color: cs.primary)
                      else if (isCurrentFile)
                        Icon(Icons.upload_rounded, size: 16, color: cs.tertiary)
                      else
                        Icon(
                          Icons.circle_outlined,
                          size: 16,
                          color: cs.onSurface.withValues(alpha: 0.2),
                        ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          file.name,
                          style: const TextStyle(fontSize: 13),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Text(
                        formatBytes(file.size),
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.4),
                        ),
                      ),
                      if (isCurrentFile) ...[
                        const SizedBox(width: 8),
                        Text(
                          formatSpeed(p.speedBps),
                          style: TextStyle(fontSize: 11, color: cs.tertiary),
                        ),
                      ],
                    ],
                  ),
                  if (isCurrentFile || isCompleted) ...[
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: filePct,
                        minHeight: 4,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          );
        }),
      ],
    );
  }

  Widget _buildDone() {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: const Color(0xFF34D399).withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(22),
            ),
            child: const Icon(
              Icons.check_rounded,
              color: Color(0xFF34D399),
              size: 32,
            ),
          ),
          const SizedBox(height: 18),
          Text(
            'Delivered',
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            'All files sent to ${widget.friend.displayName}.',
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectionLost() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;
    final pct = p != null && p.totalBytes > 0
        ? p.totalBytesTransferred / p.totalBytes
        : 0.0;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: cs.error.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(22),
            ),
            child: Icon(Icons.wifi_off_rounded, color: cs.error, size: 30),
          ),
          const SizedBox(height: 18),
          Text(
            'Connection lost',
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            'The connection to ${widget.friend.displayName} dropped.',
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
            textAlign: TextAlign.center,
          ),
          if (p != null) ...[
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(value: pct, minHeight: 6),
            ),
            const SizedBox(height: 6),
            Text(
              '${formatBytes(p.totalBytesTransferred)} / ${formatBytes(p.totalBytes)} '
              '(${(pct * 100).toInt()}%) was sent before disconnection',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
          const SizedBox(height: 8),
          ..._files.asMap().entries.map((entry) {
            final i = entry.key;
            final file = entry.value;
            final wasCompleted = p != null && i < p.fileIndex;
            final wasInProgress = p != null && i == p.fileIndex;

            return Card(
              margin: const EdgeInsets.symmetric(vertical: 3),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    if (wasCompleted)
                      Icon(Icons.check_circle, size: 16, color: cs.primary)
                    else if (wasInProgress)
                      Icon(Icons.error_outline, size: 16, color: cs.error)
                    else
                      Icon(
                        Icons.circle_outlined,
                        size: 16,
                        color: cs.onSurface.withValues(alpha: 0.2),
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        file.name,
                        style: const TextStyle(fontSize: 13),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      wasCompleted
                          ? 'Sent'
                          : wasInProgress
                          ? 'Interrupted'
                          : formatBytes(file.size),
                      style: TextStyle(
                        fontSize: 12,
                        color: wasCompleted
                            ? cs.primary
                            : wasInProgress
                            ? cs.error
                            : cs.onSurface.withValues(alpha: 0.4),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: _handleReconnect,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Reconnect'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => showTransferLog(context, _log),
            icon: const Icon(Icons.terminal_rounded, size: 16),
            label: const Text('View Logs'),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: _handleReset, child: const Text('Start over')),
        ],
      ),
    );
  }

  Widget _buildErrorResult() {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: cs.error.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(22),
            ),
            child: Icon(Icons.warning_rounded, color: cs.error, size: 30),
          ),
          const SizedBox(height: 18),
          Text(
            'Transfer failed',
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            _error,
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          OutlinedButton.icon(
            onPressed: () => showTransferLog(context, _log),
            icon: const Icon(Icons.terminal_rounded, size: 16),
            label: const Text('View Logs'),
          ),
          const SizedBox(height: 10),
          FilledButton(
            onPressed: () {
              _cleanup();
              _peerCreated = false;
              WakelockPlus.disable();
              setState(() {
                _state = _State.pickFiles;
                _verificationCode = '';
                _progress = null;
                _error = '';
              });
              // Keep _files so user can retry
              _startSession();
            },
            child: const Text('Retry'),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Back'),
          ),
        ],
      ),
    );
  }

  Widget _buildResult({
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final cs = Theme.of(context).colorScheme;
    final color = cs.onSurface.withValues(alpha: 0.4);

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(22),
            ),
            child: Icon(icon, color: color, size: 30),
          ),
          const SizedBox(height: 18),
          Text(
            title,
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Back'),
          ),
        ],
      ),
    );
  }
}

class _PeerTransport implements Transport {
  final PeerManager _peer;
  _PeerTransport(this._peer);

  @override
  Future<void> send(Uint8List data) => _peer.send(data);

  @override
  int get bufferedAmount => _peer.bufferedAmount;

  @override
  set bufferedAmountLowThreshold(int value) =>
      _peer.bufferedAmountLowThreshold = value;

  @override
  void onBufferedAmountLow(void Function() callback) =>
      _peer.onBufferedAmountLow(callback);
}
