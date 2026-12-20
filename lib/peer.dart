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

class PeerCallbacks {
  final DataChannelCallback onDataChannelOpen;
  final DataChannelCallback onDataChannelClose;
  final DataChannelMessageCallback onDataChannelMessage;
  final ConnectionFailedCallback onConnectionFailed;
  final ConnectionStateCallback onConnectionStateChange;

  PeerCallbacks({
    required this.onDataChannelOpen,
    required this.onDataChannelClose,
    required this.onDataChannelMessage,
    required this.onConnectionFailed,
    required this.onConnectionStateChange,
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
    await updateSessionOffer(sid, {
      'type': offer.type,
      'sdp': offer.sdp,
    });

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
    await updateSessionAnswer(sid, {
      'type': answer.type,
      'sdp': answer.sdp,
    });

    _listenForSignaling();
    _startConnectionTimeout();
  }

  void send(Uint8List data) {
    if (_dc == null || _dc!.state != RTCDataChannelState.RTCDataChannelOpen) {
      throw StateError('Data channel not open');
    }
    _dc!.send(RTCDataChannelMessage.fromBinary(data));
  }

  int get bufferedAmount => _dc?.bufferedAmount ?? 0;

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
      callbacks.onConnectionStateChange(state);

      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _timeout?.cancel();
        _timeout = null;
        _recordStats(true);
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _recordStats(false);
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          callbacks.onConnectionFailed(
            "Couldn't connect directly. This can happen on some home broadband or mobile networks. Try switching networks (Wi-Fi/mobile data) and retry.",
          );
        }
      }
    };
  }

  void _setupDataChannelListeners(RTCDataChannel dc) {
    dc.onDataChannelState = (state) {
      if (_closed) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        callbacks.onDataChannelOpen();
      } else if (state == RTCDataChannelState.RTCDataChannelClosing ||
          state == RTCDataChannelState.RTCDataChannelClosed) {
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

  void _bufferIceCandidate(Map<String, dynamic> candidate) {
    _iceCandidateBuffer.add(candidate);
    _iceFlushTimer?.cancel();
    _iceFlushTimer = Timer(const Duration(milliseconds: 100), _flushIceCandidates);
  }

  Future<void> _flushIceCandidates() async {
    final candidates = List<Map<String, dynamic>>.from(_iceCandidateBuffer);
    _iceCandidateBuffer.clear();
    for (final candidate in candidates) {
      try {
        await addCandidate(sid, role, uid, candidate);
      } catch (e) {
        // best effort
      }
    }
  }

  void _listenForSignaling() {
    // Listen for session changes (to get answer for sender)
    _sessionSub = onSessionChange(sid, (data) async {
      if (data == null || _pc == null || _closed) return;

      if (role == 'sender' && data.answer != null && await _pc!.getRemoteDescription() == null) {
        try {
          await _pc!.setRemoteDescription(
            RTCSessionDescription(
              data.answer!['sdp'] as String?,
              data.answer!['type'] as String?,
            ),
          );
        } catch (e) {
          // ignore
        }
      }
    });

    // Listen for ICE candidates
    _candidatesSub = onCandidates(sid, (candidateDoc) async {
      if (_pc == null || _closed) return;
      if (candidateDoc.from == role) return;

      try {
        await _pc!.addCandidate(RTCIceCandidate(
          candidateDoc.data['candidate'] as String?,
          candidateDoc.data['sdpMid'] as String?,
          candidateDoc.data['sdpMLineIndex'] as int?,
        ));
      } catch (e) {
        // ignore
      }
    });
  }

  void _startConnectionTimeout() {
    _timeout = Timer(const Duration(milliseconds: _connectionTimeoutMs), () {
      if (_closed) return;
      _recordStats(false);
      callbacks.onConnectionFailed(
        "Couldn't connect directly. This can happen on some home broadband or mobile networks. Try switching networks (Wi-Fi/mobile data) and retry.",
      );
    });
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
            candidateType = (values['localCandidateType'] as String?) ?? 'unknown';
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
