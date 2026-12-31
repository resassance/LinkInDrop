import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

const _sessionHeader = 'X-LinkInDrop-Session';
const _actionHeader = 'X-LinkInDrop-Action';
const _sequenceHeader = 'X-LinkInDrop-Sequence';
const _versionHeader = 'X-LinkInDrop-Bridge';
const _frameSize = 65536;

class BridgeChannel {
  BridgeChannel(this.frames, this.write, this.send, this.close);

  final Stream<dynamic> frames;
  final Future<void> Function(Stream<List<int>>) write;
  final Future<void> Function(String) send;
  final Future<void> Function() close;

  static Future<BridgeChannel> connect(Uri uri) async {
    if (uri.pathSegments.length == 2) return _HttpChannel(uri).open();
    final socket = await WebSocket.connect(
      uri.toString(),
      compression: CompressionOptions.compressionOff,
    ).timeout(const Duration(seconds: 12));
    socket.pingInterval = const Duration(seconds: 20);
    return BridgeChannel(
      socket,
      (stream) async {
        await socket.addStream(stream);
      },
      (message) async => socket.add(message),
      () async {
        await socket.close();
      },
    );
  }
}

class _HttpChannel {
  _HttpChannel(Uri uri) : endpoint = uri.replace(scheme: uri.scheme == 'wss' ? 'https' : 'http');
  final Uri endpoint;
  static final _pool = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 15);
  final String _id = _sessionId();
  Future<void> _control = Future.value();
  int _sent = 0;
  bool _closed = false;

  static String _sessionId() {
    final random = Random.secure();
    return base64Url.encode(List.generate(32, (_) => random.nextInt(256))).replaceAll('=', '');
  }

  Future<BridgeChannel> open() async {
    await _request('open', 0);
    return BridgeChannel(
      _frames(),
      (stream) async {
        await for (final bytes in stream) {
          await _request('write', _sent++, data: bytes);
        }
      },
      (message) => _control = _control.then((_) async {
        await _request('write', _sent++, data: utf8.encode(message), text: true);
      }),
      close,
    );
  }

  Future<Object?> _request(String action, int sequence, {List<int>? data, bool text = false}) async {
    for (var attempt = 0; ; attempt++) {
      if (_closed && action != 'close') throw const SocketException('Bridge closed');
      try {
        final request = await _pool.postUrl(endpoint);
        request.followRedirects = false;
        request.headers.set(_sessionHeader, _id);
        request.headers.set(_actionHeader, action);
        request.headers.set(_sequenceHeader, sequence);
        request.headers.contentType = text ? ContentType.text : ContentType.binary;
        request.contentLength = data?.length ?? 0;
        if (data != null) request.add(data);
        final response = await request.close().timeout(const Duration(seconds: 15));
        if ((response.statusCode != 200 && response.statusCode != 204) ||
            response.headers.value(_versionHeader) != '1') {
          await response.listen(null).cancel();
          throw WebSocketException('Bridge request rejected', response.statusCode);
        }
        final bytes = await _readFrame(response.timeout(const Duration(seconds: 10)));
        if (response.statusCode == 204) return null;
        return response.headers.contentType?.mimeType == 'text/plain' ? utf8.decode(bytes) : bytes;
      } catch (error) {
        if (_closed) return null;
        if (error is! IOException && error is! TimeoutException) rethrow;
        if (error is HandshakeException && error.toString().contains('CERTIFICATE_VERIFY_FAILED')) rethrow;
        if (error is WebSocketException && (error.httpStatusCode ?? 0) < 500) rethrow;
        if (attempt >= (endpoint.scheme == 'https' ? 4 : 2)) {
          if (error is WebSocketException) rethrow;
          throw const SocketException('Bridge connection interrupted');
        }
        await Future<void>.delayed(Duration(milliseconds: 300 * (attempt + 1)));
      }
    }
  }

  Stream<dynamic> _frames() async* {
    var received = 0;
    while (!_closed) {
      final frame = await _request('read', received);
      if (frame != null) {
        received++;
        yield frame;
      }
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _request('close', 0).timeout(const Duration(seconds: 1));
    } catch (_) {}
  }
}

Future<Uint8List> _readFrame(Stream<List<int>> source) async {
  final output = BytesBuilder(copy: false);
  await for (final bytes in source) {
    if (output.length + bytes.length > _frameSize) throw const FormatException('Oversized frame');
    output.add(bytes);
  }
  return output.takeBytes();
}

class BridgeSessions {
  final _active = <String, _Session>{};
  bool _closed = false;

  Future<void> handle(HttpRequest request, Uri local) async {
    final response = request.response;
    response.headers.set(_versionHeader, '1');
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.statusCode = HttpStatus.noContent;
    try {
      final id = request.headers.value(_sessionHeader) ?? '';
      final action = request.headers.value(_actionHeader);
      final sequence = int.tryParse(request.headers.value(_sequenceHeader) ?? '');
      if (_closed ||
          !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id) ||
          sequence == null ||
          sequence < 0 ||
          request.contentLength > _frameSize) {
        response.statusCode = 400;
        return;
      }
      final payload = await _readFrame(request.timeout(const Duration(seconds: 10)));
      if (action != 'write' && payload.isNotEmpty) {
        response.statusCode = 400;
        return;
      }
      final session = _active[id];
      if (action == 'open' && session == null) {
        if (_active.length >= 48) {
          response.statusCode = 429;
          return;
        }
        final ws = await WebSocket.connect(
          local.toString(),
          compression: CompressionOptions.compressionOff,
        ).timeout(const Duration(seconds: 4));
        if (_closed || _active.containsKey(id) || _active.length >= 48) {
          await ws.close();
          response.statusCode = 409;
          return;
        }
        _active[id] = _Session(ws)..touch(() => _remove(id));
        return;
      }
      if (session == null || session.socket.readyState != WebSocket.open) {
        response.statusCode = 410;
        return;
      }
      session.touch(() => _remove(id));
      switch (action) {
        case 'open':
          return;
        case 'read':
          final frame = await session.read(sequence);
          if (frame == null) return;
          final text = frame is String;
          final bytes = text ? utf8.encode(frame) : frame as List<int>;
          response.statusCode = HttpStatus.ok;
          response.headers.contentType = text ? ContentType.text : ContentType.binary;
          response.contentLength = bytes.length;
          response.add(bytes);
        case 'write':
          if (sequence == session.nextWrite) {
            session.socket.add(
              request.headers.contentType?.mimeType == 'text/plain' ? utf8.decode(payload) : payload,
            );
            session.nextWrite++;
          } else if (sequence != session.nextWrite - 1) {
            response.statusCode = 409;
          }
        case 'close':
          _remove(id);
        default:
          response.statusCode = 400;
      }
    } on WebSocketException catch (error) {
      response.statusCode = error.httpStatusCode ?? 502;
    } on StateError {
      response.statusCode = 409;
    } on SocketException {
      response.statusCode = 410;
    } catch (_) {
      response.statusCode = 400;
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  void _remove(String id) {
    final session = _active.remove(id);
    if (session != null) unawaited(session.close());
  }

  Future<void> close() async {
    _closed = true;
    final sessions = _active.values.toList();
    _active.clear();
    await Future.wait(sessions.map((session) => session.close()));
  }
}

class _Session {
  _Session(this.socket) : _stream = StreamIterator(socket);
  final WebSocket socket;
  final StreamIterator<dynamic> _stream;
  Timer? _expiry;
  int nextWrite = 0;
  int _nextRead = 0;
  Future<bool>? _pending;
  bool _reading = false;

  void touch(void Function() expire) {
    _expiry?.cancel();
    _expiry = Timer(const Duration(seconds: 35), expire);
  }

  Future<Object?> read(int sequence) async {
    if (_reading) throw StateError('Concurrent read');
    if (sequence == _nextRead - 1 && _pending == null) return _stream.current;
    if (sequence != _nextRead) throw StateError('Invalid sequence');
    _reading = true;
    try {
      final pending = _pending ??= _stream.moveNext();
      final ready = await pending
          .then<bool?>((value) => value)
          .timeout(const Duration(seconds: 8), onTimeout: () => null);
      if (ready == null) return null;
      if (!ready) throw const SocketException('Bridge closed');
      _pending = null;
      _nextRead++;
      return _stream.current;
    } finally {
      _reading = false;
    }
  }

  Future<void> close() async {
    _expiry?.cancel();
    try {
      await _stream.cancel();
    } catch (_) {}
    try {
      await socket.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
  }
}
