import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/local_relay.dart';
import 'package:linkindrop/core/models.dart';
import 'package:linkindrop/core/node.dart';
import 'package:linkindrop/core/quick_bridge.dart';
import 'package:linkindrop/core/relay_transport.dart';

void main() {
  test('only a Cloudflare quick tunnel hostname is accepted', () {
    expect(
      QuickBridge.readDomain('INF | https://fresh-calm.trycloudflare.com  |'),
      'fresh-calm.trycloudflare.com',
    );
    expect(QuickBridge.readDomain('https://fresh.trycloudflare.com.example.org'), isNull);
    expect(QuickBridge.readDomain('https://trycloudflare.com/'), isNull);
    expect(QuickBridge.readDomain('http://localhost:8000'), isNull);
  });

  if (Platform.isLinux) {
    test('desktop launch isolates configuration and closes the local port', () async {
      final root = await Directory.systemTemp.createTemp('lid-launcher-');
      final script = await File('${root.path}/helper').writeAsString(r'''#!/bin/sh
printf "%s" "$HOME" > "$0.home"
echo "https://demo.trycloudflare.com"
echo "Registered tunnel connection" >&2
exec cat
''');
      expect((await Process.run('chmod', ['700', script.path])).exitCode, 0);
      final bridge = QuickBridge(binary: script.path, onExit: () => fail('Unexpected exit'));
      addTearDown(() async {
        await bridge.close();
        await root.delete(recursive: true);
      });
      final public = Uri.parse(await bridge.start());
      final local = Uri.parse(bridge.localUrl);
      final profile = Directory(await File('${script.path}.home').readAsString());
      expect(profile.path, isNot(Platform.environment['HOME']));
      expect(await profile.exists(), isTrue);
      expect(public.host, 'demo.trycloudflare.com');
      expect(public.path, local.path);
      expect(local.pathSegments.single, matches(relayRoomPattern));
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client.getUrl(local.replace(scheme: 'http', path: '/'));
      final response = await request.close();
      expect(response.statusCode, 404);
      await response.drain<void>();
      await bridge.close();
      expect(await profile.exists(), isFalse);
      await expectLater(Socket.connect(local.host, local.port), throwsA(isA<SocketException>()));
    });
  }

  test('a proxy can forward chunked control requests without a content length', () async {
    final relay = LocalRelay();
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await relay.close();
    });
    await relay.start();
    final url = 'ws://127.0.0.1:${relay.port}/${relay.key}';
    final uri = relayEndpoint(url, 'host', randomToken()).replace(scheme: 'http');
    final session = randomToken();
    Future<(int, String)> post(String action, {List<int>? body, int sequence = 0}) async {
      final request = await client.postUrl(uri);
      request.headers.set('X-LinkInDrop-Session', session);
      request.headers.set('X-LinkInDrop-Action', action);
      request.headers.set('X-LinkInDrop-Sequence', sequence);
      request.headers.chunkedTransferEncoding = true;
      if (body != null) request.add(body);
      final result = await request.close();
      return (result.statusCode, await result.transform(utf8.decoder).join());
    }

    expect((await post('open', body: [1])).$1, 400);
    expect((await post('open')).$1, 204);
    expect((await post('open')).$1, 204);
    expect(relay.connections, 1);
    expect(await post('read'), (200, '{"type":"routes"}'));
    expect(await post('read'), (200, '{"type":"routes"}'));
    expect((await post('write', body: [0], sequence: 4)).$1, 409);
    expect((await post('close')).$1, 204);
    expect((await post('read')).$1, 410);
  });

  test(
    'a temporary bridge tolerates lost read and write acknowledgements',
    () async {
      final relay = LocalRelay();
      await relay.start();
      final port = relay.port;
      final origin = 'ws://127.0.0.1:$port/${relay.key}';
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = HttpClient();
      final faults = {'read', 'write'};
      proxy.listen((request) async {
        final response = request.response;
        try {
          final uri = request.uri.replace(scheme: 'http', host: '127.0.0.1', port: port);
          final forward = await client.postUrl(uri);
          for (final name in ['X-LinkInDrop-Session', 'X-LinkInDrop-Action', 'X-LinkInDrop-Sequence']) {
            forward.headers.set(name, request.headers.value(name)!);
          }
          forward.headers.contentType = request.headers.contentType;
          await forward.addStream(request);
          final result = await forward.close();
          final action = request.headers.value('X-LinkInDrop-Action')!;
          if (uri.pathSegments.last == 'join' &&
              (action != 'read' || result.statusCode == 200) &&
              faults.remove(action)) {
            await result.drain<void>();
            response.statusCode = HttpStatus.badGateway;
          } else {
            response.statusCode = result.statusCode;
            response.headers.set('X-LinkInDrop-Bridge', result.headers.value('X-LinkInDrop-Bridge')!);
            response.headers.contentType = result.headers.contentType;
            await response.addStream(result);
          }
        } on IOException {
          response.statusCode = HttpStatus.badGateway;
        } finally {
          await response.close();
        }
      });
      try {
        await exerciseBridge(() async => ('ws://127.0.0.1:${proxy.port}/${relay.key}', origin), relay.close);
        expect(faults, isEmpty);
      } finally {
        await proxy.close(force: true);
        client.close(force: true);
        await relay.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  if (Platform.environment['LINKINDROP_TEST_QUICK_BRIDGE'] != '1') return;
  test('temporary public bridge carries pinned TLS in both directions', () async {
    final bridge = QuickBridge(onExit: () => fail('Temporary bridge exited unexpectedly'));
    await exerciseBridge(() async => (await bridge.start(), bridge.localUrl), bridge.close);
  }, timeout: const Timeout(Duration(minutes: 3)));
}

Future<void> exerciseBridge(Future<(String, String)> Function() start, Future<void> Function() stop) async {
  final root = await Directory.systemTemp.createTemp('lid-public-test-');
  final messages = <String>[];
  BridgeNode make(String name) => BridgeNode(
    directory: Directory('${root.path}/$name'),
    name: name,
    preferredPort: 0,
    discoveryEnabled: false,
    onPairRequest: (other) async => other == 'test-client',
    onClipboard: (payload) async => messages.add(payload.text),
    onActivity: (_) {},
    onChanged: () {},
  );
  final source = make('test-source');
  final client = make('test-client');
  try {
    await source.start();
    await client.start();
    final bytes = Uint8List.fromList(List.generate(256 * 1024, (index) => index % 251));
    final file = await File('${root.path}/sample.bin').writeAsBytes(bytes);
    final (url, localUrl) = await start();
    await source.configureRelay(url, localUrl: localUrl);
    final deadline = DateTime.now().add(const Duration(seconds: 40));
    while (source.relayHost?.online != true && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    expect(
      source.relayHost?.online,
      isTrue,
      reason: '${source.relayHost?.failure} ${source.relayHost?.statusCode}',
    );
    final invite = source.invite('127.0.0.1');
    await client.pair(
      PairInvite(
        id: invite.id,
        name: invite.name,
        host: '127.0.0.1',
        port: 1,
        fingerprint: invite.fingerprint,
        secret: invite.secret,
        expiresAt: invite.expiresAt,
        relayUrl: invite.relayUrl,
        relayRoom: invite.relayRoom,
      ),
    );
    final peer = client.peers.values.single;
    final other = source.peers.values.single;
    for (final endpoint in [peer, other]) {
      endpoint.host = '127.0.0.1';
      endpoint.port = 1;
      endpoint.additionalHosts = [];
    }
    await client.sendFile(peer, file.path);
    expect(peer.activeRelay, isTrue);
    final received = await source.inbox.list().where((item) => item is File).cast<File>().single;
    expect(await received.readAsBytes(), bytes);
    await source.sendClipboard(
      ClipboardPayload(
        id: randomToken(16),
        type: 'text',
        data: Uint8List.fromList(utf8.encode('test ack')),
        createdAt: DateTime.now(),
      ),
    );
    expect(other.activeRelay, isTrue);
    expect(messages, ['test ack']);
  } finally {
    await stop();
    await client.stop();
    await source.stop();
    await root.delete(recursive: true);
  }
}
