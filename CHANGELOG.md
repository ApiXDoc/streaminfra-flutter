## 0.2.0

- **Broadcast from phones** — `StreamInfraBroadcaster` (Android CameraX+MediaCodec / iOS AVCapture+VideoToolbox → EBML → `/ingest`), self-registering Flutter plugin, `preview()` platform view, `switchCamera`, `setAudioEnabled`, `setVideoEnabled`, `stats`.
- **1:1 P2P video calls** — `StreamInfraCall` (WebRTC SRTP, SDP/ICE over realtime-bus `call.{id}` rooms, `call.ready` re-offer, injectable `StreamInfraTransport`, configurable `iceServers`).
- **`StreamInfraVideoView`** — drop-in media_kit player widget for `/stream` endpoints with reconnect + stall watchdog.
- **`StreamInfraSignaling`** — generic multi-room realtime transport: lazy room sockets, auto-reconnect, send-queue, doc-event replay (`*.state`/`*.updated`), auto-cleanup on last unbind.
- Moved `StreamInfraRoom` to `src/room.dart` (unchanged API); `streaminfra.dart` is now a barrel export.
- New deps: `flutter_webrtc`, `media_kit`, `media_kit_video`, `media_kit_libs_video`.

## 0.1.0

- Initial release: `StreamInfraRoom` — watch live WebM streams (feed `streamUrl` to media_kit), chat, presence roster, viewer counts, history, generic events, DMs.
