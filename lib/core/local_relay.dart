import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'bridge_channel.dart';
import 'models.dart';
import 'relay_transport.dart';

class LocalRelay {
  final key = randomToken();
  final _sessions = BridgeSessions();
  final _hosts = <String, WebSocket>{};
  final _routes = <String, String>{};
  final _pending = <String, _Pending>{};
  final _sockets = <WebSocket>{};
  HttpServer? _server;
  int get port => _server!.port;
  int get connections => _sockets.length;
  int get pending => _pending.length;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.idleTimeout = const Duration(seconds: 10);
    _server!.listen((request) => unawaited(_handle(request)), onError: (Object _) {});
  }

  Future<void> _handle(HttpRequest request) async {
    void reject(int status) {
      request.response.statusCode = status;
      unawaited(request.response.close());
    }

    try {
      final parts = request.uri.pathSegments;
      final query = request.uri.queryParameters;
      final room = query['room'] ?? '';
      if (parts.length != 2 ||
          !secureEquals(parts.first, key) ||
          !relayRoomPattern.hasMatch(room) ||
          !{'host', 'join', 'accept'}.contains(parts.last)) {
        reject(404);
        return;
      }
      if (request.method == 'POST') {
        final endpoint = Uri(
          scheme: 'ws',
          host: '127.0.0.1',
          port: port,
          pathSegments: parts,
          queryParameters: query,
        );
        await _sessions.handle(request, endpoint);
        return;
      }
      if (!WebSocketTransformer.isUpgradeRequest(request)) {
        reject(400);
        return;
      }
      if (_sockets.length >= 48) {
        reject(429);
        return;
      }
      Future<WebSocket> upgrade() async {
        final socket = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        if (_server == null || _sockets.length >= 48) {
          await socket.close();
          throw const SocketException('Bridge closed');
        }
        _sockets.add(socket);
        socket.pingInterval = const Duration(seconds: 20);
        return socket;
      }

      switch (parts.last) {
        case 'host':
          bool busy() => _hosts.length >= 8 || _hosts.containsKey(room) || _routes.containsKey(room);
          if (busy()) {
            reject(409);
            return;
          }
          final host = await upgrade();
          if (busy()) {
            _sockets.remove(host);
            await host.close(1008);
            return;
          }
          _hosts[room] = host;
          void unregister() {
            _hosts.remove(room);
            _sockets.remove(host);
            _routes.removeWhere((_, value) => value == room);
            for (final entry in _pending.entries.where((e) => e.value.room == room).toList()) {
              _expire(entry.key);
            }
          }
          if (query['routes'] == '1') host.add('{"type":"routes"}');
          host.listen(
            (frame) {
              try {
                if (frame is! String || frame.length > 4096) throw const FormatException();
                final message = jsonDecode(frame) as Map<String, dynamic>;
                final rooms = message['rooms'] as List;
                if (message['type'] != 'routes' ||
                    rooms.length > 64 ||
                    !rooms.every((r) => r is String && relayRoomPattern.hasMatch(r))) {
                  throw const FormatException();
                }
                _routes.removeWhere((_, value) => value == room);
                for (final alias in rooms.cast<String>()) {
                  if (!_hosts.containsKey(alias)) _routes.putIfAbsent(alias, () => room);
                }
              } catch (_) {
                unawaited(host.close(1008));
              }
            },
            onDone: unregister,
            onError: (Object _) => unregister(),
            cancelOnError: true,
          );
        case 'join':
          final target = _routes[room] ?? room;
          final host = _hosts[target];
          if (host == null || host.readyState != WebSocket.open) {
            reject(503);
            return;
          }
          if (_pending.length >= 16) {
            reject(429);
            return;
          }
          final client = await upgrade();
          final id = randomToken(24);
          _pending[id] = _Pending(target, client, Timer(const Duration(seconds: 15), () => _expire(id)));
          host.add(jsonEncode({'type': 'open', 'id': id}));
        case 'accept':
          final id = query['id'];
          final other = _pending[id];
          if (other == null || other.room != room) {
            reject(404);
            return;
          }
          final socket = await upgrade();
          if (_pending.remove(id) != other) {
            _sockets.remove(socket);
            await socket.close();
            return;
          }
          other.timer.cancel();
          _bridge(other.socket, socket);
        default:
          reject(404);
      }
    } catch (_) {
      try {
        reject(500);
      } catch (_) {}
    }
  }

  void _expire(String id) {
    final item = _pending.remove(id);
    if (item == null) return;
    item.timer.cancel();
    _sockets.remove(item.socket);
    unawaited(item.socket.close(1001));
  }

  void _bridge(WebSocket first, WebSocket second) {
    Future<void> forward(WebSocket from, WebSocket to) async {
      try {
        await to.addStream(
          from.map((frame) {
            if (frame is! List<int> || frame.length > 1024 * 1024) {
              throw const FormatException('Invalid tunnel frame');
            }
            return frame;
          }),
        );
      } catch (_) {
      } finally {
        if (_sockets.remove(from)) {
          _sockets.remove(to);
          await _closeSockets([from, to]);
        }
      }
    }

    unawaited(forward(first, second));
    unawaited(forward(second, first));
  }

  Future<void> _closeSockets(List<WebSocket> sockets) => Future.wait(
    sockets.map((socket) async {
      try {
        await socket.close().timeout(const Duration(seconds: 1));
      } catch (_) {}
    }),
  );

  Future<void> close() async {
    final server = _server;
    _server = null;
    for (final item in _pending.values) {
      item.timer.cancel();
    }
    _pending.clear();
    _hosts.clear();
    _routes.clear();
    final sockets = _sockets.toList();
    _sockets.clear();
    await _sessions.close();
    await server?.close(force: true);
    await _closeSockets(sockets);
  }
}

class _Pending {
  _Pending(this.room, this.socket, this.timer);
  final String room;
  final WebSocket socket;
  final Timer timer;
}
