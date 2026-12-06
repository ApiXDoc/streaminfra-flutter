# streaminfra (Flutter SDK)

Watch a StreamInfra live channel + chat in Flutter. ~3s latency.

## Install

Add to your `pubspec.yaml`:

```yaml
dependencies:
  streaminfra:
    git: https://github.com/ApiXDoc/streaminfra-flutter.git
  media_kit: ^1.1.10          # recommended player (handles live webm)
  media_kit_video: ^1.2.4
```

Or via CLI:

```bash
flutter pub add 'streaminfra:{"git":"https://github.com/ApiXDoc/streaminfra-flutter.git"}'
```

## Usage

```dart
import 'package:streaminfra/streaminfra.dart';
import 'package:media_kit/media_kit.dart';

final room = StreamInfraRoom(
  streamUrl: 'https://YOUR-WORKER/stream/TENANT_ID/CHANNEL_ID',
  chatUrl:   'wss://YOUR-WORKER/chat/TENANT_ID/CHANNEL_ID',
);

// video — feed the endless WebM stream to media_kit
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

## Broadcasting

v1 is viewer + chat only. Mobile broadcasting (camera → chunked upload)
ships in v2 via native muxers — broadcast from the web SDK today.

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
