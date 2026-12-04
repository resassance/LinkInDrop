import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/models.dart';
import 'package:linkindrop/core/connection_error.dart';
import 'package:linkindrop/core/node.dart';
import 'package:linkindrop/core/shared_folders.dart';

import 'support/relay_server.dart';

void main() {
  late String url;

  setUp(() async {
    if (await File('relay_server/node_modules/ws/package.json').exists()) {
      final process = await Process.start('node', ['relay_server/server.mjs'],
        environment: {'PORT': '0'});
      addTearDown(() async {
        process.kill();
        await process.exitCode;
      });
      final line = await process.stdout.transform(utf8.decoder)
        .transform(const LineSplitter()).first;
      url = 'ws://127.0.0.1:${int.parse(line.split(' ').last)}';
    } else {
      final fixture = RelayServer();
      addTearDown(fixture.close);
      await fixture.start(port: 0);
      url = 'ws://127.0.0.1:${fixture.port}';
    }
  });

  test('pinned TLS pairing and clipboard travel through the internet relay', () async {
    final root = await Directory.systemTemp.createTemp('linkindrop-relay-');
    final received = <ClipboardPayload>[];
    final activities = <Activity>[];
    BridgeNode make(String name) => BridgeNode(directory: Directory('${root.path}/$name'),
      name: name, preferredPort: 0, discoveryEnabled: false, onPairRequest: (_) async => true,
      onClipboard: (payload) async => received.add(payload), onActivity: activities.add, onChanged: () {});
    final source = make('source'); final client = make('client');
    try {
      await source.start(); await client.start();
      await source.configureRelay(url); await client.configureRelay(url);
      final original = source.invite('127.0.0.1');
      final invite = PairInvite(id: original.id, name: original.name, host: '127.0.0.1', port: 1,
        fingerprint: original.fingerprint, secret: original.secret, expiresAt: original.expiresAt,
        relayUrl: original.relayUrl, relayRoom: original.relayRoom);
      expect(PairInvite.parse(invite.encode()).relayUrl, url);
      await client.pair(invite);
      final peer = client.peers.values.single;
      peer.host = '127.0.0.1'; peer.port = 1; peer.additionalHosts = [];
      await client.sendClipboard(ClipboardPayload(id: randomToken(16), type: 'text',
        data: Uint8List.fromList(utf8.encode('relayed')), createdAt: DateTime.now()));
      expect(peer.activeRelay, isTrue);
      expect(received.single.text, 'relayed');
      final bytes = Uint8List.fromList(List.generate(5 * 1024 * 1024, (i) => i % 251));
      final file = await File('${root.path}/relayed.bin').writeAsBytes(bytes);
      await source.sharedFiles.add(file.path);
      source.fileSharingEnabled = true;
      final entry = (await client.listFiles(peer)).single;
      await client.downloadFile(peer, entry);
      expect(await File(activities.singleWhere((a) => a.path != null).path!).readAsBytes(), bytes);
      final bad = PairInvite(id: invite.id, name: invite.name, host: invite.host, port: invite.port,
        fingerprint: '0' * 64, secret: invite.secret, expiresAt: invite.expiresAt,
        relayUrl: invite.relayUrl, relayRoom: invite.relayRoom);
      await expectLater(client.probeInvite(bad), throwsA(isA<ConnectionFailure>()
        .having((e) => e.kind, 'kind', ConnectionFailureKind.certificate)));
    } finally {
      await client.stop(); await source.stop();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('LAN-paired devices exchange relay routes and upload in both directions', () async {
    final root = await Directory.systemTemp.createTemp('linkindrop-relay-upgrade-');
    BridgeNode make(String name) => BridgeNode(
      directory: Directory('${root.path}/$name'), name: name, preferredPort: 0,
      discoveryEnabled: false, onPairRequest: (_) async => true,
      onClipboard: (_) async {}, onActivity: (_) {}, onChanged: () {},
    );
    final source = make('source');
    final client = make('client');
    addTearDown(() async {
      await client.stop();
      await source.stop();
      await root.delete(recursive: true);
    });

    await source.start();
    await client.start();
    await client.pair(source.invite('127.0.0.1'));
    final sourcePeer = client.peers.values.single;
    final clientPeer = source.peers.values.single;
    expect(sourcePeer.relayUrl, isNull);
    expect(clientPeer.relayUrl, isNull);
    await source.configureRelay(url);
    source.fileSharingEnabled = true;
    await client.listFiles(sourcePeer);
    expect(sourcePeer.relayUrl, isNull);

    await client.configureRelay('$url/');
    expect(source.relayHost!.online, isTrue);
    expect(client.relayHost!.online, isTrue);
    await client.listFiles(sourcePeer);

    expect(sourcePeer.relayUrl, url);
    expect(clientPeer.relayUrl, '$url/');
    final saved = jsonDecode(await File('${client.directory.path}/peers.json')
      .readAsString()) as List<dynamic>;
    expect(saved.single['relayRoom'], source.relayRoom);

    for (final peer in [sourcePeer, clientPeer]) {
      peer.host = '127.0.0.1';
      peer.port = 1;
      peer.additionalHosts = [];
    }
    final bytes = Uint8List.fromList(List.generate(5 * 1024 * 1024, (i) => i % 251));
    final file = await File('${root.path}/queued.bin').writeAsBytes(bytes);
    Future<SharedRead> open(int offset, int? length) async => SharedRead(
      bytes.length, file.openRead(offset, length == null ? null : offset + length),
      () async {},
    );
    await client.uploadSource(sourcePeer, randomToken(16), 'queued.bin', open);
    expect(sourcePeer.activeRelay, isTrue);
    expect(await File('${source.inbox.path}/queued.bin').readAsBytes(), bytes);
    await source.uploadSource(clientPeer, randomToken(16), 'queued.bin', open);
    expect(clientPeer.activeRelay, isTrue);
    expect(await File('${client.inbox.path}/queued.bin').readAsBytes(), bytes);

    await source.configureRelay(null);
    sourcePeer.port = source.port;
    await client.listFiles(sourcePeer);
    expect(sourcePeer.relayUrl, isNull);
    expect(sourcePeer.relayRoom, isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a LAN invite remains valid after disabling the relay', () async {
    final root = await Directory.systemTemp.createTemp('linkindrop-relay-disabled-');
    final node = BridgeNode(directory: root, name: 'source', preferredPort: 0,
      discoveryEnabled: false, onPairRequest: (_) async => true,
      onClipboard: (_) async {}, onActivity: (_) {}, onChanged: () {});
    addTearDown(() async {
      await node.stop();
      await root.delete(recursive: true);
    });
    await node.start();
    await node.configureRelay(url);
    await node.configureRelay(null);
    final invite = PairInvite.parse(node.invite('127.0.0.1').encode());
    expect(invite.relayUrl, isNull);
    expect(invite.relayRoom, isNull);
  });
}
