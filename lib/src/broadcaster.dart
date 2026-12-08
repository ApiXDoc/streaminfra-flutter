import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Native broadcast pipeline — camera + mic encoded on-device and pushed
/// straight to StreamInfra `/ingest`. No relay, no third-party RTC.
///
/// Android: CameraX + MediaCodec (H.264/AAC) → EBML muxer → POST /ingest.
/// iOS:     AVCaptureSession + VideoToolbox + AudioConverter → same wire.
/// The phone emits WebM chunks directly; viewers play the channel's
/// `/stream` URL via [StreamInfraVideoView].
///
/// Camera/mic permissions must be granted before [start] (e.g. with
/// permission_handler). The host app needs the usual
/// CAMERA / RECORD_AUDIO manifest + Info.plist entries.
class StreamInfraBroadcaster {
  StreamInfraBroadcaster._();
  static const MethodChannel _ch = MethodChannel('streaminfra/broadcaster');

  /// Native broadcast exists on Android + iOS.
  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Camera preview — drop in wherever a local preview is needed.
  static Widget preview() {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return const UiKitView(viewType: 'streaminfra_preview');
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      return const AndroidView(
        viewType: 'streaminfra_preview',
        layoutDirection: TextDirection.ltr,
      );
    }
    return const ColoredBox(color: Colors.black);
  }

  /// Starts capture + encode + upload.
  /// [ingestUrl] — `https://…/ingest/{tenant}/{channel}` (no seq param;
  /// the plugin appends ?seq=N automatically).
  static Future<void> start({
    required String ingestUrl,
    bool front = true,
    int width = 1280,
    int height = 720,
    int fps = 30,
    int videoBps = 2500000,
    int audioBps = 96000,
  }) async {
    if (!supported) throw UnsupportedError('broadcaster: Android/iOS only');
    await _ch.invokeMethod('start', {
      'url': ingestUrl,
      'front': front,
      'width': width,
      'height': height,
      'fps': fps,
      'videoBps': videoBps,
      'audioBps': audioBps,
    });
  }

  /// Stops capture, flushes the tail chunk, DELETEs the stream.
  static Future<void> stop() async {
    if (!supported) return;
    try {
      await _ch.invokeMethod('stop');
    } catch (_) {}
  }

  static Future<void> switchCamera() async {
    if (!supported) return;
    await _ch.invokeMethod('switchCamera');
  }

  /// Host mute toggle — audio keeps running muted (keeps A/V sync).
  static Future<void> setAudioEnabled(bool on) async {
    if (!supported) return;
    await _ch.invokeMethod('setAudioEnabled', on);
  }

  /// Host camera-off toggle — the analyzer detaches; preview stays for a
  /// fast resume.
  static Future<void> setVideoEnabled(bool on) async {
    if (!supported) return;
    await _ch.invokeMethod('setVideoEnabled', on);
  }

  /// {seq, queued, running}
  static Future<Map<String, dynamic>> stats() async {
    if (!supported) return {'running': false};
    final m = await _ch.invokeMethod<Map>('stats');
    return m?.cast<String, dynamic>() ?? {'running': false};
  }
}
