import 'dart:async';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'dart:io';

import '../crypto.dart';
import '../firebase_service.dart';
import '../services/foreground_service.dart';
import '../services/history_service.dart';
import '../services/transfer_log.dart';
import '../services/gallery_picker.dart';
import '../services/user_service.dart';
import '../services/app_feedback.dart';
import '../signaling.dart';
import '../peer.dart';
import '../transfer.dart';
import '../widgets/log_viewer.dart';
import 'receiver_screen.dart';

enum SenderState {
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

class SenderScreen extends StatefulWidget {
  final List<TransferNotification> incomingRequests;
  final Future<void> Function(TransferNotification request) onAllowRequest;
  final Future<void> Function(TransferNotification request) onDenyRequest;
  final Future<void> Function() onRefresh;

  const SenderScreen({
    super.key,
    required this.incomingRequests,
    required this.onAllowRequest,
    required this.onDenyRequest,
    required this.onRefresh,
  });

  @override
  State<SenderScreen> createState() => SenderScreenState();
}

class SenderScreenState extends State<SenderScreen> {
  SenderState _state = SenderState.pickFiles;
  List<TransferFile> _files = [];
  bool _isPickingFiles = false;
  int _pickCompleted = 0;
  int _pickTotal = 0;
  String _pickCurrentName = '';
  String _shareUrl = '';
  String _verificationCode = '';
  TransferProgress? _progress;
  String _error = '';
  final _log = TransferLog();

  /// Exposed for the parent AppBar to show the log icon.
  TransferLog get log => _log;
  bool get isActiveTransfer => _state != SenderState.pickFiles;

  /// Notifies parent when active-transfer status changes.
  final activeNotifier = ValueNotifier<bool>(false);

  @override
  void setState(VoidCallback fn) {
    final wasBefore = isActiveTransfer;
    super.setState(fn);
    if (isActiveTransfer != wasBefore) {
      activeNotifier.value = isActiveTransfer;
    }
  }

  PeerManager? _peer;
  FileSender? _sender;
  DerivedKeys? _keys;
  String _sid = '';
  StreamSubscription? _cleanupSub;
  bool _peerCreated = false;
  Timer? _completionTimer;
  final _qrKey = GlobalKey();

  // Stored for use in callbacks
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
    setState(() => _state = SenderState.handshake);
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
        _state == SenderState.done ||
        _state == SenderState.error ||
        _state == SenderState.rejected ||
        _state == SenderState.connectionLost) {
      return;
    }
    // If we already sent all chunks and are waiting for confirmation,
    // the receiver likely verified fine and just closed the channel.
    // Don't fail — let the completion timer handle the timeout.
    if (_state == SenderState.awaitingConfirmation) return;

    // If connection drops during an active transfer, offer reconnect
    // instead of a hard failure.
    if (_state == SenderState.sending ||
        _state == SenderState.ready ||
        _state == SenderState.handshake) {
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
      setState(() => _state = SenderState.connectionLost);
      return;
    }
    _failTransfer('Connection lost before the recipient confirmed the files.');
  }

  Future<void> _onDataChannelMessage(Uint8List data) async {
    if (!mounted) return;

    // During handshake: receive receiver's public key + HMAC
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
          _log.error('HMAC verification failed — possible MITM');
          setState(() {
            _state = SenderState.error;
            _error = 'Handshake verification failed. The connection may have been intercepted.';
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
        _log.info(
          'Keys derived, verification code: ${derived.verificationCode}',
        );

        setState(() {
          _verificationCode = derived.verificationCode;
          _state = SenderState.ready;
        });

        // Compute hashes and send manifest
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
          if (mounted && _state == SenderState.sending) {
            _failTransfer(msg);
          }
        };
        _log.info('Manifest sent with ${_files.length} file(s)');
        await _sender!.sendManifest();
      } catch (e) {
        _log.error('Handshake failed: $e');
        if (mounted) {
          setState(() {
            _state = SenderState.error;
            _error = 'Handshake failed: $e';
          });
        }
        _peer?.close();
      }
      return;
    }

    // After handshake: handle control messages from receiver
    try {
      final result = await decryptFrame(_keys!.receiverKey, data);

      if (result.type == FrameType.accept) {
        _log.info('Receiver accepted — starting file transfer');
        setState(() => _state = SenderState.sending);
        WakelockPlus.enable();
        await TransferForegroundService.start(
          title: 'Sending files',
          body: 'Transfer in progress...',
        );
        final sender = _sender;
        if (sender == null) {
          throw StateError('Transfer sender is not ready.');
        }
        await sender.sendFiles();
        if (mounted && _state == SenderState.sending) {
          _log.info('All chunks sent, awaiting receiver confirmation');
          setState(() => _state = SenderState.awaitingConfirmation);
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
          setState(() => _state = SenderState.done);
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
        setState(() => _state = SenderState.rejected);
        await updateSessionStatus(_sid, 'rejected');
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
    } catch (e) {
      _log.error('Message processing error: $e');
      await _failTransfer('Transfer could not be completed. $e');
    }
  }

  void _onConnectionFailed(String reason) {
    _log.error('Connection failed: $reason');
    _failTransfer(reason);
  }

  Future<void> _failTransfer(String reason) async {
    if (!mounted ||
        _state == SenderState.done ||
        _state == SenderState.error ||
        _state == SenderState.connectionLost) {
      return;
    }

    // If the failure is a connection/send issue during active transfer,
    // go to connectionLost so the user can retry.
    final isConnectionIssue =
        reason.contains('buffer did not drain') ||
        reason.contains('Data channel') ||
        reason.contains('Connection lost') ||
        reason.contains('connection may have stalled');
    final wasSending =
        _state == SenderState.sending ||
        _state == SenderState.ready ||
        _state == SenderState.handshake;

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
        _state = SenderState.connectionLost;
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
      _state = SenderState.error;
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
    _log.info('Starting session with ${_files.length} file(s)');
    setState(() {
      _state = SenderState.creating;
      _error = '';
    });

    try {
      final uid = await FirebaseService.ensureAnonymousAuth();
      final sid = generateSid();
      final secret = generateSecret();
      _sid = sid;

      await createSession(sid, uid);

      final url = 'https://p2p-file-transfer-ipy4.vercel.app/s/$sid#$secret';
      _log.info('Session created: $sid');
      setState(() {
        _shareUrl = url;
        _state = SenderState.waiting;
      });

      // Generate ECDH key pair and store for callbacks
      _keyPair = await generateECDHKeyPair();
      _pubKeyRaw = exportPublicKey(_keyPair!);
      _secretBytes = base64urlDecode(secret);

      // Listen for session changes
      _cleanupSub = onSessionChange(sid, (session) async {
        if (!mounted) return;
        if (session == null) {
          setState(() {
            _state = SenderState.error;
            _error = 'Session was deleted.';
          });
          return;
        }

        if (session.status == 'joined' && !_peerCreated) {
          _peerCreated = true;
          setState(() => _state = SenderState.connecting);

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
          setState(() => _state = SenderState.rejected);
          AppFeedback.show(
            context,
            message: 'The recipient declined this transfer.',
            type: FeedbackType.info,
          );
        } else if (session.status == 'failed' && _state != SenderState.error) {
          _failTransfer('The transfer failed on the recipient’s device.');
        }
      }, onError: (error, stackTrace) {
        _log.error('Firestore session listener failed: $error');
        _failTransfer('Signaling failed while waiting for the receiver: $error');
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _state = SenderState.error;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _handleShare() async {
    await SharePlus.instance.share(ShareParams(text: _shareUrl));
  }

  Future<void> _handleShareQR() async {
    try {
      final boundary =
          _qrKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 3.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final pngBytes = byteData.buffer.asUint8List();
      final dir = await getTemporaryDirectory();
      final file = File('${dir.path}/filebeam_qr.png');
      await file.writeAsBytes(pngBytes);
      await SharePlus.instance.share(ShareParams(files: [XFile(file.path)]));
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not share QR code.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _handleCopy() async {
    await Clipboard.setData(ClipboardData(text: _shareUrl));
    if (mounted) {
      AppFeedback.show(
        context,
        message: 'Transfer link copied.',
        type: FeedbackType.success,
      );
    }
  }

  Future<void> _handleCancel() async {
    _sender?.cancel();
    _cleanup();
    try {
      if (_sid.isNotEmpty) await deleteSession(_sid);
    } catch (_) {}
    WakelockPlus.disable();
    _peerCreated = false;
    setState(() {
      _state = SenderState.pickFiles;
      _files = [];
      _shareUrl = '';
      _verificationCode = '';
      _progress = null;
      _error = '';
    });
  }

  void _handleReset() {
    _cleanup();
    _peerCreated = false;
    WakelockPlus.disable();
    setState(() {
      _state = SenderState.pickFiles;
      _files = [];
      _shareUrl = '';
      _verificationCode = '';
      _progress = null;
      _error = '';
    });
  }

  /// Reconnect after connection loss. Keeps the same files, creates a fresh
  /// session so the receiver can re-scan and the transfer restarts.
  void _handleReconnect() {
    _cleanup();
    _peerCreated = false;
    // Keep _files intact — that's the whole point.
    _log.info('Reconnecting with ${_files.length} file(s)...');
    setState(() {
      _shareUrl = '';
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

  static String _timeAgo(DateTime timestamp) {
    final diff = DateTime.now().difference(timestamp);
    if (diff.inSeconds < 60) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return '${(diff.inDays / 7).floor()}w ago';
  }

  bool get _isActiveState => _state != SenderState.pickFiles;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: widget.onRefresh,
          child: _isActiveState
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: _buildBody(),
                    ),
                  ),
                )
              : SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildIncomingRequests(context),
                        const SizedBox(height: 20),
                        _buildBody(),
                        const SizedBox(height: 14),
                        _buildReceiveCard(context),
                      ],
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _buildIncomingRequests(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Incoming transfers',
                style: Theme.of(context).textTheme.titleLarge
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            if (widget.incomingRequests.isNotEmpty)
              Badge(
                label: Text('${widget.incomingRequests.length}'),
                backgroundColor: cs.primaryContainer,
                textColor: cs.onPrimaryContainer,
              ),
          ],
        ),
        const SizedBox(height: 10),
        if (widget.incomingRequests.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(17),
              child: Row(
                children: [
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Icon(
                      Icons.inbox_outlined,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Nothing waiting for you',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Incoming requests will appear here.',
                          style: TextStyle(
                            fontSize: 13,
                            color: cs.onSurface.withValues(alpha: 0.58),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          )
        else
          ...widget.incomingRequests.map(
            (request) => _incomingRequestCard(context, request),
          ),
      ],
    );
  }

  Widget _incomingRequestCard(
    BuildContext context,
    TransferNotification request,
  ) {
    final cs = Theme.of(context).colorScheme;
    final data = request.data ?? const <String, dynamic>{};
    final rawFiles = data['files'];
    final files = rawFiles is List
        ? rawFiles.whereType<Map>().toList(growable: false)
        : const <Map>[];
    final fileCount = files.length;
    final totalSize = data['totalSize'] is num
        ? (data['totalSize'] as num).toInt()
        : 0;
    final firstFileName = files.isNotEmpty ? files.first['name'] : null;

    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: cs.primaryContainer,
                  foregroundColor: cs.onPrimaryContainer,
                  child: Text(
                    request.fromUsername.isEmpty
                        ? '?'
                        : request.fromUsername[0].toUpperCase(),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              request.fromUsername.isEmpty
                                  ? 'Someone'
                                  : '@${request.fromUsername}',
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _timeAgo(request.timestamp),
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurface.withValues(alpha: 0.4),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '$fileCount file${fileCount == 1 ? '' : 's'} ready for review',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.6),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (firstFileName is String) ...[
              const SizedBox(height: 13),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.insert_drive_file_outlined,
                      size: 18,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        fileCount == 1
                            ? firstFileName
                            : '$firstFileName + ${fileCount - 1} more',
                        style: const TextStyle(fontSize: 13),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      formatBytes(totalSize),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurface.withValues(alpha: 0.58),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => widget.onDenyRequest(request),
                    child: const Text('Deny'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () => widget.onAllowRequest(request),
                    icon: const Icon(Icons.check_rounded, size: 18),
                    label: const Text('Allow'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReceiveCard(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Row(
          children: [
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: cs.secondaryContainer,
                borderRadius: BorderRadius.circular(15),
              ),
              child: Icon(
                Icons.qr_code_scanner_rounded,
                color: cs.onSecondaryContainer,
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Receiving a file?',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    'Scan the sender’s QR code',
                    style: TextStyle(
                      fontSize: 12,
                      color: cs.onSurface.withValues(alpha: 0.58),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonal(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const ReceiverScreen()),
              ),
              child: const Text('Scan'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    switch (_state) {
      case SenderState.pickFiles:
        return _buildFilePicker();
      case SenderState.creating:
        return _buildSpinner('Setting up session...');
      case SenderState.waiting:
        return _buildWaiting();
      case SenderState.connecting:
        return _buildSpinner('Establishing direct connection...');
      case SenderState.handshake:
        return _buildSpinner('Performing encryption handshake...');
      case SenderState.ready:
        return _buildReady();
      case SenderState.sending:
        return _buildSending();
      case SenderState.awaitingConfirmation:
        return _buildAwaitingConfirmation();
      case SenderState.done:
        return _buildDone();
      case SenderState.rejected:
        return _buildRejected();
      case SenderState.error:
        return _buildError();
      case SenderState.connectionLost:
        return _buildConnectionLost();
    }
  }

  Widget _buildFilePicker() {
    final cs = Theme.of(context).colorScheme;

    return Column(
      children: [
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
                  width: 54,
                  height: 54,
                  decoration: BoxDecoration(
                    color: cs.primaryContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.drive_folder_upload_outlined,
                    size: 27,
                    color: cs.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 17),
                Text(
                  'Choose files to send',
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 5),
                Text(
                  'Select from files or gallery.',
                  style: TextStyle(
                    fontSize: 13,
                    color: cs.onSurface.withValues(alpha: 0.58),
                  ),
                ),
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _isPickingFiles ? null : _showPickerOptions,
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('Add files'),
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
          const SizedBox(height: 16),
          Text(
            '${_files.length} file${_files.length > 1 ? "s" : ""} selected (${formatBytes(_totalSize)})',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 8),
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
                    style: const TextStyle(fontSize: 13),
                    overflow: TextOverflow.ellipsis,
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
          const SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _isPickingFiles ? null : _startSession,
              icon: const Icon(Icons.link, size: 18),
              label: const Text('Create Share Link'),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSpinner(String message) {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 48),
      child: Column(
        children: [
          const SizedBox(
            width: 32,
            height: 32,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(height: 16),
          Text(
            message,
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

    return Column(
      children: [
        Text(
          'Share this link with the recipient:',
          style: TextStyle(
            fontSize: 14,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 12),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Text(
              _shareUrl,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
              textAlign: TextAlign.center,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            FilledButton.icon(
              onPressed: _handleShare,
              icon: const Icon(Icons.share, size: 18),
              label: const Text('Share'),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              onPressed: _handleCopy,
              icon: const Icon(Icons.copy, size: 18),
              label: const Text('Copy'),
            ),
          ],
        ),
        const SizedBox(height: 24),
        RepaintBoundary(
          key: _qrKey,
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: QrImageView(
                data: _shareUrl,
                size: 180,
                backgroundColor: Colors.white,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: _handleShareQR,
          icon: const Icon(Icons.image_outlined, size: 18),
          label: const Text('Share QR'),
        ),
        const SizedBox(height: 24),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: cs.tertiary,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Waiting for recipient to connect...',
              style: TextStyle(
                fontSize: 14,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          '${_files.length} file${_files.length > 1 ? "s" : ""} (${formatBytes(_totalSize)})',
          style: TextStyle(
            fontSize: 12,
            color: cs.onSurface.withValues(alpha: 0.4),
          ),
        ),
        const SizedBox(height: 16),
        TextButton(
          onPressed: _handleCancel,
          child: Text('Cancel', style: TextStyle(color: cs.error)),
        ),
      ],
    );
  }

  Widget _buildReady() {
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
              'Check the security code',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Make sure it matches the receiver’s code before sending.',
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
            const SizedBox(height: 12),
            TextButton(
              onPressed: _handleCancel,
              child: Text('Cancel', style: TextStyle(color: cs.error)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAwaitingConfirmation() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;

    return Column(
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
          'Waiting for the receiver to verify each file...',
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
        // Show all files as completed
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

  Widget _buildSending() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;
    if (p == null) return _buildSpinner('Preparing...');

    final totalPct = p.totalBytes > 0
        ? p.totalBytesTransferred / p.totalBytes
        : 0.0;

    return Column(
      children: [
        const Text(
          'Uploading files...',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w500),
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
        const SizedBox(height: 16),
        // Per-file progress list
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
                        Icon(Icons.upload, size: 16, color: cs.tertiary)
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
        const SizedBox(height: 12),
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: totalPct, minHeight: 8),
        ),
        const SizedBox(height: 8),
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
        TextButton(
          onPressed: _handleCancel,
          child: Text('Cancel Transfer', style: TextStyle(color: cs.error)),
        ),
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
            'Transfer complete',
            style: Theme.of(context).textTheme.titleLarge
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            'All files delivered and verified.',
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
            ),
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: _handleReset,
            child: const Text('Send more files'),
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
            'The connection dropped during the transfer.',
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
          // Show files with status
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

  Widget _buildError() {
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
                _state = SenderState.pickFiles;
                _shareUrl = '';
                _verificationCode = '';
                _progress = null;
                _error = '';
              });
              // Keep _files so user can retry with same files
              _startSession();
            },
            child: const Text('Retry'),
          ),
          const SizedBox(height: 8),
          TextButton(onPressed: _handleReset, child: const Text('Start over')),
        ],
      ),
    );
  }

  Widget _buildRejected() {
    return _buildResultScreen(
      icon: Icons.block_rounded,
      title: 'Declined',
      subtitle: 'The recipient declined the files.',
    );
  }

  Widget _buildResultScreen({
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
            onPressed: _handleReset,
            child: const Text('Start over'),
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
