/// StreamInfra Flutter SDK — live video + chat client.
///
/// Video playback uses the channel's HTTP stream endpoint — feed it to
/// `media_kit` (recommended) or any player that accepts a live WebM stream.
/// Chat and presence use a lightweight WebSocket.
library;

import 'dart:async';
import 'dart:convert';
import 'package:web_socket_channel/web_socket_channel.dart';

class ChatMessage {
  final String user;
  final String text;
  final int ts;
  ChatMessage({required this.user, required this.text, required this.ts});
}

/// A presence entry from the realtime bus.
class RosterUser {
  final String id;
  final String user;
  RosterUser({required this.id, required this.user});
}

/// One live channel: stream URL + chat/presence socket.
///
/// ```dart
/// final room = StreamInfraRoom(
///   streamUrl: 'https://api.example.com/stream/TENANT/CHANNEL',
///   chatUrl:   'wss://api.example.com/chat/TENANT/CHANNEL',
/// );
/// player.open(Media(room.streamUrl));          // media_kit
/// room.messages.listen((m) => render(m));      // chat
/// room.sendChat('hello!', user: 'mike');
/// ```
class StreamInfraRoom {
  /// GET endpoint that returns the endless WebM live stream.
  /// Feed to media_kit: `player.open(Media(room.streamUrl))`.
  final String streamUrl;

  /// WSS endpoint for chat + presence.
  final String chatUrl;

  WebSocketChannel? _ws;
  StreamSubscription? _sub;
  final _messages = StreamController<ChatMessage>.broadcast();
  final _viewers = StreamController<int>.broadcast();
  final _live = StreamController<bool>.broadcast();
  final _history = StreamController<List<ChatMessage>>.broadcast();
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  bool _closed = false;
  String _user = 'anon';

  /// Your client id (set after connect).
  String? clientId;

  /// Current presence roster — updated by join/leave events.
  final List<RosterUser> users = [];

  StreamInfraRoom({required this.streamUrl, required this.chatUrl});

  /// Incoming chat messages.
  Stream<ChatMessage> get messages => _messages.stream;

  /// Viewer count updates.
  Stream<int> get viewers => _viewers.stream;

  /// true/false when the stream goes live or ends.
  Stream<bool> get live => _live.stream;

  /// Recent chat history (fires once on connect).
  Stream<List<ChatMessage>> get history => _history.stream;

  /// Generic realtime events: join, leave, dm, and any custom type your
  /// app sends via sendEvent (typing, gifts, game state…).
  Stream<Map<String, dynamic>> get events => _events.stream;

  /// Connect to chat + presence. Safe to call once; auto-reconnects.
  /// [user] is your display name — other clients see it in their roster.
  void connect({String user = 'anon'}) {
    _user = user;
    _open();
  }

  void _open() {
    if (_closed) return;
    final sep = chatUrl.contains('?') ? '&' : '?'; // private urls carry ?exp&sig
    _ws = WebSocketChannel.connect(
        Uri.parse('$chatUrl${sep}user=${Uri.encodeComponent(_user)}'));
    _sub = _ws!.stream.listen(
      _onData,
      onDone: _reconnect,
      onError: (_) => _reconnect(),
    );
  }

  void _onData(dynamic raw) {
    final m = jsonDecode(raw as String) as Map<String, dynamic>;
    switch (m['type']) {
      case 'hello':
        clientId = m['id'];
        _live.add(m['live'] == true);
        _viewers.add(m['viewers'] ?? 0);
        users.clear();
        for (final u in (m['users'] as List? ?? [])) {
          users.add(RosterUser(id: u['id'] ?? '', user: u['user'] ?? 'anon'));
        }
        _history.add((m['history'] as List? ?? [])
            .map((c) => ChatMessage(
                user: c['user'] ?? 'anon',
                text: c['text'] ?? '',
                ts: c['ts'] ?? 0))
            .toList());
      case 'chat':
        _messages.add(ChatMessage(
            user: m['user'] ?? 'anon', text: m['text'] ?? '', ts: m['ts'] ?? 0));
      case 'viewers':
        _viewers.add(m['n'] ?? 0);
      case 'live':
        _live.add(true);
      case 'end':
        _live.add(false);
      case 'join':
        users.add(RosterUser(id: m['id'] ?? '', user: m['user'] ?? 'anon'));
        _events.add(m);
      case 'leave':
        users.removeWhere((u) => u.id == m['id']);
        _events.add(m);
      default:
        // dm + every custom event type fans out here
        _events.add(m);
    }
  }

  void _reconnect() {
    if (_closed) return;
    Future.delayed(const Duration(seconds: 2), _open);
  }

  /// Send a chat message.
  void sendChat(String text, {String user = 'anon'}) {
    _ws?.sink.add(jsonEncode({'type': 'chat', 'user': user, 'text': text}));
  }

  /// Broadcast a custom event — everyone receives it on [events] with
  /// `from` (your clientId) + `ts` added. Any type ≤32 chars.
  void sendEvent(String type, [Map<String, dynamic> data = const {}]) {
    _ws?.sink.add(jsonEncode({'type': type, ...data}));
  }

  /// Private message to one client id (see [users] roster).
  void sendDM(String to, [Map<String, dynamic> data = const {}]) =>
      sendEvent('dm', {'to': to, ...data});

  Future<void> dispose() async {
    _closed = true;
    await _sub?.cancel();
    await _ws?.sink.close();
    await _messages.close();
    await _viewers.close();
    await _live.close();
    await _history.close();
    await _events.close();
  }
}
