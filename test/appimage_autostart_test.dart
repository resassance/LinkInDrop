import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/linux_update.dart';

void main() {
  test(
    'AppImage startup uses the quoted outer path and keeps extraction mode',
    () {
      expect(
        appImageDesktopExec(
          '/home/user/My Programs/LinkInDrop.AppImage',
          extractAndRun: true,
        ),
        '"/home/user/My Programs/LinkInDrop.AppImage" --appimage-extract-and-run',
      );
    },
  );

  test(
    'An existing LinkInDrop startup entry keeps its keys during migration',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'linkindrop-autostart-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      final entry = File('${root.path}/LinkInDrop.desktop');
      const original =
          '[Desktop Entry]\nName=LinkInDrop\nComment=LinkInDrop startup script\n'
          'Exec=/older/LinkInDrop\nStartupNotify=false\n';
      const target = '"/home/user/My Programs/LinkInDrop.AppImage"';
      const disabled = 'Hidden=true\n';
      await entry.writeAsString(original + disabled);
      expect(await migrateAppImageAutostart(entry, target), isFalse);
      expect(await entry.readAsString(), original + disabled);

      await entry.writeAsString(original);
      expect(await migrateAppImageAutostart(entry, target), isTrue);
      expect(
        await entry.readAsString(),
        original.replaceFirst('/older/LinkInDrop', target),
      );
    },
  );
}
