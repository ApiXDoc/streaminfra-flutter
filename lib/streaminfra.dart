/// StreamInfra Flutter SDK — live video + chat + calls.
///
/// Watch (any platform):
/// ```dart
/// final room = StreamInfraRoom(
///   streamUrl: 'https://api.example.com/stream/TENANT/CHANNEL',
///   chatUrl:   'wss://api.example.com/chat/TENANT/CHANNEL',
/// );
/// StreamInfraVideoView(url: room.streamUrl);   // media_kit player widget
/// room.connect(); room.messages.listen(render);
/// ```
///
/// Broadcast (Android + iOS):
/// ```dart
/// StreamInfraBroadcaster.preview();            // camera preview widget
/// await StreamInfraBroadcaster.start(ingestUrl: 'https://…/ingest/T/C');
/// ```
///
/// 1:1 P2P call (Android + iOS + web where WebRTC is available):
/// ```dart
/// final sig = StreamInfraSignaling(base: 'https://api…', tenant: 'T');
/// final call = StreamInfraCall(sig, 'myCallId');
/// await call.startAsCaller();                  // or startAsCallee()
/// RTCVideoView(call.remoteRenderer);           // peer video
/// ```
library streaminfra;

export 'src/room.dart';
export 'src/signaling.dart';
export 'src/call.dart';
export 'src/broadcaster.dart';
export 'src/video_view.dart';
