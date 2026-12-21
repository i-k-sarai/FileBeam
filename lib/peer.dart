/// WebRTC peer connection management using flutter_webrtc.
///
/// Creates and manages RTCPeerConnection + RTCDataChannel.
/// Handles offer/answer exchange, ICE candidates, and connection lifecycle.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'ice_config.dart';
import 'signaling.dart';

const _connectionTimeoutMs = 20000;
const _dataChannelLabel = 'p2p-transfer';

typedef DataChannelCallback = void Function();
typedef DataChannelMessageCallback = void Function(Uint8List data);
typedef ConnectionFailedCallback = void Function(String reason);
typedef ConnectionStateCallback = void Function(RTCPeerConnectionState state);
typedef DiagnosticCallback = void Function(String message);

class PeerCallbacks {
  final DataChannelCallback onDataChannelOpen;
  final DataChannelCallback onDataChannelClose;
  final DataChannelMessageCallback onDataChannelMessage;
  final ConnectionFailedCallback onConnectionFailed;
  final ConnectionStateCallback onConnectionStateChange;
  final DiagnosticCallback onDiagnostic;

  PeerCallbacks({
    required this.onDataChannelOpen,
    required this.onDataChannelClose,
    required this.onDataChannelMessage,
    required this.onConnectionFailed,
    required this.onConnectionStateChange,
    required this.onDiagnostic,
  });
}

class PeerManager {
  RTCPeerConnection? _pc;
  RTCDataChannel? _dc;
  StreamSubscription? _sessionSub;
  StreamSubscription? _candidatesSub;
  Timer? _timeout;
  final List<Map<String, dynamic>> _iceCandidateBuffer = [];
  Timer? _iceFlushTimer;
  bool _closed = false;
  bool _statsRecorded = false;
  bool _failureReported = false;
  RTCPeerConnectionState? _peerState;
  RTCIceConnectionState? _iceState;

  final String sid;
  final String uid;
  final String role;
  final PeerCallbacks callbacks;

  PeerManager({
    required this.sid,
    required this.uid,
    required this.role,
    required this.callbacks,
  });

  Future<void> createAsSender() async {
    _pc = await createPeerConnection(iceConfig);
    _setupPeerConnectionListeners();

    // Create data channel (sender creates it)
    _dc = await _pc!.createDataChannel(
      _dataChannelLabel,
      RTCDataChannelInit()..ordered = false,
    );
    _setupDataChannelListeners(_dc!);

    // Create offer
    final offer = await _pc!.createOffer();
    await _pc!.setLocalDescription(offer);
    await updateSessionOffer(sid, {'type': offer.type, 'sdp': offer.sdp});

    _listenForSignaling();
    _startConnectionTimeout();
  }

  Future<void> createAsReceiver(Map<String, dynamic> offer) async {
    _pc = await createPeerConnection(iceConfig);
    _setupPeerConnectionListeners();

    // Handle incoming data channel
    _pc!.onDataChannel = (channel) {
      _dc = channel;
      _setupDataChannelListeners(channel);
    };

    // Set remote description (offer) and create answer
    await _pc!.setRemoteDescription(
      RTCSessionDescription(offer['sdp'] as String?, offer['type'] as String?),
    );
    final answer = await _pc!.createAnswer();
    await _pc!.setLocalDescription(answer);
    await updateSessionAnswer(sid, {'type': answer.type, 'sdp': answer.sdp});

    _listenForSignaling();
    _startConnectionTimeout();
  }

  Future<void> send(Uint8List data) async {
    final channel = _dc;
    if (channel == null ||
        channel.state != RTCDataChannelState.RTCDataChannelOpen) {
      final reason =
          'WebRTC send rejected before native send: data channel is '
          '${channel?.state?.name ?? 'missing'}; ${_stateSnapshot()}';
      callbacks.onDiagnostic(reason);
      throw StateError(reason);
    }
    try {
      await channel.send(RTCDataChannelMessage.fromBinary(data));
    } catch (error) {
      final buffered = await _readBufferedAmount(channel);
      final reason =
          'WebRTC data channel send failed: native/plugin error="$error"; '
          'frameBytes=${data.length}; bufferedBytes=$buffered; '
          'channel=${channel.state?.name ?? 'unknown'}; ${_stateSnapshot()}';
      callbacks.onDiagnostic(reason);
      throw StateError(reason);
    }
  }

  int get bufferedAmount => _dc?.bufferedAmount ?? 0;

  Future<int> getCurrentBufferedAmount() async {
    final channel = _dc;
    if (channel == null) return 0;
    return channel.getBufferedAmount();
  }

  set bufferedAmountLowThreshold(int value) {
    // flutter_webrtc doesn't directly expose bufferedAmountLowThreshold on all platforms,
    // but we can track it manually
    _bufferedAmountLowThreshold = value;
  }

  int _bufferedAmountLowThreshold = 0;

  void onBufferedAmountLow(void Function() callback) {
    _onBufferedAmountLowCb = callback;
  }

  void Function()? _onBufferedAmountLowCb;

  void close() {
    if (_closed) return;
    _closed = true;
    _timeout?.cancel();
    _iceFlushTimer?.cancel();
    _sessionSub?.cancel();
    _candidatesSub?.cancel();
    _dc?.close();
    _pc?.close();
  }

  // --- Private ---

  void _setupPeerConnectionListeners() {
    if (_pc == null) return;

    _pc!.onIceCandidate = (candidate) {
      _bufferIceCandidate({
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };

    _pc!.onConnectionState = (state) {
      if (_closed) return;
      _peerState = state;
      callbacks.onConnectionStateChange(state);
      callbacks.onDiagnostic('Peer connection state: ${state.name}');

      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _timeout?.cancel();
        _timeout = null;
        _recordStats(true);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _recordStats(false);
        _reportConnectionFailure('WebRTC peer connection entered failed state.');
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        callbacks.onDiagnostic(
          'Peer connection disconnected; waiting for ICE to recover.',
        );
      }
    };

    _pc!.onIceConnectionState = (state) {
      if (_closed) return;
      _iceState = state;
      callbacks.onDiagnostic('ICE connection state: ${state.name}');
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
        _recordStats(false);
        _reportConnectionFailure('ICE connection entered failed state.');
      }
    };
  }

  void _setupDataChannelListeners(RTCDataChannel dc) {
    dc.onDataChannelState = (state) {
      if (_closed) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        callbacks.onDiagnostic('Data channel state: open');
        callbacks.onDataChannelOpen();
      } else if (state == RTCDataChannelState.RTCDataChannelClosing ||
          state == RTCDataChannelState.RTCDataChannelClosed) {
        final buffered = dc.bufferedAmount ?? 0;
        callbacks.onDiagnostic(
          'WebRTC data channel entered ${state.name}; '
          'bufferedBytes=$buffered; ${_stateSnapshot()}',
        );
        callbacks.onDataChannelClose();
      }
    };

    dc.onMessage = (msg) {
      if (_closed) return;
      callbacks.onDataChannelMessage(msg.binary);

      // Check bufferedAmountLow
      if (_onBufferedAmountLowCb != null &&
          (dc.bufferedAmount ?? 0) <= _bufferedAmountLowThreshold) {
        _onBufferedAmountLowCb!();
      }
    };
  }

  String _stateSnapshot() =>
      'peer=${_peerState?.name ?? 'unknown'}, '
      'ice=${_iceState?.name ?? 'unknown'}';

  Future<int> _readBufferedAmount(RTCDataChannel channel) async {
    try {
      return await channel.getBufferedAmount();
    } catch (_) {
      return channel.bufferedAmount ?? -1;
    }
  }

  void _bufferIceCandidate(Map<String, dynamic> candidate) {
    _iceCandidateBuffer.add(candidate);
    _iceFlushTimer?.cancel();
    _iceFlushTimer = Timer(
      const Duration(milliseconds: 100),
      _flushIceCandidates,
    );
  }

  Future<void> _flushIceCandidates() async {
    final candidates = List<Map<String, dynamic>>.from(_iceCandidateBuffer);
    _iceCandidateBuffer.clear();
    for (final candidate in candidates) {
      try {
        await addCandidate(sid, role, uid, candidate);
      } catch (e) {
        callbacks.onDiagnostic('Failed to publish local ICE candidate: $e');
      }
    }
  }

  void _listenForSignaling() {
    // Listen for session changes (to get answer for sender)
    _sessionSub = onSessionChange(sid, (data) async {
      if (data == null || _pc == null || _closed) return;

      try {
        if (role == 'sender' &&
            data.answer != null &&
            await _pc!.getRemoteDescription() == null) {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(
              data.answer!['sdp'] as String?,
              data.answer!['type'] as String?,
            ),
          );
        }
      } catch (e) {
        callbacks.onDiagnostic('Failed to apply remote SDP answer: $e');
        _reportConnectionFailure('Failed while applying the remote SDP answer: $e');
      }
    }, onError: (error, stackTrace) {
      callbacks.onDiagnostic('Firestore session listener failed: $error');
      _reportConnectionFailure('Signaling session listener failed: $error');
    });

    // Listen for ICE candidates
    _candidatesSub = onCandidates(sid, (candidateDoc) async {
      if (_pc == null || _closed) return;
      if (candidateDoc.from == role) return;

      try {
        await _pc!.addCandidate(
          RTCIceCandidate(
            candidateDoc.data['candidate'] as String?,
            candidateDoc.data['sdpMid'] as String?,
            candidateDoc.data['sdpMLineIndex'] as int?,
          ),
        );
      } catch (e) {
        callbacks.onDiagnostic('Failed to apply remote ICE candidate: $e');
      }
    }, onError: (error, stackTrace) {
      callbacks.onDiagnostic('Firestore ICE candidate listener failed: $error');
      _reportConnectionFailure('ICE signaling listener failed: $error');
    });
  }

  void _startConnectionTimeout() {
    _timeout = Timer(const Duration(milliseconds: _connectionTimeoutMs), () {
      if (_closed) return;
      _recordStats(false);
      _reportConnectionFailure(
        'Connection timed out after ${_connectionTimeoutMs ~/ 1000} seconds.',
      );
    });
  }

  void _reportConnectionFailure(String cause) {
    if (_closed || _failureReported) return;
    _failureReported = true;
    unawaited(_deliverConnectionFailure(cause));
  }

  Future<void> _deliverConnectionFailure(String cause) async {
    final details = await _connectionDiagnostics();
    if (_closed) return;
    callbacks.onConnectionFailed('$cause $details');
  }

  Future<String> _connectionDiagnostics() async {
    final stateSummary =
        'Peer state: ${_peerState?.name ?? 'unknown'}; '
        'ICE state: ${_iceState?.name ?? 'unknown'}.';
    if (_pc == null) return stateSummary;

    try {
      final stats = await _pc!.getStats();
      final pairs = stats.where((report) => report.type == 'candidate-pair');
      final summaries = <String>[];
      for (final pair in pairs) {
        final values = pair.values;
        summaries.add(
          'pair=${values['state'] ?? 'unknown'}, '
          'local=${values['localCandidateType'] ?? 'unknown'}, '
          'remote=${values['remoteCandidateType'] ?? 'unknown'}, '
          'requests=${values['requestsSent'] ?? '?'}, '
          'responses=${values['responsesReceived'] ?? '?'}, '
          'bytesSent=${values['bytesSent'] ?? '?'}, '
          'bytesReceived=${values['bytesReceived'] ?? '?'}',
        );
      }
      return summaries.isEmpty
          ? '$stateSummary No ICE candidate-pair stats were available.'
          : '$stateSummary ICE candidate pairs: ${summaries.join('; ')}';
    } catch (error) {
      return '$stateSummary Could not read ICE stats: $error';
    }
  }

  Future<void> _recordStats(bool success) async {
    if (_statsRecorded || _pc == null) return;
    _statsRecorded = true;

    var candidateType = 'unknown';
    var ipVersion = 'unknown';

    try {
      final stats = await _pc!.getStats();
      for (final report in stats) {
        if (report.type == 'candidate-pair') {
          final values = report.values;
          if (values['state'] == 'succeeded') {
            candidateType =
                (values['localCandidateType'] as String?) ?? 'unknown';
            final address = (values['localAddress'] as String?) ?? '';
            ipVersion = address.contains(':') ? 'IPv6' : 'IPv4';
          }
        }
      }
    } catch (_) {}

    try {
      await recordConnectionStats(
        candidateType: candidateType,
        ipVersion: ipVersion,
        success: success,
      );
    } catch (_) {}
  }
}
