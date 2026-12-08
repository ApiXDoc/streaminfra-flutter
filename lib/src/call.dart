import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'signaling.dart';

/// 1:1 video call over StreamInfra — P2P WebRTC media, room signaling.
///
/// Signaling rides a `call.{callId}` room on the realtime bus:
///   call.sdp  { role, sdp, type }                    — offer/answer
///   call.ice  { candidate, sdpMid, sdpMLineIndex }   — trickle ICE both ways
///   call.ready { role }                              — callee announces;
///   caller (re)sends the offer on every ready → bind-order race-proof.
/// Media is peer↔peer SRTP — no server in the media path, ~200 ms latency.
/// Default STUN is the free Google pool; pass your own TURN server in
/// [iceServers] for symmetric-NAT networks (~15–20% of calls need it).
///
/// ```dart
/// final call = StreamInfraCall(signaling, '42');
/// call.onRemoteStream = () => setState(() {});
/// await call.startAsCaller();            // or startAsCallee()
/// // RTCVideoView(call.remoteRenderer)   ← peer video
/// // RTCVideoView(call.localRenderer)    ← own camera
/// await call.hangUp();                   // end, keep renderers
/// await call.dispose();                  // full teardown
/// ```
class StreamInfraCall {
  StreamInfraCall(this.signaling, this.callId,
      {Map<String, dynamic>? iceServers})
      : _iceServers = iceServers ??
            const {
              'iceServers': [
                {'urls': 'stun:stun.l.google.com:19302'},
                {'urls': 'stun:stun1.l.google.com:19302'},
              ]
            };

  /// Signaling transport — a [StreamInfraSignaling], or any adapter over
  /// the app's own realtime layer ([StreamInfraTransport]).
  final StreamInfraTransport signaling;
  final String callId;
  final Map<String, dynamic> _iceServers;

  RTCPeerConnection? _pc;
  MediaStream? _local;

  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();

  final _pendingCandidates = <RTCIceCandidate>[];
  bool _remoteDescSet = false;
  bool _caller = false;
  bool _ready = false;

  final _cancels = <VoidCallback>[];
  void Function()? onRemoteStream;
  void Function()? onConnectionLost;

  String get _channel => 'call.$callId';

  /// Caller path — captures local A/V, sends the offer. The callee may not
  /// be listening yet, so the offer is (re)sent on every `call.ready`.
  Future<void> startAsCaller() async {
    _caller = true;
    await _init();
    await _sendOffer();
  }

  /// Callee path — waits for the caller's offer, then answers. Announces
  /// `call.ready` so the caller (re)sends the offer if it was missed.
  Future<void> startAsCallee() async {
    _caller = false;
    await _init();
    signaling.sendEvent(_channel, 'call.ready', {'role': 'callee'});
  }

  Future<void> _sendOffer() async {
    final pc = _pc;
    if (pc == null) return;
    final offer = await pc.createOffer();
    await pc.setLocalDescription(offer);
    signaling.sendEvent(_channel, 'call.sdp',
        {'role': 'caller', 'type': offer.type, 'sdp': offer.sdp});
  }

  Future<void> _init() async {
    await localRenderer.initialize();
    await remoteRenderer.initialize();

    _pc = await createPeerConnection(_iceServers, {
      'mandatory': {},
      'optional': [
        {'DtlsSrtpKeyAgreement': true},
      ],
    });

    _local = await navigator.mediaDevices.getUserMedia({
      'audio': true,
      'video': {'facingMode': 'user', 'width': 640, 'height': 480},
    });
    localRenderer.srcObject = _local;
    for (final t in _local!.getTracks()) {
      await _pc!.addTrack(t, _local!);
    }

    _pc!
      ..onIceCandidate = (c) {
        if (c.candidate == null) return;
        signaling.sendEvent(_channel, 'call.ice', {
          'candidate': c.candidate,
          'sdpMid': c.sdpMid,
          'sdpMLineIndex': c.sdpMLineIndex,
        });
      }
      ..onTrack = (e) {
        if (e.streams.isNotEmpty) {
          remoteRenderer.srcObject = e.streams.first;
          onRemoteStream?.call();
        }
      }
      ..onConnectionState = (s) {
        if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
            s == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          onConnectionLost?.call();
        }
      };

    // signaling binds — one room socket carries both directions
    _cancels.addAll([
      signaling.bindEvent(_channel, 'call.sdp', _onSdp),
      signaling.bindEvent(_channel, 'call.ice', _onIce),
      signaling.bindEvent(_channel, 'call.ready', (_) {
        if (_caller && !_remoteDescSet) _sendOffer();
      }),
    ]);
    _ready = true;
  }

  Future<void> _onSdp(Map<String, dynamic> m) async {
    final pc = _pc;
    if (pc == null || !_ready) return;
    final type = m['type'] as String?;
    final sdp = m['sdp'] as String?;
    if (sdp == null || type == null) return;

    // caller ignores its own offer echo; callee ignores its own answer echo
    if (_caller && type == 'offer') return;
    if (!_caller && type == 'answer') return;

    await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
    _remoteDescSet = true;
    for (final c in _pendingCandidates) {
      await pc.addCandidate(c);
    }
    _pendingCandidates.clear();

    if (type == 'offer' && !_caller) {
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      signaling.sendEvent(_channel, 'call.sdp',
          {'role': 'callee', 'type': answer.type, 'sdp': answer.sdp});
    }
  }

  Future<void> _onIce(Map<String, dynamic> m) async {
    final pc = _pc;
    if (pc == null) return;
    final cand = m['candidate'] as String?;
    if (cand == null) return;
    final c = RTCIceCandidate(
        cand, m['sdpMid'] as String?, m['sdpMLineIndex'] as int?);
    if (_remoteDescSet) {
      await pc.addCandidate(c);
    } else {
      _pendingCandidates.add(c);
    }
  }

  // ── in-call controls ───────────────────────────────────────────────────

  void setMuted(bool muted) {
    for (final t in _local?.getAudioTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = !muted;
    }
  }

  void setVideoEnabled(bool enabled) {
    for (final t in _local?.getVideoTracks() ?? const <MediaStreamTrack>[]) {
      t.enabled = enabled;
    }
  }

  Future<void> switchCamera() async {
    final v = _local?.getVideoTracks().firstOrNull;
    if (v != null) await Helper.switchCamera(v);
  }

  Future<void> setSpeakerphone(bool on) => Helper.setSpeakerphoneOn(on);

  // ── teardown ───────────────────────────────────────────────────────────

  /// End the media session — renderers stay alive for reuse via
  /// startAsCaller/startAsCallee.
  Future<void> hangUp() async {
    for (final c in _cancels) {
      c();
    }
    _cancels.clear();
    await _pc?.close();
    _pc = null;
    _local?.getTracks().forEach((t) => t.stop());
    await _local?.dispose();
    _local = null;
    localRenderer.srcObject = null;
    remoteRenderer.srcObject = null;
  }

  Future<void> dispose() async {
    await hangUp();
    await localRenderer.dispose();
    await remoteRenderer.dispose();
  }
}
