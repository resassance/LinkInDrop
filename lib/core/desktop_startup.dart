import 'dart:io';

import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:win32/win32.dart' as win32;
import 'package:win32_registry/win32_registry.dart';

import '../l10n/messages.dart';
import 'linux_update.dart';

class DesktopStartup {
  DesktopStartup({
    LaunchAtStartup? launcher,
    String? executable,
    bool? windows,
    File? linuxEntry,
    void Function()? createStartupKeys,
  }) : _launcher = launcher ?? launchAtStartup,
       _createStartupKeys = createStartupKeys ?? _createWindowsStartupKeys,
       _executable = executable ?? runningAppImagePath ?? Platform.resolvedExecutable,
       _windows = windows ?? Platform.isWindows,
       _linuxEntry =
           linuxEntry ?? File('${Platform.environment['HOME']}/.config/autostart/LinkInDrop.desktop');
  final LaunchAtStartup _launcher;
  final String _executable;
  final bool _windows;
  final File _linuxEntry;
  final void Function() _createStartupKeys;

  static void _createWindowsStartupKeys() {
    final user = Registry.currentUser;
    try {
      user.createKey(r'Software\Microsoft\Windows\CurrentVersion\Run').close();
      user.createKey(r'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run').close();
    } finally {
      user.close();
    }
  }

  Future<bool> _withStartupKeys(Future<bool> Function() action) async {
    if (!_windows) return action();
    try {
      return await action();
    } on win32.WindowsException catch (error) {
      if (error.hr != win32.HRESULT_FROM_WIN32(win32.ERROR_FILE_NOT_FOUND) &&
          error.hr != win32.HRESULT_FROM_WIN32(win32.ERROR_PATH_NOT_FOUND)) {
        rethrow;
      }
      _createStartupKeys();
      return action();
    }
  }

  Future<bool> initialize() => _withStartupKeys(_initialize);

  Future<bool> _initialize() async {
    var legacyEnabled = false;
    if (_windows) {
      _launcher.setup(appName: 'LinkInDrop', appPath: _executable);
      legacyEnabled = await _launcher.isEnabled();
    }
    final command = _windows
        ? '"$_executable"'
        : appImageDesktopExec(_executable, extractAndRun: appImageUsesExtraction);
    _launcher.setup(appName: 'LinkInDrop', appPath: command, args: ['--autostart']);
    final enabled = await _launcher.isEnabled();
    if (_windows) {
      if (legacyEnabled && !enabled) return _setEnabled(true);
      return enabled;
    }
    if (!enabled) return false;
    return migrateAppImageAutostart(_linuxEntry, '$command --autostart');
  }

  Future<bool> setEnabled(bool enabled) => _withStartupKeys(() => _setEnabled(enabled));

  Future<bool> _setEnabled(bool enabled) async {
    final success = enabled ? await _launcher.enable() : await _launcher.disable();
    final actual = await _launcher.isEnabled();
    if (!success || actual != enabled) {
      throw StateError(localizeMessage('Не удалось изменить автозапуск'));
    }
    return actual;
  }
}
