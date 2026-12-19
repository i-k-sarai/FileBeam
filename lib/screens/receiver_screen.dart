import 'dart:io';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../crypto.dart';
import '../firebase_service.dart';
import '../services/app_feedback.dart';
import '../services/foreground_service.dart';
import '../services/history_service.dart';
import '../services/transfer_log.dart';
import '../signaling.dart';
import '../peer.dart';
import '../transfer.dart';
import '../widgets/log_viewer.dart';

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
            _error =
                'Handshake verification failed. The connection may have been intercepted.';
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
        _peer?.send(reply);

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
        _receiver!.onVerifyProgressCb = (fileIndex, totalFiles) {
          if (mounted) {
            if (fileIndex < totalFiles) {
              _log.info('Verifying ${_manifest![fileIndex].name}...');
            } else {
              _log.info('All files verified');
            }
            setState(() {
              _state = ReceiverState.verifying;
              _verifyFileIndex = fileIndex;
              _verifyFileTotal = totalFiles;
            });
            TransferForegroundService.update(
              body: fileIndex < totalFiles
                  ? 'Verifying file ${fileIndex + 1}/$totalFiles...'
                  : 'All files verified, saving...',
            );
          }
        };
        _receiver!.onCompleteCb = (files) async {
          WakelockPlus.disable();
          await TransferForegroundService.stop();
          for (final f in files) {
            await HistoryService.addReceivedRecord(
              fileName: f.name,
              fileSize: f.size,
              fileData: f.data,
            );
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
      await File(path).writeAsBytes(file.data);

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

  int get _totalSize => _manifest?.fold<int>(0, (s, f) => s + f.size) ?? 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Icon(
              Icons.bolt_rounded,
              color: Theme.of(context).colorScheme.primary,
              size: 25,
            ),
            const SizedBox(width: 8),
            Text(
              'Receive',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
            ),
          ],
        ),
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
        child: Center(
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
          subtitle: 'This transfer link has expired. Ask the sender for a new one.',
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
      children: [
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
        Text(
          'Scan the sender\u2019s QR code',
          style: TextStyle(
            fontSize: 14,
            color: cs.onSurface.withValues(alpha: 0.6),
          ),
        ),
        const SizedBox(height: 16),
        ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: SizedBox(
            height: 300,
            child: MobileScanner(
              controller: _scannerController,
              onDetect: (capture) {
                final barcodes = capture.barcodes;
                for (final barcode in barcodes) {
                  if (barcode.rawValue != null) {
                    _onQRScanned(barcode.rawValue!);
                    return;
                  }
                }
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        OutlinedButton.icon(
          onPressed: _pickQRFromGallery,
          icon: const Icon(Icons.photo_library_outlined, size: 18),
          label: const Text('Pick QR from gallery'),
        ),
        const SizedBox(height: 12),
        Text(
          'Or open the shared link directly',
          style: TextStyle(
            fontSize: 13,
            color: cs.onSurface.withValues(alpha: 0.4),
          ),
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
              style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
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
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.58),
                  ),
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
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: cs.primary,
            ),
          ),
          const SizedBox(height: 18),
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
                  style: TextStyle(
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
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
                      style: TextStyle(
                        color: cs.onSurface.withValues(alpha: 0.55),
                      ),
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
        const SizedBox(height: 18),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: _handleReject,
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                child: const Text('Decline'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton.icon(
                onPressed: _handleAccept,
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('Accept'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
              ),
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

  Widget _buildReceiving() {
    final cs = Theme.of(context).colorScheme;
    final p = _progress;
    if (p == null) return _buildSpinner('Waiting for data\u2026');

    final totalPct =
        p.totalBytes > 0 ? p.totalBytesTransferred / p.totalBytes : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Downloading files',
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
        // Per-file progress
        if (_manifest != null)
          ...List.generate(_manifest!.length, (i) {
            final file = _manifest![i];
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
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        if (isCompleted)
                          Icon(Icons.check_circle, size: 16, color: cs.primary)
                        else if (isCurrentFile)
                          Icon(
                            Icons.download_rounded,
                            size: 16,
                            color: cs.tertiary,
                          )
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

  Widget _buildVerifying() {
    final cs = Theme.of(context).colorScheme;
    final allDone = _verifyFileIndex >= _verifyFileTotal;
    final pct = _verifyFileTotal > 0
        ? _verifyFileIndex / _verifyFileTotal
        : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                allDone ? 'Saving files' : 'Verifying files',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (!allDone)
              Text(
                '${_verifyFileIndex + 1} / $_verifyFileTotal',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: cs.primary,
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          allDone
              ? 'All files verified, saving to device...'
              : 'Checking file integrity...',
          style: TextStyle(
            fontSize: 13,
            color: cs.onSurface.withValues(alpha: 0.55),
          ),
        ),
        const SizedBox(height: 14),
        ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: LinearProgressIndicator(
            value: allDone ? null : pct,
            minHeight: 8,
          ),
        ),
        const SizedBox(height: 16),
        if (_manifest != null)
          ...List.generate(_manifest!.length, (i) {
            final file = _manifest![i];
            final isVerified = i < _verifyFileIndex;
            final isVerifying = i == _verifyFileIndex && !allDone;

            return Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    if (isVerified)
                      Icon(Icons.verified_rounded, size: 16, color: cs.primary)
                    else if (isVerifying)
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: cs.tertiary,
                        ),
                      )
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
                      isVerified
                          ? 'Verified'
                          : isVerifying
                              ? 'Verifying...'
                              : formatBytes(file.size),
                      style: TextStyle(
                        fontSize: 12,
                        color: isVerified
                            ? cs.primary
                            : isVerifying
                                ? cs.tertiary
                                : cs.onSurface.withValues(alpha: 0.4),
                      ),
                    ),
                  ],
                ),
              ),
            );
          }),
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
              style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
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
            'All files received and verified.',
            style: TextStyle(
              fontSize: 14,
              color: cs.onSurface.withValues(alpha: 0.55),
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
                          Text(
                            f.name,
                            style: const TextStyle(fontSize: 14),
                          ),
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
                    FilledButton.tonal(
                      onPressed: () => _saveFile(f),
                      child: const Text('Save'),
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

  Widget _buildErrorResult() {
    final cs = Theme.of(context).colorScheme;
    // Show first line as the main message; full diagnostic is in the logs
    final shortError = _error.contains('\n') ? _error.split('\n').first : _error;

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
            shortError,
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
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Go back'),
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
  void send(Uint8List data) => _peer.send(data);

  @override
  int get bufferedAmount => _peer.bufferedAmount;

  @override
  set bufferedAmountLowThreshold(int value) =>
      _peer.bufferedAmountLowThreshold = value;

  @override
  void onBufferedAmountLow(void Function() callback) =>
      _peer.onBufferedAmountLow(callback);
}
