import '../l10n/messages.dart';
import 'bridge_channel.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

final relayRoomPattern = RegExp(r'^[A-Za-z0-9_-]{43}$');

String normalizeRelayUrl(String input) {
  var address = input.trim();
  if (address.isEmpty) return '';
  if (!address.contains('://')) address = 'wss://$address';
  address = address.replaceFirst(RegExp(r'^https://', caseSensitive: false), 'wss://');
  if (!validRelayUrl(address)) {
    throw FormatException(localizeMessage("Нужен адрес wss:// сервера ретрансляции"));
  }
  return Uri.parse(address).toString().replaceFirst(RegExp(r'/$'), '');
}

bool validRelayUrl(String value) {
  if (value.length > 400 || RegExp(r'[\s\\@%]').hasMatch(value)) return false;
  if (RegExp(r':0+(?:/|$)').hasMatch(value)) return false;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
      (uri.hasPort && (uri.port < 1 || uri.port > 65535)) ||
      !RegExp(r'^(\[[a-fA-F0-9:]+\]|[a-zA-Z0-9.-]+)(:\d+)?(/[a-zA-Z0-9_-]{43})?/?$')
        .hasMatch(value.split('://').last) ||
      (uri.path.isNotEmpty && uri.path != '/' && !RegExp(r'^/[A-Za-z0-9_-]{43}/?$').hasMatch(uri.path))) {
    return false;
  }
  return uri.scheme == 'wss' || (uri.scheme == 'ws' && ['127.0.0.1', 'localhost', '::1'].contains(uri.host));
}

bool sameRelay(String? left, String? right) {
  if (left == null || right == null || !validRelayUrl(left) || !validRelayUrl(right)) return false;
  Uri endpoint(String value) {
    final uri = Uri.parse(normalizeRelayUrl(value));
    return uri.hasPort ? uri : uri.replace(port: uri.scheme == 'wss' ? 443 : 80);
  }
  return endpoint(left) == endpoint(right);
}

Uri relayEndpoint(String url, String role, String room, {String? id}) {
  if (!validRelayUrl(url) || !relayRoomPattern.hasMatch(room)) {
    throw FormatException(localizeMessage("Нужен адрес wss:// сервера ретрансляции"));
  }
  return Uri.parse('${normalizeRelayUrl(url)}/$role').replace(queryParameters: {
    'room': room, if (id != null) 'id': id, if (role == 'host') 'routes': '1',
  });
}

Future<void> bridgeSocket(BridgeChannel ws, Socket socket) async {
  var closed = false;
  Future<void> close() async {
    if (closed) return;
    closed = true;
    socket.destroy();
    try { await ws.close(); } catch (_) {}
  }
  Stream<List<int>> frames() async* {
    await for (final frame in ws.frames) {
      if (frame is! List<int> || frame.length > 1024 * 1024) throw const FormatException('Invalid tunnel data');
      yield frame;
    }
  }
  await Future.wait([
    () async { try { await ws.write(() async* {
      await for (final chunk in socket) {
        for (var offset = 0; offset < chunk.length; offset += 65536) {
          yield chunk.sublist(offset, offset + 65536 < chunk.length ? offset + 65536 : chunk.length);
        }
      }
    }()); } catch (_) {} finally { await close(); } }(),
    () async { try { await socket.addStream(frames()); } catch (_) {} finally { await close(); } }(),
  ]);
  try { await ws.close(); } catch (_) {}
}

class RelayUnavailable extends SocketException {
  RelayUnavailable(this.status) : super(status == null ? 'Bridge unavailable' : 'Bridge HTTP $status');
  final int? status;
}

class RelayDialer {
  RelayDialer(this.url, this.room, {required this.acceptCertificate});
  final String url;
  final String room;
  final bool Function(X509Certificate) acceptCertificate;
  final Set<Socket> _sockets = {};
  final Set<BridgeChannel> _websockets = {};
  bool _closed = false;

  Future<ConnectionTask<Socket>> connect(Uri uri, String? proxyHost, int? proxyPort) async {
    return ConnectionTask.fromSocket(_connect(), close);
  }

  Future<Socket> _connect() async {
    if (_closed) throw const SocketException('Tunnel closed');
    final BridgeChannel ws;
    try {
      ws = await BridgeChannel.connect(relayEndpoint(url, 'join', room));
    } on WebSocketException catch (error) {
      throw RelayUnavailable(error.httpStatusCode);
    } on HandshakeException {
      throw RelayUnavailable(null);
    }
    _websockets.add(ws);
    ServerSocket? listener;
    Socket? client;
    try {
      if (_closed) throw const SocketException('Tunnel closed');
      final loopback = InternetAddress.loopbackIPv4;
      listener = await ServerSocket.bind(loopback, 0);
      client = await Socket.connect(loopback, listener.port, timeout: const Duration(seconds: 2));
      final incoming = await listener.first.timeout(const Duration(seconds: 2));
      if (_closed || incoming.remotePort != client.port) {
        incoming.destroy();
        throw const SocketException('Tunnel closed');
      }
      _sockets.add(incoming);
      unawaited(bridgeSocket(ws, incoming).whenComplete(() {
        _sockets.remove(incoming);
        _websockets.remove(ws);
      }));
      return await SecureSocket.secure(client, context: SecurityContext(withTrustedRoots: false),
        onBadCertificate: acceptCertificate).timeout(const Duration(seconds: 18));
    } catch (_) {
      client?.destroy();
      _websockets.remove(ws);
      try { await ws.close(); } catch (_) {}
      rethrow;
    } finally {
      await listener?.close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final socket in _sockets.toList()) { socket.destroy(); }
    for (final ws in _websockets.toList()) {
      unawaited(() async { try { await ws.close(); } catch (_) {} }());
    }
    _sockets.clear(); _websockets.clear();
  }
}

class RelayHost {
  RelayHost({required this.url, required this.room, required this.localPort, required this.changed,
    required this.routes});
  final Iterable<String> Function() routes;
  final String url;
  final String room;
  final int localPort;
  final void Function() changed;
  bool online = false;
  bool _supportsRoutes = false;
  int _backoff = 1;
  int _accepting = 0;
  String? _sentRoutes;
  String? failure;
  int? statusCode;
  bool _closed = false;
  BridgeChannel? _control;
  Timer? _retry;
  final Set<BridgeChannel> _tunnels = {};
  final Set<Socket> _local = {};

  Future<void> start() async {
    if (_closed) return;
    try {
      final ws = await BridgeChannel.connect(relayEndpoint(url, 'host', room));
      if (_closed) { await ws.close(); return; }
      _control = ws;
      online = true;
      _backoff = 1;
      failure = null;
      statusCode = null;
      changed();
      ws.frames.listen((frame) {
        if (frame is! String || frame.length > 1024) { unawaited(ws.close()); return; }
        try {
          final data = jsonDecode(frame) as Map<String, dynamic>;
          if (data['type'] == 'routes') {
            _supportsRoutes = true;
            updateRoutes();
            return;
          }
          final id = data['id'];
          if (data['type'] == 'open' && id is String && RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(id) && _accepting < 16) {
            unawaited(_accept(id));
          }
        } catch (_) {}
      }, onDone: _reconnect, onError: (Object error) => _reconnect(error), cancelOnError: true);
    } catch (error) { _reconnect(error); }
  }

  void updateRoutes() {
    if (!_supportsRoutes || _closed || !online) return;
    final message = jsonEncode({'type': 'routes', 'rooms': routes().take(64).toList()});
    if (_sentRoutes == message) return;
    final channel = _control;
    if (channel == null) return;
    unawaited(channel.send(message).catchError((Object _) => channel.close()));
    _sentRoutes = message;
  }

  void _reconnect([Object? error]) {
    if (_closed) return;
    online = false;
    _supportsRoutes = false;
    _sentRoutes = null;
    unawaited(_control?.close());
    _control = null;
    failure = error is HandshakeException ? 'tls' : error is WebSocketException ? 'server' : 'network';
    statusCode = error is WebSocketException ? error.httpStatusCode : null;
    changed();
    _retry?.cancel();
    _retry = Timer(Duration(seconds: _backoff), () => unawaited(start()));
    if (_backoff < 30) _backoff = (_backoff * 2).clamp(1, 30);
  }

  Future<void> _accept(String id) async {
    _accepting++;
    BridgeChannel? ws;
    Socket? socket;
    try {
      ws = await BridgeChannel.connect(relayEndpoint(url, 'accept', room, id: id));
      if (_closed) return;
      socket = await Socket.connect(InternetAddress.loopbackIPv4, localPort, timeout: const Duration(seconds: 5));
      if (_closed) return;
      _tunnels.add(ws); _local.add(socket);
      await bridgeSocket(ws, socket);
    } catch (_) {} finally {
      _accepting--;
      if (ws != null) { _tunnels.remove(ws); try { await ws.close(); } catch (_) {} }
      if (socket != null) { _local.remove(socket); socket.destroy(); }
    }
  }

  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    online = false;
    for (final socket in _local.toList()) { socket.destroy(); }
    await Future.wait([if (_control != null) _control!, ..._tunnels].map((ws) async {
      try { await ws.close().timeout(const Duration(seconds: 1)); } catch (_) {}
    }));
    _tunnels.clear(); _local.clear();
  }
}
