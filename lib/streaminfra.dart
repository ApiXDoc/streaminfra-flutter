/// StreamInfra Flutter SDK — live video + chat client.
///
/// Video playback uses the channel's HTTP stream endpoint — feed it to
/// `media_kit` (recommended) or any player that accepts a live WebM stream.
/// Chat and presence use a lightweight WebSocket.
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
library streaminfra;

import 'dart:async';
import 'dart:convert';
import 'package:web_socket_channel/web_socket_channel.dart';

class ChatMessage {
  final String user;
  final String text;
  final int ts;
  ChatMessage({required this.user, required this.text, required this.ts});
}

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
  bool _closed = false;

  StreamInfraRoom({required this.streamUrl, required this.chatUrl});

  /// Incoming chat messages.
  Stream<ChatMessage> get messages => _messages.stream;

  /// Viewer count updates.
  Stream<int> get viewers => _viewers.stream;

  /// true/false when the stream goes live or ends.
  Stream<bool> get live => _live.stream;

  /// Recent chat history (fires once on connect).
  Stream<List<ChatMessage>> get history => _history.stream;

  /// Connect to chat + presence. Safe to call once; auto-reconnects.
  void connect() {
    if (_closed) return;
    _ws = WebSocketChannel.connect(Uri.parse(chatUrl));
    _sub = _ws!.stream.listen(
      _onData,
      onDone: _reconnect,
      onError: (_) => _reconnect(),
    );
  }

  void _onData(dynamic raw) {
    final m = jsonDecode(raw as String);
    switch (m['type']) {
      case 'hello':
        _live.add(m['live'] == true);
        _viewers.add(m['viewers'] ?? 0);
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
    }
  }

  void _reconnect() {
    if (_closed) return;
    Future.delayed(const Duration(seconds: 2), connect);
  }

  /// Send a chat message.
  void sendChat(String text, {String user = 'anon'}) {
    _ws?.sink.add(jsonEncode({'type': 'chat', 'user': user, 'text': text}));
  }

  Future<void> dispose() async {
    _closed = true;
    await _sub?.cancel();
    await _ws?.sink.close();
    await _messages.close();
    await _viewers.close();
    await _live.close();
    await _history.close();
  }
}
