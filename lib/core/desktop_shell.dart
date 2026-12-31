import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import '../l10n/messages.dart';
import 'desktop_startup.dart';

class DesktopShell with TrayListener, WindowListener {
  DesktopShell({
    required this.directory,
    required this.hideOnClose,
    required this.shutdown,
    DesktopStartup? startup,
    this.onClipboardChanged,
  }) : _startup = startup ?? DesktopStartup();
  static const _events = MethodChannel('linkindrop/desktop');
  final DesktopStartup _startup;
  final void Function()? onClipboardChanged;
  final Directory directory;
  final bool Function() hideOnClose;
  final Future<void> Function() shutdown;
  bool trayAvailable = false;
  bool startupEnabled = false;
  bool _quitting = false;

  static Future<void> revealFile(
    String path, {
    Future<ProcessResult> Function(String, List<String>) run = Process.run,
  }) async {
    if (!p.isAbsolute(path) ||
        await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.file) {
      throw FileSystemException(localizeMessage("Файл перемещён или удалён"));
    }
    if (Platform.isWindows) {
      final result = await run('explorer.exe', ['/select,', p.normalize(path)]);
      if (result.exitCode == 0 || result.exitCode == 1) return;
    } else if (Platform.isLinux) {
      try {
        final result = await run('gdbus', [
          'call',
          '--session',
          '--timeout',
          '4',
          '--dest',
          'org.freedesktop.FileManager1',
          '--object-path',
          '/org/freedesktop/FileManager1',
          '--method',
          'org.freedesktop.FileManager1.ShowItems',
          jsonEncode([Uri.file(path).toString()]),
          '',
        ]);
        if (result.exitCode == 0) return;
      } on ProcessException {
        return _openParent(path, run);
      }
    }
    await _openParent(path, run);
  }

  static Future<void> _openParent(
    String path,
    Future<ProcessResult> Function(String, List<String>) run,
  ) async {
    final result = await run(Platform.isWindows ? 'explorer.exe' : 'xdg-open', [p.dirname(path)]);
    if (result.exitCode != 0 && !(Platform.isWindows && result.exitCode == 1)) {
      throw StateError(localizeMessage("Не удалось открыть папку"));
    }
  }

  Future<void> start({
    bool launchedAtStartup = false,
    bool startMinimized = true,
    String language = 'system',
  }) async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    _events.setMethodCallHandler((call) async {
      if (call.method == 'clipboardChanged') onClipboardChanged?.call();
    });
    await windowManager.ensureInitialized();
    windowManager.addListener(this);
    try {
      startupEnabled = await _startup.initialize();
    } catch (_) {
      startupEnabled = false;
    }
    try {
      final extension = Platform.isWindows ? 'ico' : 'png';
      final bytes = await rootBundle.load('assets/icons/tray.$extension');
      final file = File(p.join(directory.path, 'tray.$extension'));
      await file.writeAsBytes(bytes.buffer.asUint8List());
      trayManager.addListener(this);
      await trayManager.setIcon(file.path);
      if (Platform.isLinux) {
        try {
          await windowManager.setIcon(file.path);
        } catch (_) {}
      }
      await windowManager.setTitle('LinkInDrop');
      trayAvailable = true;
      await refreshLabels(language);
      await windowManager.setPreventClose(true);
    } catch (_) {
      trayAvailable = false;
      try {
        await windowManager.setPreventClose(false);
      } catch (_) {}
    }
    if (launchedAtStartup && startMinimized && trayAvailable) {
      await windowManager.hide();
    } else {
      await show();
    }
  }

  Future<void> refreshLabels(String language) async {
    if (!trayAvailable) return;
    final russian = resolveLanguage(language) == 'ru';
    await trayManager.setContextMenu(
      Menu(
        items: [
          MenuItem(key: 'show', label: russian ? 'Открыть LinkInDrop' : 'Open LinkInDrop'),
          MenuItem.separator(),
          MenuItem(key: 'quit', label: russian ? 'Выйти' : 'Quit'),
        ],
      ),
    );
    try {
      await trayManager.setToolTip('LinkInDrop');
    } catch (_) {}
  }

  Future<void> setStartup(bool enabled) async {
    startupEnabled = await _startup.setEnabled(enabled);
  }

  Future<void> show() async {
    await windowManager.show();
    await windowManager.focus();
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(show());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    if (menuItem.key == 'show') unawaited(show());
    if (menuItem.key == 'quit') unawaited(quit());
  }

  @override
  void onWindowClose() {
    if (trayAvailable && hideOnClose()) {
      unawaited(windowManager.hide());
    } else {
      unawaited(quit());
    }
  }

  Future<void> quit() async {
    if (_quitting) return;
    _quitting = true;
    await shutdown();
    await windowManager.destroy();
    exit(0);
  }

  Future<void> close() async {
    if (!Platform.isWindows && !Platform.isLinux) return;
    _events.setMethodCallHandler(null);
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    if (trayAvailable) await trayManager.destroy();
  }
}
