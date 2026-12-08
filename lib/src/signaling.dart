import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Minimal event-transport contract used by [StreamInfraCall] — lets
/// apps plug their own realtime layer (e.g. an existing singleton WS
/// service) into the call's signaling instead of this class.
///
/// `sendEvent(channel, type, data)` must reach every subscriber of
/// `channel`'s room (sender included); `bindEvent` returns a cancel
/// function that removes the handler.
abstract class StreamInfraTransport {
  void sendEvent(String channel, String type,
      [Map<String, dynamic> data = const {}]);
  VoidCallback bindEvent(String channel, String type,
      void Function(Map<String, dynamic> data) handler);
}

/// Generic realtime transport — one WebSocket per StreamInfra room,
/// opened lazily per channel name and multiplexed.
///
/// The wire format is the realtime-bus protocol:
///   client → {"type": "<event>", ...data}   (fans out to the whole room,
///   sender included — sender-side UI updates via the same handlers)
///   server → 'hello' {id, users, viewers, live, state} on connect;
///            'state' replays the last-seen payload of each doc-style
///            event (*.state / *.updated) so late joiners see current doc.
///
/// ```dart
/// final sig = StreamInfraSignaling(
///   base: 'https://streaminfra.example.workers.dev',
///   tenant: '3e05…',
/// );
/// final cancel = sig.bindEvent('call.42', 'call.sdp', (d) { … });
/// sig.sendEvent('call.42', 'call.sdp', {'sdp': …});
/// ```
class StreamInfraSignaling implements StreamInfraTransport {
  StreamInfraSignaling({
    required String base,
    required this.tenant,
    this.user = 'anon',
  })  : _httpBase = base.startsWith('ws')
            ? base.replaceFirst(RegExp(r'^ws'), 'http')
            : base,
        _wsBase = base.startsWith('http')
            ? base.replaceFirst(RegExp(r'^http'), 'ws')
            : base;

  /// Tenant id / api-key scope used in room paths.
  final String tenant;

  /// Display name — other clients see it in rosters. Can be changed any
  /// time; applies to rooms opened afterwards.
  String user;

  final String _httpBase;
  final String _wsBase;

  /// HTTP(S) base — /stream, /emit, /ingest endpoints live here.
  String get httpBase => _httpBase;

  /// Endless-WebM playback URL for a room — feed to [StreamInfraVideoView]
  /// or any media player: `sig.streamUrlFor('stream.42')`.
  String streamUrlFor(String roomId) =>
      '$_httpBase/stream/$tenant/${Uri.encodeComponent(roomId)}';

  /// Chat WS URL for a room (matches StreamInfraRoom's chatUrl).
  String chatUrlFor(String roomId) =>
      '$_wsBase/chat/$tenant/${Uri.encodeComponent(roomId)}';

  // ── state ─────────────────────────────────────────────────────────────

  final Map<String, _Room> _rooms = {};
  /// channel → event → bind-id → handler. Bind ids are unique per instance.
  final Map<String, Map<String, Map<int, void Function(Map<String, dynamic>)>>>
      _bindings = {};

  int _nextBindId = 0;

  /// Last payload per channel+event for doc-style events (*.state /
  /// *.updated) — late binders get the current value immediately.
  final Map<String, Map<String, dynamic>> _lastEvent = {};

  bool _closed = false;

  bool get isConnected => _rooms.values.any((r) => r.open);

  final _stateCtrl = StreamController<String>.broadcast();
  Stream<String> get connectionStates => _stateCtrl.stream;

  // ── room sockets ──────────────────────────────────────────────────────

  void _openRoom(String key) {
    if (_closed) return;
    final room = _rooms[key] ??= _Room();
    if (room.open) return;
    room.timer?.cancel();
    final uri = Uri.parse(
        '$chatUrlFor(key)?user=${Uri.encodeComponent(user)}');
    try {
      room.ws = WebSocketChannel.connect(uri);
      room.open = true;
      room.sub = room.ws!.stream.listen(
        (d) => _onRoomData(key, d),
        onDone: () => _roomClosed(key),
        onError: (_) => _roomClosed(key),
      );
      // flush sends queued while the handshake was in flight
      room.ws!.ready.then((_) {
        if (_rooms[key] != room) return; // torn down meanwhile
        for (final p in room.pending) {
          try {
            room.ws?.sink.add(p);
          } catch (_) {}
        }
        room.pending.clear();
      }).catchError((_) {});
    } catch (e) {
      debugPrint('🔌 room $key connect failed: $e');
      _roomClosed(key);
    }
  }

  void _roomClosed(String key) {
    final room = _rooms[key];
    if (room == null || _closed) return;
    room.open = false;
    _stateCtrl.add('disconnected');
    room.timer?.cancel();
    room.timer = Timer(const Duration(seconds: 2), () {
      _stateCtrl.add('reconnecting');
      _openRoom(key);
    });
  }

  void _onRoomData(String key, dynamic raw) {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(raw as String) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final type = m['type'] as String? ?? '';

    if (type == 'hello') {
      // doc-state replay — the DO replays last-seen *.state / *.updated
      final state = m['state'];
      if (state is Map) {
        state.forEach((t, payload) {
          if (payload is Map) {
            _dispatch(key, t as String, Map<String, dynamic>.from(payload));
          }
        });
      }
      return;
    }
    if (type == 'pong' || type == 'live' || type.isEmpty) return;
    if (type == 'viewers') {
      _dispatch(key, 'viewers.count', m);
      return;
    }
    // 'end' → stream.ended; 'join'/'leave'/everything else pass through
    _dispatch(key, type == 'end' ? 'stream.ended' : type, m);
  }

  void _dispatch(String roomKey, String type, Map<String, dynamic> data) {
    if (_isDocEvent(type)) (_lastEvent[roomKey] ??= {})[type] = data;
    // Snapshot — a handler may cancel its own binding mid-dispatch.
    for (final h
        in (_bindings[roomKey]?[type] ?? {}).values.toList(growable: false)) {
      h(data);
    }
  }

  // ── public API ────────────────────────────────────────────────────────

  /// Send an event into a channel's room. The room socket opens lazily;
  /// events sent while a room is still connecting are queued in Dart and
  /// flushed on connect (unlike [StreamInfraRoom.sendEvent] which drops).
  @override
  void sendEvent(String channel, String type,
      [Map<String, dynamic> data = const {}]) {
    final room = _rooms[channel] ??= _Room();
    final payload = jsonEncode({'type': type, ...data});
    if (room.open && room.ws != null) {
      try {
        room.ws!.sink.add(payload);
        return;
      } catch (_) {}
    }
    room.pending.add(payload);
    _openRoom(channel);
  }

  /// Bind a handler to an event on a channel's room. Returns a cancel
  /// function — removes the handler and closes the room socket once the
  /// channel has nothing bound to it (keeps short-lived `call.{id}` /
  /// `pk.{id}` rooms from leaking one WebSocket each).
  ///
  /// For doc-style events (*.state / *.updated) a late binder immediately
  /// receives the last cached payload.
  @override
  VoidCallback bindEvent(String channel, String type,
      void Function(Map<String, dynamic> data) handler) {
    final map = (_bindings[channel] ??= {})[type] ??= {};
    final id = _nextBindId++;
    map[id] = handler;
    _openRoom(channel);

    final cached = _lastEvent[channel]?[type];
    if (cached != null && _isDocEvent(type)) {
      Future.microtask(() => handler(cached));
    }

    return () {
      map.remove(id);
      if (map.isEmpty) _bindings[channel]?.remove(type);
      if ((_bindings[channel]?.isEmpty ?? true)) {
        _bindings.remove(channel);
        _lastEvent.remove(channel);
        final room = _rooms.remove(channel);
        room?.timer?.cancel();
        room?.sub?.cancel();
        try {
          room?.ws?.sink.close();
        } catch (_) {}
      }
    };
  }

  /// Unbind every handler on a channel and close its room socket.
  void leaveChannel(String channel) {
    _bindings.remove(channel);
    _lastEvent.remove(channel);
    final room = _rooms.remove(channel);
    room?.timer?.cancel();
    room?.sub?.cancel();
    try {
      room?.ws?.sink.close();
    } catch (_) {}
  }

  Future<void> dispose() async {
    _closed = true;
    _bindings.clear();
    _lastEvent.clear();
    for (final room in _rooms.values) {
      room.timer?.cancel();
      room.sub?.cancel();
      try {
        room.ws?.sink.close();
      } catch (_) {}
    }
    _rooms.clear();
    await _stateCtrl.close();
  }

  static bool _isDocEvent(String event) =>
      event.endsWith('.state') || event.endsWith('.updated');
}

/// One WebSocket per room; channels multiplex over it. Messages queued
/// before the socket opens flush on connect.
class _Room {
  WebSocketChannel? ws;
  StreamSubscription? sub;
  bool open = false;
  Timer? timer;
  final List<String> pending = [];
}
