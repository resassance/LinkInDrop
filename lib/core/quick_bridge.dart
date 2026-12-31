import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../l10n/messages.dart';
import 'local_relay.dart';

class QuickBridge {
  QuickBridge({required this.onExit, String? binary}) : _binary = binary ?? executable;

  final void Function() onExit;
  final String? _binary;
  final _server = LocalRelay();
  String get localUrl => 'ws://127.0.0.1:${_server.port}/${_server.key}';
  Process? _process;
  Directory? _profile;
  bool _closed = false;
  final _ready = Completer<String>();

  static String? get executable {
    final file = Platform.isWindows ? 'cloudflared.exe' : 'cloudflared';
    final dirs = [
      p.dirname(Platform.resolvedExecutable),
      ...?Platform.environment['PATH']?.split(Platform.isWindows ? ';' : ':'),
      if (Platform.isWindows) ...[
        for (final variable in ['ProgramFiles', 'ProgramFiles(x86)'])
          if (Platform.environment[variable] case final path?) p.join(path, 'cloudflared'),
      ],
    ];
    for (final dir in dirs) {
      if (!p.isAbsolute(dir)) continue;
      final candidate = File(p.join(dir, file));
      if (candidate.existsSync()) return candidate.path;
    }
    return null;
  }

  static String? readDomain(String line) =>
      RegExp(r'https://([a-z0-9-]+\.trycloudflare\.com)(?=[\s/|]|$)').firstMatch(line)?.group(1);

  Future<String> start() async {
    final binary = _binary;
    if (binary == null) {
      throw StateError(localizeMessage("Установите cloudflared и снова откройте LinkInDrop."));
    }
    try {
      await _server.start();
      final profile = await Directory.systemTemp.createTemp('linkindrop-tunnel-');
      _profile = profile;
      if (_closed) throw const SocketException('Bridge stopped');
      final process = await Process.start(
        binary,
        ['tunnel', '--no-autoupdate', '--protocol', 'http2', '--url', 'http://127.0.0.1:${_server.port}'],
        includeParentEnvironment: false,
        environment: {
          'HOME': profile.path,
          'USERPROFILE': profile.path,
          for (final key in ['PATH', 'SystemRoot', 'TEMP', 'TMP'])
            if (Platform.environment[key] case final value?) key: value,
        },
      );
      _process = process;
      if (_closed) {
        process.kill();
        throw const SocketException('Bridge stopped');
      }
      String? domain;
      var connected = false;
      void read(String line) {
        if (_ready.isCompleted || _closed) return;
        domain ??= readDomain(line);
        if (line.contains('Registered tunnel connection')) connected = true;
        if (domain != null && connected) _ready.complete('wss://$domain/${_server.key}');
      }

      for (final stream in [process.stdout, process.stderr]) {
        stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen(read, onError: (Object _) {});
      }
      unawaited(
        process.exitCode.then((_) async {
          if (_closed) return;
          if (!_ready.isCompleted) {
            _ready.completeError(
              StateError(
                localizeMessage(
                  "Не удалось запустить временный мост. Проверьте cloudflared и доступ в интернет.",
                ),
              ),
            );
          } else {
            onExit();
          }
          await close();
        }),
      );
      return await _ready.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw TimeoutException(
          localizeMessage("Не удалось запустить временный мост. Проверьте cloudflared и доступ в интернет."),
        ),
      );
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> close() async {
    _closed = true;
    final process = _process;
    _process = null;
    process?.kill();
    await _server.close();
    if (process != null) {
      await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    }
    final profile = _profile;
    _profile = null;
    if (profile != null) {
      try {
        await profile.delete(recursive: true);
      } on FileSystemException {
        return;
      }
    }
  }
}
