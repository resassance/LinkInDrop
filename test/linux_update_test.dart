import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/linux_update.dart';

void main() {
  test(
    'AppImage is replaced after the original process exits',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'linkindrop-update-test-',
      );
      addTearDown(() => work.delete(recursive: true));
      final current = File('${work.path}/LinkInDrop image.AppImage');
      await current.writeAsString('#!/bin/sh\nexit 0\n');
      await Process.run('/bin/chmod', ['700', current.path]);
      final started = File('${work.path}/started');
      final candidate = File('${work.path}/release.AppImage');
      final script =
          '#!/bin/sh\nprintf upgraded > "${started.path}"\nexec /bin/sleep 4\n';
      await candidate.writeAsString(script);
      final parent = await Process.start('/bin/sleep', ['20']);
      addTearDown(() => parent.kill());

      await launchAppImageReplacement(
        current,
        candidate,
        parentPid: parent.pid,
      );
      expect(await current.readAsString(), '#!/bin/sh\nexit 0\n');
      expect(await started.exists(), isFalse);
      parent.kill();
      await parent.exitCode;

      await waitFor(() => started.existsSync() && !hasStagingDirectory(work));
      expect(await started.readAsString(), 'upgraded');
      expect(await current.readAsString(), script);
    },
    skip: !Platform.isLinux,
  );

  test(
    'AppImage restores and relaunches the old file when the new one fails',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'linkindrop-rollback-test-',
      );
      addTearDown(() => work.delete(recursive: true));
      final restarted = File('${work.path}/restarted');
      final original = '#!/bin/sh\nprintf restored > "${restarted.path}"\n';
      final current = await File(
        '${work.path}/LinkInDrop.AppImage',
      ).writeAsString(original);
      await Process.run('/bin/chmod', ['700', current.path]);
      final candidate = await File(
        '${work.path}/broken.AppImage',
      ).writeAsString('#!/bin/sh\nexit 18\n');
      final parent = await Process.start('/bin/sleep', ['20']);
      addTearDown(() => parent.kill());

      await launchAppImageReplacement(
        current,
        candidate,
        parentPid: parent.pid,
      );
      parent.kill();
      await parent.exitCode;

      await waitFor(() => restarted.existsSync() && !hasStagingDirectory(work));
      expect(await restarted.readAsString(), 'restored');
      expect(await current.readAsString(), original);
    },
    skip: !Platform.isLinux,
  );

  test(
    'AppImage cancellation leaves the current image and removes staging',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'linkindrop-cancel-update-test-',
      );
      addTearDown(() => work.delete(recursive: true));
      final current = await File(
        '${work.path}/LinkInDrop.AppImage',
      ).writeAsString('existing');
      final candidate = await File(
        '${work.path}/release.AppImage',
      ).writeAsString('candidate');
      final parent = await Process.start('/bin/sleep', ['20']);
      addTearDown(() => parent.kill());

      final updater = await launchAppImageReplacement(
        current,
        candidate,
        parentPid: parent.pid,
      );
      expect(updater.kill(), isTrue);
      await waitFor(() => !hasStagingDirectory(work));
      expect(await current.readAsString(), 'existing');
    },
    skip: !Platform.isLinux,
  );

  test(
    'AppImage serializes replacement processes in the install folder',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'linkindrop-update-lock-test-',
      );
      addTearDown(() => work.delete(recursive: true));
      final current = await File(
        '${work.path}/LinkInDrop.AppImage',
      ).writeAsString('existing');
      final candidate = await File(
        '${work.path}/release.AppImage',
      ).writeAsString('candidate');
      final parent = await Process.start('/bin/sleep', ['20']);
      addTearDown(() => parent.kill());

      final updater = await launchAppImageReplacement(
        current,
        candidate,
        parentPid: parent.pid,
      );
      addTearDown(() => updater.kill());
      await expectLater(
        launchAppImageReplacement(current, candidate, parentPid: parent.pid),
        throwsA(isA<ProcessException>()),
      );
      expect(updater.kill(), isTrue);
      await waitFor(() => !hasStagingDirectory(work));
      expect(await current.readAsString(), 'existing');
    },
    skip: !Platform.isLinux,
  );

  test(
    'A staged file with a wrong checksum cannot replace the current AppImage',
    () async {
      final work = await Directory.systemTemp.createTemp(
        'linkindrop-digest-test-',
      );
      addTearDown(() => work.delete(recursive: true));
      final current = await File(
        '${work.path}/LinkInDrop.AppImage',
      ).writeAsString('existing');
      final candidate = await File(
        '${work.path}/release.AppImage',
      ).writeAsString('candidate');

      await expectLater(
        launchAppImageReplacement(
          current,
          candidate,
          parentPid: pid,
          expectedChecksum: '0' * 64,
        ),
        throwsFormatException,
      );
      expect(await current.readAsString(), 'existing');
      expect(hasStagingDirectory(work), isFalse);
    },
    skip: !Platform.isLinux,
  );
}

bool hasStagingDirectory(Directory directory) =>
    directory.listSync().any((entity) => entity is Directory);

Future<void> waitFor(bool Function() condition) async {
  final elapsed = Stopwatch()..start();
  while (!condition()) {
    if (elapsed.elapsed > const Duration(seconds: 12)) {
      fail('The AppImage updater did not finish');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
