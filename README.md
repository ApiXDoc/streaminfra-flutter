# streaminfra (Flutter SDK)

Watch + broadcast + chat + 1:1 video calls on StreamInfra. ~3s broadcast latency, ~200ms P2P calls.

## Install

Add to your `pubspec.yaml`:

```yaml
dependencies:
  streaminfra:
    git: https://github.com/ApiXDoc/streaminfra-flutter.git
```

Or via CLI:

```bash
flutter pub add 'streaminfra:{"git":"https://github.com/ApiXDoc/streaminfra-flutter.git"}'
```

media_kit + flutter_webrtc come transitively. App-side permissions needed for broadcasting/calls: `CAMERA`, `RECORD_AUDIO` (Android manifest — merged automatically; request at runtime with permission_handler) and `NSCameraUsageDescription` / `NSMicrophoneUsageDescription` (iOS Info.plist).

## Watch + chat

```dart
import 'package:streaminfra/streaminfra.dart';

final room = StreamInfraRoom(
  streamUrl: 'https://YOUR-WORKER/stream/TENANT_ID/CHANNEL_ID',
  chatUrl:   'wss://YOUR-WORKER/chat/TENANT_ID/CHANNEL_ID',
);

// video — drop-in widget (media_kit under the hood, auto-reconnect)
StreamInfraVideoView(url: room.streamUrl);

// or bring your own player
final player = Player();
await player.open(Media(room.streamUrl), play: true);

// chat + presence
room.connect();
room.messages.listen((m) => print('${m.user}: ${m.text}'));
room.viewers.listen((n) => print('$n watching'));
room.live.listen((live) => print(live ? 'LIVE' : 'ended'));
room.sendChat('hello!', user: 'mike');
```

Get `streamUrl` / `chatUrl` from your dashboard → channel → keys, or the
`POST /v1/channels` API response (`httpStreamUrl` — swap `https`→`wss` for chat
path `/chat/`).

## Broadcast from the phone (Android + iOS)

Camera + mic encoded on-device (H.264/AAC → WebM chunks) → `POST /ingest`.
No relay, no third-party RTC SDK.

```dart
import 'package:streaminfra/streaminfra.dart';

// camera preview widget — drop anywhere in the tree
StreamInfraBroadcaster.preview();

await StreamInfraBroadcaster.start(
  ingestUrl: 'https://YOUR-WORKER/ingest/TENANT_ID/CHANNEL_ID',
  front: true, width: 1280, height: 720, fps: 30,
);

await StreamInfraBroadcaster.switchCamera();
await StreamInfraBroadcaster.setAudioEnabled(false); // mute
await StreamInfraBroadcaster.setVideoEnabled(false); // camera off
await StreamInfraBroadcaster.stop();                  // ends the stream
```

## 1:1 P2P video calls

WebRTC peer↔peer media (~200ms) with signaling over the realtime bus —
a `call.{id}` room carries SDP + trickle ICE.

```dart
final sig = StreamInfraSignaling(
  base:   'https://YOUR-WORKER',
  tenant: 'TENANT_ID',
  user:   'mike',
);

final call = StreamInfraCall(sig, 'call-42');
await call.startAsCaller();            // other side: startAsCallee()

// widgets: RTCVideoView(call.localRenderer) / RTCVideoView(call.remoteRenderer)
call.setMuted(true);
call.setVideoEnabled(false);
await call.switchCamera();
await call.hangUp();
await call.dispose();
```

Signaling is race-safe: the callee announces `call.ready` and the caller
(re)sends its offer, so either side may bind first. Default ICE config uses
the free Google STUN pool — pass `iceServers:` with your TURN credentials
for symmetric-NAT networks (~15–20% of calls need it).

## Generic signaling (custom rooms / events)

`StreamInfraSignaling` is also the escape hatch for app-defined channels —
room sockets open lazily, auto-reconnect, and close when the last binding
is cancelled:

```dart
final cancel = sig.bindEvent('stream.42', 'gift.sent', (d) => render(d));
sig.sendEvent('stream.42', 'heart.burst', {'delta': 1});
cancel();                              // unbinds; closes room if unused
sig.streamUrlFor('stream.42');         // → playback URL for VideoView
```

Doc-style events (`*.state`, `*.updated`) are cached and replayed to late
binders — the bus's `hello.state` replay keeps reconnecting clients in sync.

## Realtime bus (presence · DMs · custom events)

```dart
room.connect(user: 'riya');                 // named presence
room.events.listen((m) {                    // join / leave / dm / custom
  if (m['type'] == 'gift') renderGift(m);
});
room.users;                                 // List<RosterUser> roster
room.clientId;                              // your id
room.sendEvent('typing');                   // any custom type ≤32 chars
room.sendDM(otherClientId, {'text': 'hi'}); // private message
```
