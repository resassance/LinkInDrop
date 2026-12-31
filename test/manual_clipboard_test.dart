import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/clipboard_adapter.dart';
import 'package:linkindrop/core/connection_error.dart';
import 'package:linkindrop/core/controller.dart';
import 'package:linkindrop/core/models.dart';
import 'package:linkindrop/core/node.dart';

class _Clipboard extends ClipboardAdapter {
  @override
  Future<ClipboardPayload?> read() async => ClipboardPayload(
    id: randomToken(16),
    type: 'text',
    data: Uint8List.fromList(utf8.encode('clipboard')),
    createdAt: DateTime.now(),
  );
}

class _ChangingClipboard extends ClipboardAdapter {
  String? text;
  bool locked = false;
  Completer<ClipboardPayload?>? pending;
  Duration age = Duration.zero;
  int reads = 0;

  @override
  Future<ClipboardPayload?> read() async {
    reads++;
    if (locked) throw StateError('Clipboard busy');
    if (pending != null) return pending!.future;
    if (text == null) return null;
    return ClipboardPayload(
      id: randomToken(16),
      type: 'text',
      data: Uint8List.fromList(utf8.encode(text!)),
      createdAt: DateTime.now().subtract(age),
    );
  }
}

class _Sender extends BridgeNode {
  _Sender()
    : super(
        directory: Directory.systemTemp,
        name: 'PC',
        onChanged: () {},
        onActivity: (_) {},
        onPairRequest: (_) async => false,
        onClipboard: (_) async {},
      ) {
    for (final id in ['phone', 'tablet']) {
      peers[id] = Peer(
        id: id,
        name: id,
        host: '127.0.0.1',
        port: 1,
        fingerprint: '',
        incomingToken: '',
        outgoingToken: '',
      )..online = true;
    }
  }
  final attempts = <String>[];
  final delivered = <String>[];
  final failed = <String>{};
  final rejected = <String>{};
  Completer<void>? slow;
  final started = Completer<void>();

  @override
  Future<void> savePeers() async {}

  @override
  Future<void> sendClipboard(ClipboardPayload payload, {Peer? target, bool Function()? isCurrent}) async {
    final id = target!.id;
    attempts.add('$id:${payload.id}');
    if (failed.contains(id)) throw const SocketException('Disconnected');
    if (rejected.contains(id)) throw const RemoteFailure(403, 'Disabled');
    if (id == 'tablet' && slow != null) {
      if (!started.isCompleted) started.complete();
      await slow!.future;
    }
    if (isCurrent?.call() != false) delivered.add('$id:${payload.text}');
  }
}

void main() {
  group('background clipboard', () {
    late _ChangingClipboard clipboard;
    late _Sender sender;
    late BridgeController controller;
    setUp(() {
      clipboard = _ChangingClipboard();
      sender = _Sender();
      controller = BridgeController(clipboard: clipboard)
        ..node = sender
        ..mobileActive = false;
    });
    tearDown(() => controller.dispose());

    test(
      'hidden desktop skips the startup value and sends the first copy after an empty clipboard',
      () async {
        clipboard.text = 'private startup text';
        await controller.syncClipboard();
        clipboard.text = null;
        await controller.syncClipboard();
        clipboard.text = 'первая копия';
        clipboard.locked = true;
        await controller.syncClipboard();
        expect(sender.delivered, isEmpty);
        clipboard.locked = false;
        await controller.syncClipboard();
        await controller.syncClipboard();
        expect(sender.delivered, ['phone:первая копия', 'tablet:первая копия']);
      },
    );

    test('latest copy survives a disconnect and is retried only for the missing recipient', () async {
      for (final peer in sender.peers.values) {
        peer.online = false;
      }
      await controller.syncClipboard();
      clipboard.text = 'previous';
      await controller.syncClipboard();
      clipboard.text = 'latest';
      await controller.syncClipboard();
      expect(sender.attempts, isEmpty);
      for (final peer in sender.peers.values) {
        peer.online = true;
      }
      sender.failed.add('tablet');
      await controller.syncClipboard();
      sender.failed.clear();
      await controller.syncClipboard();
      expect(sender.delivered, ['phone:latest', 'tablet:latest']);
      expect(sender.attempts.length, 3);
      expect(sender.attempts[2], sender.attempts[1]);
    });

    test('a slow peer does not block new copies and superseded content is discarded', () async {
      await controller.syncClipboard();
      sender.slow = Completer<void>();
      clipboard.text = 'old';
      final first = controller.syncClipboard();
      await sender.started.future;
      clipboard.text = 'new';
      await controller.syncClipboard().timeout(const Duration(seconds: 2));
      expect(sender.delivered, ['phone:old', 'phone:new']);
      sender.slow!.complete();
      await first;
      expect(sender.delivered.last, 'tablet:new');
      expect(sender.delivered, isNot(contains('tablet:old')));
    });

    test('a stalled platform read times out and cannot overwrite a later copy', () async {
      await controller.syncClipboard();
      final pending = clipboard.pending = Completer<ClipboardPayload?>();
      await controller.syncClipboard().timeout(const Duration(seconds: 12));
      clipboard.pending = null;
      clipboard.text = 'recovered';
      await controller.syncClipboard();
      pending.complete(null);
      await Future<void>.delayed(Duration.zero);
      await controller.syncClipboard();
      expect(sender.delivered, ['phone:recovered', 'tablet:recovered']);
    });

    test('newly paired devices never receive text copied while unpaired', () async {
      await controller.syncClipboard();
      final phone = sender.peers['phone']!;
      await controller.forget(phone);
      await controller.forget(sender.peers['tablet']!);
      clipboard.text = 'before pairing';
      await controller.syncClipboard();
      sender.peers[phone.id] = phone;
      await controller.syncClipboard();
      expect(sender.delivered, isEmpty);
      clipboard.text = 'after pairing';
      await controller.syncClipboard();
      expect(sender.delivered, ['phone:after pairing']);
    });

    test('a failed recipient cannot get a stale copy after disabling sync or revoking access', () async {
      await controller.syncClipboard();
      sender.failed.add('tablet');
      sender.rejected.add('phone');
      clipboard.text = 'clear';
      await controller.syncClipboard();
      await controller.setPeerClipboard(sender.peers['tablet']!, false);
      await controller.setPeerClipboard(sender.peers['tablet']!, true);
      sender.failed.clear();
      sender.rejected.clear();
      await controller.syncClipboard();
      clipboard.age = const Duration(minutes: 2);
      clipboard.text = 'expired';
      await controller.syncClipboard();
      await controller.setSettings(automatic: false);
      final before = clipboard.reads;
      clipboard.text = 'off';
      clipboard.age = Duration.zero;
      await controller.syncClipboard();
      expect(clipboard.reads, before);
      await controller.setSettings(automatic: true);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await controller.syncClipboard();
      expect(sender.delivered, isEmpty);
      expect(sender.attempts.length, 2);
    });
  });

  test(
    'manual clipboard and text target one peer while automatic broadcast keeps both',
    () async {
      final root = await Directory.systemTemp.createTemp('linkindrop-manual-clipboard-');
      final deliveries = <String>[];
      BridgeNode make(String name) => BridgeNode(
        directory: Directory('${root.path}/$name'),
        name: name,
        preferredPort: 0,
        discoveryEnabled: false,
        onPairRequest: (_) async => true,
        onClipboard: (_) async => deliveries.add(name),
        onActivity: (_) {},
        onChanged: () {},
      );
      final sender = make('sender'), first = make('first'), second = make('second');
      final controller = BridgeController(clipboard: _Clipboard())
        ..node = sender
        ..selectedPeerId = 'not-yet-paired';
      try {
        await sender.start();
        await first.start();
        await second.start();
        await sender.pair(first.invite('127.0.0.1'));
        await sender.pair(second.invite('127.0.0.1'));
        controller.selectedPeerId = first.identity.id;
        await controller.pushClipboard();
        expect(deliveries, ['first']);
        await controller.sendText('edited');
        expect(deliveries, ['first', 'first']);
        deliveries.clear();
        await sender.sendClipboard((await _Clipboard().read())!);
        expect(deliveries, unorderedEquals(['first', 'second']));
        final clipboard = _ChangingClipboard();
        final hidden = BridgeController(clipboard: clipboard)
          ..node = sender
          ..mobileActive = false;
        try {
          deliveries.clear();
          await hidden.syncClipboard();
          clipboard.text = 'Первая копия из трея';
          await hidden.syncClipboard();
          await hidden.syncClipboard();
          expect(deliveries, unorderedEquals(['first', 'second']));
          first.clipboardReceivingEnabled = false;
          clipboard.text = 'Вторая копия';
          await hidden.syncClipboard();
          expect(sender.peers[first.identity.id]!.online, isTrue);
          expect(deliveries.skip(2), ['second']);
        } finally {
          hidden.dispose();
        }
        controller.selectedPeerId = null;
        await expectLater(controller.pushClipboard(), throwsStateError);
      } finally {
        controller.dispose();
        await sender.stop();
        await first.stop();
        await second.stop();
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
