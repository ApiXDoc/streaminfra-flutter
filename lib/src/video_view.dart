import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Plays a StreamInfra `/stream` endpoint (endless WebM live stream) via
/// media_kit/libmpv — the only stack that decodes VP8/VP9 WebM on both
/// Android and iOS.
///
/// A `/stream` connection ends when the DO hibernates or the broadcaster
/// drops, so EOF/error both trigger a re-open until [State.dispose].
/// The watchdog also covers a stalled open (connected but no keyframe
/// from the broadcaster yet).
class StreamInfraVideoView extends StatefulWidget {
  const StreamInfraVideoView({super.key, required this.url});

  /// `https://…/stream/{tenant}/{channel}` — e.g.
  /// `signaling.streamUrlFor('stream.42')`.
  final String url;

  @override
  State<StreamInfraVideoView> createState() => _StreamInfraVideoViewState();
}

class _StreamInfraVideoViewState extends State<StreamInfraVideoView> {
  late final Player _player;
  late final VideoController _controller;
  final List<StreamSubscription> _subs = [];
  Timer? _retry;
  Timer? _watchdog;
  bool _disposed = false;
  bool _everPlayed = false;

  // media_kit throws "ensureInitialized must be called" if the host app
  // didn't init it — self-initialize so the widget works standalone.
  static bool _mediaKitReady = false;
  static void _ensureMediaKit() {
    if (_mediaKitReady) return;
    _mediaKitReady = true;
    MediaKit.ensureInitialized();
  }

  @override
  void initState() {
    super.initState();
    _ensureMediaKit();
    _player = Player();
    _controller = VideoController(_player);
    _subs.addAll([
      _player.stream.error.listen((_) => _scheduleReopen()),
      _player.stream.completed
          .listen((done) => done ? _scheduleReopen() : null),
      _player.stream.playing.listen((p) {
        if (p) _everPlayed = true;
      }),
    ]);
    _watchdog = Timer.periodic(const Duration(seconds: 8), (_) {
      if (!_disposed && !_player.state.playing && !_player.state.buffering) {
        _open();
      }
    });
    _open();
  }

  void _open() {
    if (_disposed) return;
    _player.open(Media(widget.url), play: true);
  }

  void _scheduleReopen() {
    if (_disposed || _retry != null) return;
    // A completed/error'd connection before the first frame usually means
    // the stream isn't live yet — retry on a slower cadence.
    _retry = Timer(Duration(seconds: _everPlayed ? 1 : 4), () {
      _retry = null;
      _open();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _watchdog?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: Video(
        controller: _controller,
        fill: Colors.black,
        controls: NoVideoControls,
      ),
    );
  }
}
