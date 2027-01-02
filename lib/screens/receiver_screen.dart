import 'dart:async';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../crypto.dart';
import '../firebase_service.dart';
import '../services/app_feedback.dart';
import '../services/foreground_service.dart';
import '../services/history_service.dart';
import '../services/media_preferences.dart';
import '../services/transfer_log.dart';
import '../signaling.dart';
import '../peer.dart';
import '../transfer.dart';
import '../widgets/log_viewer.dart';
import '../widgets/apple_back_button.dart';
import '../widgets/media_viewer.dart';
import '../widgets/transfer_progress_panel.dart';
import '../widgets/filebeam_design.dart';
import 'history_screen.dart';

enum ReceiverState {
  scan,
  readyToConnect,
  connecting,
  handshake,
  waitingManifest,
  confirm,
  receiving,
  verifying,
  finalizing,
  done,
  error,
  expired,
  claimed,
  rejected,
  cancelled,
}

class ReceiverScreen extends StatefulWidget {
  final String? sid;
  final String? secret;

  const ReceiverScreen({super.key, this.sid, this.secret});

  @override
  State<ReceiverScreen> createState() => _ReceiverScreenState();
}

class _ReceiverScreenState extends State<ReceiverScreen> {
  ReceiverState _state = ReceiverState.scan;
  String _sid = '';
  String _secret = '';
  String _verificationCode = '';
  FileManifest? _manifest;
  TransferProgress? _progress;
  String _error = '';
  List<ReceivedFile> _receivedFiles = [];
  bool _sessionEnded = false;
  final _log = TransferLog();
  int _verifyFileIndex = 0;
  int _verifyFileTotal = 0;
  int _verifyBytesProcessed = 0;
  int _verifyBytesTotal = 0;
  int _verifyProgressBucket = -1;
  int _verifyLoggedFileIndex = -1;

  PeerManager? _peer;
  FileReceiver? _receiver;
  DerivedKeys? _keys;
  final _scannerController = MobileScannerController();

  // Stored for use in callbacks
  EcdhKeyPairWrapper? _keyPair;
  Uint8List? _pubKeyRaw;
  Uint8List? _secretBytes;

  @override
  void initState() {
    super.initState();
    if (widget.sid != null &&
        widget.secret != null &&
        widget.secret!.isNotEmpty) {
      _sid = widget.sid!;
      _secret = widget.secret!;
      _state = ReceiverState.readyToConnect;
    }
  }

  @override
  void dispose() {
    _scannerController.dispose();
    _peer?.close();
    WakelockPlus.disable();
    super.dispose();
  }

  void _onQRScanned(String url) {
    try {
      final uri = Uri.parse(url);
      if (uri.pathSegments.length >= 2 && uri.pathSegments[0] == 's') {
        final sid = uri.pathSegments[1];
        final secret = uri.fragment;
        if (sid.isNotEmpty && secret.isNotEmpty) {
          setState(() {
            _sid = sid;
            _secret = secret;
            _state = ReceiverState.readyToConnect;
          });
        }
      }
    } catch (_) {
      setState(() {
        _error = 'Invalid QR code.';
        _state = ReceiverState.error;
      });
    }
  }

  Future<void> _pickQRFromGallery() async {
    final picker = ImagePicker();
    final image = await picker.pickImage(source: ImageSource.gallery);
    if (image == null) return;

    final result = await _scannerController.analyzeImage(image.path);
    if (result == null || !result.barcodes.isNotEmpty) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'No QR code found in the selected image.',
          type: FeedbackType.error,
        );
      }
      return;
    }
    final raw = result.barcodes.first.rawValue;
    if (raw != null) {
      _onQRScanned(raw);
    }
  }

  void _onDataChannelOpen() {
    if (!mounted) return;
    _log.info('Data channel opened');
    setState(() => _state = ReceiverState.handshake);
  }

  void _onDataChannelClose() {
    _log.warn('Data channel closed (state: $_state)');
    if (!mounted) return;
    final shouldReportFailure =
        _state != ReceiverState.done &&
        _state != ReceiverState.error &&
        _state != ReceiverState.rejected &&
        _state != ReceiverState.cancelled;
    final wasFinalizing = _state == ReceiverState.finalizing;
    setState(() {
      if (_state == ReceiverState.done) {
        _sessionEnded = true;
      } else if (_state != ReceiverState.error &&
          _state != ReceiverState.rejected &&
          _state != ReceiverState.cancelled) {
        if (_receivedFiles.isNotEmpty) {
          _sessionEnded = true;
          _state = ReceiverState.done;
        } else {
          _error = 'Connection lost. The sender may have left.';
          _state = ReceiverState.error;
        }
      }
    });
    if (shouldReportFailure && mounted && _state == ReceiverState.error) {
      AppFeedback.show(
        context,
        message: wasFinalizing
            ? 'The sender did not confirm the completed transfer.'
            : 'Connection lost before the transfer completed.',
        type: FeedbackType.error,
      );
    }
  }

  Future<void> _onDataChannelMessage(Uint8List data) async {
    if (!mounted) return;

    // During handshake: receive sender's public key + HMAC
    if (_keys == null) {
      try {
        _log.info('Received handshake from sender');
        final msg = decodeHandshakeMessage(data);
        final valid = await verifyHandshakeHMAC(
          _secretBytes!,
          'sender',
          _sid,
          msg.publicKey,
          msg.hmac,
        );
        if (!valid) {
          _log.error('HMAC verification failed — possible MITM');
          setState(() {
            _state = ReceiverState.error;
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

        // Send our handshake back
        final hmac = await computeHandshakeHMAC(
          _secretBytes!,
          'receiver',
          _sid,
          _pubKeyRaw!,
        );
        final reply = encodeHandshakeMessage(
          HandshakeMessage(publicKey: _pubKeyRaw!, hmac: hmac),
        );
        await _peer?.send(reply);

        _log.info('Keys derived, code: ${derived.verificationCode}');
        setState(() {
          _verificationCode = derived.verificationCode;
          _state = ReceiverState.waitingManifest;
        });

        // Set up receiver
        final transport = _PeerTransport(_peer!);
        _receiver = FileReceiver(transport: transport, keys: derived);
        _receiver!.onLog = (msg) => _log.info(msg);
        _receiver!.onManifestCb = (manifest) {
          _log.info('Manifest received: ${manifest.length} file(s)');
          for (final f in manifest) {
            _log.info('  ${f.name} (${formatBytes(f.size)})');
          }
          if (mounted) {
            setState(() {
              _manifest = manifest;
              _state = ReceiverState.confirm;
            });
          }
        };
        _receiver!.onProgressCb = (p) {
          if (mounted) {
            setState(() => _progress = p);
            TransferForegroundService.update(
              body:
                  'Receiving ${p.fileName} \u00b7 ${(p.totalBytesTransferred / p.totalBytes * 100).toInt()}%',
            );
          }
        };
        _receiver!.onVerifyProgressCb =
            (fileIndex, totalFiles, bytesVerified, totalBytes) {
              if (mounted) {
                final bucket = totalBytes > 0
                    ? (bytesVerified * 100 ~/ totalBytes).clamp(0, 100).toInt()
                    : (totalFiles > 0 ? fileIndex * 100 ~/ totalFiles : 100);
                if (fileIndex < totalFiles &&
                    fileIndex != _verifyLoggedFileIndex) {
                  _verifyLoggedFileIndex = fileIndex;
                  _log.info('Verifying ${_manifest![fileIndex].name}...');
                } else if (fileIndex >= totalFiles &&
                    _verifyLoggedFileIndex != totalFiles) {
                  _verifyLoggedFileIndex = totalFiles;
                  _log.info('All files verified');
                }
                if (_state != ReceiverState.verifying ||
                    bucket != _verifyProgressBucket ||
                    fileIndex != _verifyFileIndex ||
                    totalFiles != _verifyFileTotal) {
                  _verifyProgressBucket = bucket;
                  setState(() {
                    _state = ReceiverState.verifying;
                    _verifyFileIndex = fileIndex;
                    _verifyFileTotal = totalFiles;
                    _verifyBytesProcessed = bytesVerified;
                    _verifyBytesTotal = totalBytes;
                  });
                  TransferForegroundService.update(
                    body: fileIndex < totalFiles
                        ? 'Verifying files · $bucket%'
                        : 'All files verified, saving...',
                  );
                }
              }
            };
        _receiver!.onCompleteCb = (files) async {
          WakelockPlus.disable();
          await TransferForegroundService.stop();
          for (final f in files) {
            if (f.path != null) {
              await HistoryService.addReceivedRecordFromPath(
                fileName: f.name,
                fileSize: f.size,
                sourcePath: f.path!,
              );
            } else {
              await HistoryService.addReceivedRecord(
                fileName: f.name,
                fileSize: f.size,
                fileData: f.data,
              );
            }
          }
          if (mounted) {
            setState(() => _receivedFiles = files);
          }
        };
        _receiver!.onAwaitingConfirmationCb = () {
          if (mounted) setState(() => _state = ReceiverState.finalizing);
        };
        _receiver!.onVerifiedCb = (files) {
          _log.info('Transfer verified — ${files.length} file(s) received');
          if (mounted) {
            setState(() {
              _receivedFiles = files;
              _state = ReceiverState.done;
            });
            AppFeedback.show(
              context,
              message: 'Files received and verified.',
              type: FeedbackType.success,
            );
            unawaited(_offerDeviceExportIfEnabled(files));
          }
        };
        _receiver!.onErrorCb = (err) {
          WakelockPlus.disable();
          TransferForegroundService.stop();
          _log.error(err);
          if (mounted) {
            setState(() {
              _state = ReceiverState.error;
              _error = err;
            });
            final toastMsg = err.contains('\n') ? err.split('\n').first : err;
            AppFeedback.show(
              context,
              message: toastMsg,
              type: FeedbackType.error,
            );
          }
        };
        _receiver!.onCancelCb = () {
          WakelockPlus.disable();
          TransferForegroundService.stop();
          _log.warn('Sender cancelled the transfer');
          if (mounted) {
            setState(() {
              if (_receivedFiles.isNotEmpty) {
                _sessionEnded = true;
                _state = ReceiverState.done;
              } else {
                _state = ReceiverState.cancelled;
              }
            });
          }
        };
      } catch (e) {
        if (mounted) {
          setState(() {
            _state = ReceiverState.error;
            _error = 'Handshake failed: $e';
          });
        }
        _peer?.close();
      }
      return;
    }

    // After handshake: delegate to receiver
    await _receiver?.handleMessage(data);
  }

  void _onConnectionFailed(String reason) {
    _log.error('Connection failed: $reason');
    if (!mounted) return;
    setState(() {
      _state = ReceiverState.error;
      _error = reason;
    });
    AppFeedback.show(context, message: reason, type: FeedbackType.error);
  }

  Future<void> _handleConnect() async {
    _log.clear();
    _log.info('Connecting to session $_sid');
    setState(() => _state = ReceiverState.connecting);

    try {
      final uid = await FirebaseService.ensureAnonymousAuth();
      _secretBytes = base64urlDecode(_secret);

      // Claim the session
      SessionDoc session;
      try {
        session = await claimSession(_sid, uid);
      } catch (e) {
        final msg = e.toString();
        if (msg.contains('already claimed')) {
          setState(() => _state = ReceiverState.claimed);
        } else if (msg.contains('expired') || msg.contains('not found')) {
          setState(() => _state = ReceiverState.expired);
        } else {
          setState(() {
            _state = ReceiverState.error;
            _error = msg;
          });
        }
        return;
      }

      // Wait for offer if not ready
      var currentSession = session;
      if (currentSession.offer == null) {
        var attempts = 0;
        while (currentSession.offer == null && attempts < 20) {
          await Future.delayed(const Duration(milliseconds: 500));
          final updated = await getSession(_sid);
          if (updated == null) {
            setState(() {
              _state = ReceiverState.error;
              _error = 'Session disappeared.';
            });
            return;
          }
          currentSession = updated;
          attempts++;
        }
        if (currentSession.offer == null) {
          setState(() {
            _state = ReceiverState.error;
            _error = 'Sender did not provide an offer. They may have left.';
          });
          return;
        }
      }

      // Generate ECDH key pair and store for callbacks
      _keyPair = await generateECDHKeyPair();
      _pubKeyRaw = exportPublicKey(_keyPair!);

      _peer = PeerManager(
        sid: _sid,
        uid: uid,
        role: 'receiver',
        callbacks: PeerCallbacks(
          onDataChannelOpen: _onDataChannelOpen,
          onDataChannelClose: _onDataChannelClose,
          onDataChannelMessage: _onDataChannelMessage,
          onConnectionFailed: _onConnectionFailed,
          onConnectionStateChange: (_) {},
          onDiagnostic: _log.info,
        ),
      );

      await _peer!.createAsReceiver(currentSession.offer!);
    } catch (e) {
      if (mounted) {
        setState(() {
          _state = ReceiverState.error;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _handleAccept() async {
    setState(() => _state = ReceiverState.receiving);
    WakelockPlus.enable();
    await TransferForegroundService.start(
      title: 'Receiving files',
      body: 'Transfer in progress...',
    );
    await _receiver?.sendAccept();
    if (mounted) {
      AppFeedback.show(
        context,
        message: 'Transfer accepted. Receiving files securely.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _handleReject() async {
    await _receiver?.sendReject();
    setState(() => _state = ReceiverState.rejected);
    await updateSessionStatus(_sid, 'rejected');
    if (mounted) {
      AppFeedback.show(
        context,
        message: 'Transfer request declined.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _saveFile(ReceivedFile file) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final path = '${dir.path}/${file.name}';
      if (file.path != null) {
        await File(file.path!).copy(path);
      } else {
        await File(path).writeAsBytes(file.data);
      }

      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Saved ${file.name}.',
          type: FeedbackType.success,
        );
      }

      await SharePlus.instance.share(ShareParams(files: [XFile(path)]));
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Save failed: $e',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _viewReceivedFile(ReceivedFile file) async {
    if (!MediaViewerScreen.canPreview(file.name)) return;
    var path = file.path;
    if (path == null) {
      final dir = await getTemporaryDirectory();
      path =
          '${dir.path}/${DateTime.now().microsecondsSinceEpoch}_${file.name}';
      await File(path).writeAsBytes(file.data);
    }
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MediaViewerScreen(filePath: path!, fileName: file.name),
      ),
    );
  }

  Future<void> _offerDeviceExportIfEnabled(List<ReceivedFile> files) async {
    if (!await MediaPreferences.exportReceivedMedia || !mounted) return;
    final paths = files.map((file) => file.path).whereType<String>().toList();
    if (paths.isEmpty) return;
    try {
      await SharePlus.instance.share(
        ShareParams(files: paths.map((path) => XFile(path)).toList()),
      );
    } catch (error) {
      _log.warn('Device export could not be opened: $error');
    }
  }

  int get _totalSize => _manifest?.fold<int>(0, (s, f) => s + f.size) ?? 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: Text(switch (_state) {
          ReceiverState.scan => 'Receive files',
          ReceiverState.confirm => 'Incoming files',
          ReceiverState.receiving => 'Receiving',
          ReceiverState.done => 'Files received',
          ReceiverState.error => 'Transfer interrupted',
          _ => 'Receive files',
        }),
        actions: [
          if (_state != ReceiverState.scan &&
              _state != ReceiverState.readyToConnect)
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
        child:
            _buildFlow() ??
            SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
              child: _buildBody(),
            ),
      ),
    );
  }

  Widget? _buildFlow() {
    final actions = switch (_state) {
      ReceiverState.scan => <Widget>[
        FilledButton(
          onPressed: _pasteShareLink,
          child: const Text('Paste a share link'),
        ),
      ],
      ReceiverState.confirm => <Widget>[
        FilledButton(
          onPressed: _handleAccept,
          child: const Text('Accept files'),
        ),
        OutlinedButton(onPressed: _handleReject, child: const Text('Decline')),
      ],
      ReceiverState.receiving => <Widget>[
        FilledButton(
          onPressed: _cancelReceiving,
          child: const Text('Cancel transfer'),
        ),
      ],
      ReceiverState.done => <Widget>[
        FilledButton(
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (context) => Scaffold(
                appBar: AppBar(
                  leading: fileBeamBackButton(context),
                  title: const Text('History'),
                ),
                body: const HistoryScreen(),
              ),
            ),
          ),
          child: const Text('View in History'),
        ),
        OutlinedButton(
          onPressed: () => Navigator.maybePop(context),
          child: const Text('Done'),
        ),
      ],
      ReceiverState.error => <Widget>[
        if (_sid.isNotEmpty && _secret.isNotEmpty)
          FilledButton(
            onPressed: _retryReceiving,
            child: const Text('Try again'),
          ),
        OutlinedButton(
          onPressed: () => Navigator.maybePop(context),
          child: const Text('Back to Transfer'),
        ),
        TextButton(
          onPressed: () => showTransferLog(context, _log),
          child: const Text('View logs'),
        ),
      ],
      _ => null,
    };
    return actions == null
        ? null
        : FileBeamFlow(content: [_buildBody()], actions: actions);
  }

  Future<void> _pasteShareLink() async {
    final link = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (!mounted || _state != ReceiverState.scan) return;
    if (link != null) _onQRScanned(link);
    if (_state != ReceiverState.readyToConnect) {
      setState(() => _state = ReceiverState.scan);
      AppFeedback.show(
        context,
        message: 'Copy a FileBeam share link first.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _cancelReceiving() async {
    if (_state != ReceiverState.receiving) return;
    setState(() => _state = ReceiverState.cancelled);
    final receiver = _receiver;
    receiver?.cancel();
    await receiver?.sendCancel();
    await TransferForegroundService.stop();
    if (mounted) Navigator.maybePop(context);
  }

  void _retryReceiving() {
    _receiver?.cancel();
    _receiver = null;
    _peer?.close();
    _peer = null;
    setState(() {
      _progress = null;
      _error = '';
      _state = ReceiverState.readyToConnect;
    });
  }

  Widget _buildBody() {
    switch (_state) {
      case ReceiverState.scan:
        return _buildScanner();
      case ReceiverState.readyToConnect:
        return _buildReadyToConnect();
      case ReceiverState.connecting:
        return _buildSpinner('Connecting\u2026');
      case ReceiverState.handshake:
        return _buildSpinner('Encryption handshake\u2026');
      case ReceiverState.waitingManifest:
        return _buildSpinner('Waiting for file information\u2026');
      case ReceiverState.confirm:
        return _buildConfirm();
      case ReceiverState.receiving:
        return _buildReceiving();
      case ReceiverState.verifying:
        return _buildVerifying();
      case ReceiverState.finalizing:
        return _buildFinalizing();
      case ReceiverState.done:
        return _buildDone();
      case ReceiverState.error:
        return _buildErrorResult();
      case ReceiverState.expired:
        return _buildResult(
          icon: Icons.timer_off_outlined,
          title: 'Link expired',
          subtitle:
              'This transfer link has expired. Ask the sender for a new one.',
        );
      case ReceiverState.claimed:
        return _buildResult(
          icon: Icons.person_off_outlined,
          title: 'Already claimed',
          subtitle: 'Someone else has already connected to this transfer.',
        );
      case ReceiverState.rejected:
        return _buildResult(
          icon: Icons.block_rounded,
          title: 'Declined',
          subtitle: 'You declined the file transfer.',
        );
      case ReceiverState.cancelled:
        return _buildResult(
          icon: Icons.block_rounded,
          title: 'Cancelled',
          subtitle: 'The sender cancelled the transfer.',
        );
    }
  }

  Widget _buildScanner() {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Text(
          'Scan the sender’s QR code',
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        ClipRRect(
          borderRadius: BorderRadius.circular(24),
          child: SizedBox(
            height: 300,
            child: Stack(
              fit: StackFit.expand,
              children: [
                MobileScanner(
                  controller: _scannerController,
                  onDetect: (capture) {
                    if (_state != ReceiverState.scan) return;
                    for (final barcode in capture.barcodes) {
                      final value = barcode.rawValue;
                      if (value != null) {
                        _onQRScanned(value);
                        return;
                      }
                    }
                  },
                ),
                IgnorePointer(
                  child: Center(
                    child: Container(
                      width: 148,
                      height: 148,
                      decoration: BoxDecoration(
                        border: Border.all(color: cs.primary, width: 2),
                        borderRadius: BorderRadius.circular(20),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        ValueListenableBuilder<MobileScannerState>(
          valueListenable: _scannerController,
          builder: (context, state, _) => OutlinedButton.icon(
            onPressed: state.torchState == TorchState.unavailable
                ? null
                : _scannerController.toggleTorch,
            icon: Icon(
              state.torchState == TorchState.on
                  ? Icons.flash_on
                  : Icons.flash_off,
            ),
            label: const Text('Flashlight'),
          ),
        ),
        TextButton.icon(
          onPressed: _pickQRFromGallery,
          icon: const Icon(Icons.photo_library_outlined),
          label: const Text('Pick QR from gallery'),
        ),
      ],
    );
  }

  Widget _buildReadyToConnect() {
    final cs = Theme.of(context).colorScheme;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Container(
              width: 60,
              height: 60,
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Icon(
                Icons.move_to_inbox_outlined,
                color: cs.onPrimaryContainer,
                size: 30,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Incoming file transfer',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 7),
            Text(
              'Connect to review the files and verify the sender before accepting.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _handleConnect,
                icon: const Icon(Icons.link_rounded),
                label: const Text('Connect & review'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.lock_outline, size: 15, color: cs.tertiary),
                const SizedBox(width: 6),
                Text(
                  'Direct and end-to-end encrypted',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSpinner(String message) {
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
            message,
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  Widget _buildConfirm() {
    final cs = Theme.of(context).colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(22),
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
                  'Verify before accepting',
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 6),
                Text(
                  'Confirm this code matches the sender\u2019s screen.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 18),
                _verificationCodePill(context, _verificationCode),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${_manifest!.length} file${_manifest!.length == 1 ? '' : 's'}',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    Text(
                      formatBytes(_totalSize),
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Container(
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 160),
                    child: ListView.builder(
                      shrinkWrap: true,
                      padding: const EdgeInsets.all(8),
                      itemCount: _manifest!.length,
                      itemBuilder: (_, i) => ListTile(
                        dense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                        ),
                        leading: Icon(
                          Icons.insert_drive_file_outlined,
                          color: cs.primary,
                          size: 20,
                        ),
                        title: Text(
                          _manifest![i].name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                        trailing: Text(
                          formatBytes(_manifest![i].size),
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurface.withValues(alpha: 0.5),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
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

  Widget _buildReceiving() {
    final p = _progress;
    if (p == null) return _buildSpinner('Waiting for files…');

    return TransferProgressPanel(
      title: 'Receiving files',
      progress: p.totalBytes > 0 ? p.totalBytesTransferred / p.totalBytes : 0,
      totalBytesTransferred: p.totalBytesTransferred,
      totalBytes: p.totalBytes,
      speedBps: p.speedBps,
      etaSeconds: p.etaSeconds,
      currentFileName: p.fileName,
      currentFileBytes: p.fileBytesTransferred,
      currentFileSize: p.fileTotalBytes,
      currentFileIndex: p.fileIndex,
      files: [
        for (final file in _manifest ?? const <FileManifestEntry>[])
          TransferProgressFile(name: file.name, size: file.size),
      ],
    );
  }

  Widget _buildVerifying() {
    final cs = Theme.of(context).colorScheme;
    final allDone = _verifyFileIndex >= _verifyFileTotal;
    final progress = _verifyBytesTotal > 0
        ? (_verifyBytesProcessed / _verifyBytesTotal).clamp(0.0, 1.0)
        : (_verifyFileTotal > 0
              ? (_verifyFileIndex / _verifyFileTotal).clamp(0.0, 1.0)
              : 0.0);
    final currentName =
        !allDone && _manifest != null && _verifyFileIndex < _manifest!.length
        ? _manifest![_verifyFileIndex].name
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        allDone ? 'Saving files' : 'Verifying files',
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(fontWeight: FontWeight.w700),
                      ),
                    ),
                    Text(
                      allDone ? '100%' : '${(progress * 100).round()}%',
                      style: TextStyle(
                        color: cs.primary,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: allDone ? 1 : progress,
                  minHeight: 8,
                ),
                if (currentName != null) ...[
                  const SizedBox(height: 14),
                  Text(
                    'Checking file integrity',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    currentName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ] else ...[
                  const SizedBox(height: 10),
                  Text(
                    'Files verified. Saving them to this device…',
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ],
                if (_verifyBytesTotal > 0) ...[
                  const SizedBox(height: 8),
                  Text(
                    '${formatBytes(_verifyBytesProcessed)} of ${formatBytes(_verifyBytesTotal)} checked',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (_manifest != null && _manifest!.length > 1)
          Card(
            child: Theme(
              data: Theme.of(context).copyWith(
                splashFactory: NoSplash.splashFactory,
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
              ),
              child: ExpansionTile(
                shape: const Border(),
                collapsedShape: const Border(),
                title: Text('Files · ${_manifest!.length}'),
                children: [
                  for (var i = 0; i < _manifest!.length; i++)
                    ListTile(
                      dense: true,
                      leading: Icon(
                        i < _verifyFileIndex
                            ? Icons.verified_rounded
                            : i == _verifyFileIndex && !allDone
                            ? Icons.sync_rounded
                            : Icons.circle_outlined,
                        color: i < _verifyFileIndex
                            ? cs.primary
                            : cs.onSurfaceVariant,
                        size: 19,
                      ),
                      title: Text(
                        _manifest![i].name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Text(
                        formatBytes(_manifest![i].size),
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildFinalizing() {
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
            const SizedBox(height: 16),
            Text(
              'Confirming delivery',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Your files are saved. Waiting for the sender to confirm.',
              textAlign: TextAlign.center,
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDone() {
    final cs = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Column(
        children: [
          FileBeamSummary(
            title:
                '${_receivedFiles.length} file${_receivedFiles.length == 1 ? '' : 's'} saved',
            detail: 'Open a file now or find it in History.',
            child: const Align(
              alignment: Alignment.centerLeft,
              child: Icon(Icons.check_circle_outline, color: Color(0xFFA0DCBA)),
            ),
          ),
          if (_sessionEnded) ...[
            const SizedBox(height: 6),
            Text(
              'Session ended by sender.',
              style: TextStyle(
                fontSize: 13,
                color: cs.onSurface.withValues(alpha: 0.4),
              ),
            ),
          ],
          const SizedBox(height: 20),
          ..._receivedFiles.map(
            (f) => Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(f.name, style: const TextStyle(fontSize: 14)),
                          Text(
                            formatBytes(f.size),
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurface.withValues(alpha: 0.5),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (MediaViewerScreen.canPreview(f.name))
                      IconButton(
                        tooltip: 'View in FileBeam',
                        onPressed: () => _viewReceivedFile(f),
                        icon: const Icon(Icons.play_circle_outline_rounded),
                      ),
                    FilledButton.tonal(
                      style: fileBeamTonalButton(context),
                      onPressed: () => _saveFile(f),
                      child: const Text('Export'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorResult() => FileBeamSummary(
    title: 'Transfer interrupted',
    detail: _error.split('\n').first,
    child: Align(
      alignment: Alignment.centerLeft,
      child: Icon(
        Icons.link_off_rounded,
        color: Theme.of(context).colorScheme.error,
      ),
    ),
  );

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
            style: TextStyle(fontSize: 14, color: cs.onSurfaceVariant),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Go back'),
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
