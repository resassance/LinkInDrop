import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/models.dart';
import 'package:linkindrop/core/connection_error.dart';
import 'package:linkindrop/core/node.dart';
import 'package:linkindrop/core/shared_folders.dart';

import 'package:linkindrop/core/relay_transport.dart';
import 'package:linkindrop/core/local_relay.dart';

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
      final fixture = LocalRelay();
      addTearDown(fixture.close);
      await fixture.start();
      url = 'ws://127.0.0.1:${fixture.port}/${fixture.key}';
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
      await source.configureRelay(url);
      final original = source.invite('127.0.0.1');
      final invite = PairInvite(id: original.id, name: original.name, host: '127.0.0.1', port: 1,
        fingerprint: original.fingerprint, secret: original.secret, expiresAt: original.expiresAt,
        relayUrl: original.relayUrl, relayRoom: original.relayRoom);
      expect(PairInvite.parse(invite.encode()).relayUrl, url);
      final unavailable = PairInvite(id: invite.id, name: invite.name, host: invite.host, port: 1,
        fingerprint: invite.fingerprint, secret: invite.secret, expiresAt: invite.expiresAt,
        relayUrl: 'ws://127.0.0.1:1', relayRoom: invite.relayRoom);
      await expectLater(client.probeInvite(unavailable), throwsA(isA<ConnectionFailure>()
        .having((e) => e.kind, 'kind', ConnectionFailureKind.bridge)
        .having((e) => e.details, 'details', isNot(contains(invite.relayRoom!)))));
      await client.pair(invite);
      expect(client.relayUrl, url);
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

  for (final desktop in [false, true]) {
    test('separated LAN peers reconnect without a new invite, desktop bridge: $desktop', () async {
      final root = await Directory.systemTemp.createTemp('lid-separate-');
      final local = LocalRelay();
      if (desktop) {
        await local.start();
        url = 'ws://127.0.0.1:${local.port}/${local.key}';
        await expectLater(WebSocket.connect('ws://127.0.0.1:${local.port}/host?room=${randomToken()}'),
          throwsA(isA<WebSocketException>()));
      }
      var approvals = 0;
      BridgeNode make(String name) => BridgeNode(directory: Directory('${root.path}/$name'),
        name: name, preferredPort: 0, discoveryEnabled: false, onPairRequest: (_) async { approvals++; return true; },
        onClipboard: (_) async {}, onActivity: (_) {}, onChanged: () {})..fileSharingEnabled = true;
      final a = make('a'), b = make('b');
      addTearDown(() async {
        await a.stop();
        await b.stop();
        await local.close();
        await root.delete(recursive: true);
      });
      await a.start();
      await b.start();
      await a.pair(b.invite('127.0.0.1'));
      final remote = a.peers.values.single, other = b.peers.values.single;
      for (final peer in [remote, other]) {
        peer.host = '127.0.0.1';
        peer.port = 1;
        peer.additionalHosts = [];
        peer.clipboardEnabled = false;
      }
      await Future.wait([a.configureRelay(url), b.configureRelay(url)]);
      expect(remote.relayRoom, isNull);
      expect(other.relayRoom, isNull);
      await a.listFiles(remote);
      expect(remote.relayRoom, b.relayRoom);
      expect(other.relayRoom, a.relayRoom);
      expect(remote.activeRelay, isTrue);
      final file = await File('${root.path}/test.txt').writeAsString('through the bridge');
      await b.sendFile(other, file.path);
      expect(other.activeRelay, isTrue);
      expect((await a.inbox.list().where((e) => e is File).cast<File>().first).readAsStringSync(), 'through the bridge');
      expect(approvals, 1);
      expect(remote.clipboardEnabled, isFalse);
      remote.port = b.port;
      await a.listFiles(remote);
      expect(remote.activeRelay, isFalse);
      remote.port = 1;
      await a.configureRelay(null);
      await expectLater(a.listFiles(remote), throwsA(isA<SocketException>()));
      expect(a.relayHost, isNull);
      expect(remote.activeRelay, isFalse);
    }, timeout: const Timeout(Duration(minutes: 1)));
  }

  test('server input accepts a domain or HTTPS link and rejects unsafe URLs', () {
    expect(normalizeRelayUrl('  Demo.Example.org/ '), 'wss://demo.example.org');
    expect(normalizeRelayUrl('https://example.org:8443'), 'wss://example.org:8443');
    expect(sameRelay('wss://example.org:443/', 'wss://example.org'), isTrue);
    for (final address in ['ws://example.org', 'http://demo.org', 'https://user@example.org',
        'https://demo.org/?room=x', 'wss://#{bad}', 'wss://bad name', 'wss://server:65536',
        'wss://example.org/path', 'https://demo.org/a/..', 'ws://127.0.0.1:0']) {
      expect(() => normalizeRelayUrl(address), throwsFormatException, reason: address);
    }
  });

  test('an invitation updates a trusted route without replacing device permissions', () async {
    final root = await Directory.systemTemp.createTemp('lid-known-');
    var approvals = 0;
    BridgeNode make(String name) => BridgeNode(directory: Directory('${root.path}/$name'),
      name: name, preferredPort: 0, discoveryEnabled: false,
      onPairRequest: (_) async { approvals++; return true; },
      onClipboard: (_) async {}, onActivity: (_) {}, onChanged: () {});
    final a = make('a'), b = make('b');
    addTearDown(() async {
      await a.stop();
      await b.stop();
      await root.delete(recursive: true);
    });
    await a.start();
    await b.start();
    await a.pair(b.invite('127.0.0.1'));
    final peer = a.peers.values.single..clipboardEnabled = false;
    final other = b.peers.values.single..incomingFilesEnabled = false;
    await b.configureRelay(url);
    await b.checkPeers();
    expect(peer.relayOffer, url);
    expect(a.relayUrl, isNull);
    expect(peer.relayUrl, isNull);
    await a.pair(b.invite('127.0.0.1'));
    expect(a.relayUrl, url);
    expect(peer.relayRoom, b.relayRoom);
    expect(other.relayRoom, a.relayRoom);
    expect(a.peers.values.single, same(peer));
    expect(b.peers.values.single, same(other));
    expect(peer.clipboardEnabled, isFalse);
    expect(other.incomingFilesEnabled, isFalse);
    expect(approvals, 1);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('a declined internet invitation leaves local settings untouched', () async {
    final root = await Directory.systemTemp.createTemp('lid-declined-');
    BridgeNode make(String name) => BridgeNode(directory: Directory('${root.path}/$name'),
      name: name, preferredPort: 0, discoveryEnabled: false, onPairRequest: (_) async => false,
      onClipboard: (_) async {}, onActivity: (_) {}, onChanged: () {});
    final a = make('a'), b = make('b');
    addTearDown(() async {
      await a.stop();
      await b.stop();
      await root.delete(recursive: true);
    });
    await a.start();
    await b.start();
    await b.configureRelay(url);
    await expectLater(a.pair(b.invite('127.0.0.1')), throwsA(isA<ConnectionFailure>()
        .having((e) => e.kind, 'kind', ConnectionFailureKind.rejected)));
    expect(a.relayUrl, isNull);
    expect(a.relayHost, isNull);
    expect(a.peers, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));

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
