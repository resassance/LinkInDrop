import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/controller.dart';
import 'package:linkindrop/core/models.dart';
import 'package:linkindrop/core/node.dart';
import 'package:linkindrop/core/transfer_queue.dart';
import 'package:linkindrop/l10n/messages.dart';

class _HistoryTestBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

void main() {
  _HistoryTestBinding();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<BridgeController> startController(Directory directory) async {
    messenger.setMockMethodCallHandler(
      pathProvider,
      (_) async => directory.path,
    );
    final controller = BridgeController();
    await controller.start();
    expect(controller.startupError, isNull);
    return controller;
  }

  Future<void> closeController(BridgeController controller) async {
    await controller.shutdown();
    controller.dispose();
  }

  tearDown(() => messenger.setMockMethodCallHandler(pathProvider, null));

  test(
    'sent files and their thumbnails survive queue cleanup and restart',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'linkindrop-sent-history-',
      );
      addTearDown(() => root.delete(recursive: true));
      final remote = BridgeNode(
        directory: Directory('${root.path}/remote'),
        name: 'Remote device',
        preferredPort: 0,
        discoveryEnabled: false,
        onPairRequest: (_) async => true,
        onClipboard: (_) async {},
        onActivity: (_) {},
        onChanged: () {},
      );
      await remote.start();
      addTearDown(remote.stop);

      final profile = await Directory('${root.path}/profile').create();
      final controller = await startController(profile);
      late DateTime sentAt;
      late String thumbnail;
      try {
        await controller.pair(remote.invite('127.0.0.1').encode());
        final shared = await Directory('${profile.path}/shared').create();
        final photo = await File(
          'test/fixtures/coast.jpg',
        ).copy('${shared.path}/sent.jpg');
        final queue = controller.queue!;
        final completed = Completer<TransferJob>();
        queue.addListener(() {
          if (queue.jobs.isEmpty || completed.isCompleted) return;
          final job = queue.jobs.single;
          if (job.state == 'completed' || job.state == 'failed')
            completed.complete(job);
        });
        await controller.sendFile(photo.path);
        final job = await completed.future.timeout(const Duration(seconds: 45));
        expect(job.state, 'completed', reason: job.error);
        final sent = controller.activities.singleWhere(
          (item) => item.kind == 'upload',
        );
        sentAt = sent.time!;
        thumbnail = sent.thumbnailPath!;
        expect(await File(thumbnail).exists(), isTrue);
        expect(await photo.exists(), isFalse);

        final incoming = await File(
          '${root.path}/incoming.txt',
        ).writeAsString('received');
        await remote.sendFile(remote.peers.values.single, incoming.path);
        await queue.clearFinished();
        expect(queue.jobs, isEmpty);
      } finally {
        await closeController(controller);
      }

      final reopened = await startController(profile);
      addTearDown(() => closeController(reopened));
      final sent = reopened.activities.singleWhere(
        (item) => item.kind == 'upload',
      );
      expect(sent.name, 'sent.jpg');
      expect(sent.detail, contains(remote.name));
      expect(sent.time, sentAt);
      expect(sent.thumbnailPath, thumbnail);
      expect(await File(thumbnail).exists(), isTrue);
      expect(
        reopened.activities.any(
          (item) => item.path?.endsWith('incoming.txt') == true,
        ),
        isTrue,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'completed outgoing jobs from an older profile are restored once',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'linkindrop-legacy-history-',
      );
      addTearDown(() => root.delete(recursive: true));
      final completed = TransferJob(
        id: randomToken(16),
        peerId: 'previous-peer',
        kind: 'upload',
        name: 'sent.txt',
        state: 'completed',
        skipped: true,
      );
      final pending = TransferJob(
        id: randomToken(16),
        peerId: 'previous-peer',
        kind: 'upload',
        name: 'pending.txt',
        state: 'paused',
      );
      await File(
        '${root.path}/queue.json',
      ).writeAsString(jsonEncode([completed, pending]));

      for (var restart = 0; restart < 2; restart++) {
        final controller = await startController(root);
        try {
          final sent = controller.activities
              .where((item) => item.kind == 'upload')
              .single;
          expect(sent.name, completed.name);
          expect(sent.detail, contains(completed.peerId));
          expect(sent.time, isNull);
          expect(sent.title, localizeMessage('Файл пропущен получателем'));
          if (restart == 0) await controller.queue!.clearFinished();
        } finally {
          await closeController(controller);
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
