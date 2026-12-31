import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:open_filex/open_filex.dart';
import 'connection_panel.dart';
import 'package:desktop_drop/desktop_drop.dart';

import '../core/controller.dart';
import '../core/models.dart';
import '../core/android_folders.dart';
import '../core/release_info.dart';
import '../core/release_update.dart';
import '../core/linux_update.dart';
import 'remote_files_dialog.dart';
import '../core/transfer_queue.dart';
import '../core/access_rules.dart';
import 'reliability_panel.dart';
import '../core/send_selection.dart';
import '../l10n/app_strings.dart';
import 'app_theme.dart';
import 'design_system.dart';
import 'text_compose_dialog.dart';
import 'attachment_sheet.dart';
import 'media_composer.dart';
import 'media_thumbnail.dart';
import 'receive_destination.dart';
import 'transfer_history.dart';
import '../core/media_library.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

class LinkInDropApp extends StatelessWidget {
  const LinkInDropApp({super.key, required this.controller, this.start = true});
  final BridgeController controller;
  final bool start;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(animation: controller, builder: (context, _) => MaterialApp(
    title: 'LinkInDrop', debugShowCheckedModeBanner: false,
    theme: linkInDropTheme(Brightness.light), darkTheme: linkInDropTheme(Brightness.dark),
    themeMode: switch (controller.themePreference) { 'light' => ThemeMode.light, 'dark' => ThemeMode.dark, _ => ThemeMode.system },
    locale: controller.languagePreference == 'system' ? null : Locale(controller.languagePreference),
    supportedLocales: [Locale('en'), Locale('ru')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: BridgeHome(controller: controller, start: start)));
}

class BridgeHome extends StatefulWidget {
  const BridgeHome({super.key, required this.controller, required this.start});
  final BridgeController controller;
  final bool start;
  @override
  State<BridgeHome> createState() => _BridgeHomeState();
}

enum _AndroidUpdateStep { permission, confirmation }

class _BridgeHomeState extends State<BridgeHome> with WidgetsBindingObserver {
  BridgeController get c => widget.controller;
  String? _draggingPeer;
  bool _dropping = false;
  final _scroll = ScrollController();
  Activity? _lastActivity;
  bool _checkingUpdate = false;
  bool _applyingUpdate = false;
  ReleaseUpdatePackage? _pendingUpdate;
  Map<String, String>? _deferredRelease;
  Timer? _updatePromptRetry;
  bool _startupUpdateScheduled = false;
  _AndroidUpdateStep? _androidUpdateStep;

  UpdatePlatform? get _updatePlatform {
    if (Platform.isWindows) return UpdatePlatform.windows;
    if (Platform.isLinux) return UpdatePlatform.linux;
    if (Platform.isAndroid) return UpdatePlatform.android;
    return null;
  }

  bool get _canPromptAtStartup => isInstalledWindowsApp || isRunningAppImage || Platform.isAndroid;

  bool _canInstallUpdate(UpdatePlatform platform) => switch (platform) {
    UpdatePlatform.windows => isInstalledWindowsApp && hasDesktopUpdateKey,
    UpdatePlatform.linux => isRunningAppImage && hasDesktopUpdateKey,
    UpdatePlatform.android => true,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lastActivity = c.activities.isEmpty ? null : c.activities.first;
    c.addListener(_feedback);
    c.addListener(_onUpdateStateChanged);
    c.pairingApproval = _approve;
    c.mobileActive = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (widget.start) unawaited(c.start());
    _onUpdateStateChanged();
  }

  void _onUpdateStateChanged() {
    _applyReadyUpdate();
    if (_startupUpdateScheduled || c.loading || c.node == null) return;
    _startupUpdateScheduled = true;
    if (_canPromptAtStartup) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_checkUpdates(automatic: true));
      });
    }
  }

  void _updateNotice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _checkUpdates({bool automatic = false}) async {
    if (!mounted) return;
    final platform = _updatePlatform;
    if (platform == null || _checkingUpdate || _applyingUpdate ||
        _pendingUpdate != null || _androidUpdateStep != null) return;
    _updatePromptRetry?.cancel();
    final deferred = _deferredRelease;
    _deferredRelease = null;
    setState(() => _checkingUpdate = true);
    var accepted = false;
    try {
      final release = automatic && deferred != null ? deferred : await checkRelease(platform);
      if (!mounted) return;
      if (release == null) {
        if (!automatic) _updateNotice(tr(context, "Установлена актуальная версия"));
        return;
      }
      if (automatic && (ModalRoute.of(context)?.isCurrent != true ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed)) {
        _deferredRelease = release;
        if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
          _updatePromptRetry = Timer(const Duration(seconds: 3), () => unawaited(_checkUpdates(automatic: true)));
        }
        return;
      }
      final installer = _canInstallUpdate(platform) ? release['installer'] : null;
      accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
        title: Text(tr(context, "Доступна {0}", [release['version']!])),
        content: installer == null ? null : Text(tr(context, platform == UpdatePlatform.android
          ? "LinkInDrop скачает обновление и откроет установщик Android после завершения текущих передач."
          : "LinkInDrop скачает обновление и перезапустится после завершения текущих передач.")),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, "Позже"))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr(context,
            installer == null ? "Открыть страницу обновления" : "Установить обновление"))),
        ],
      )) == true;
      if (!mounted || !accepted) return;
      if (installer == null) {
        await openRelease(release['url']!);
        return;
      }
      _updateNotice(tr(context, "Скачивается обновление"));
      final package = await downloadReleaseUpdate(installer, platform);
      if (!mounted) {
        await package.discard();
        return;
      }
      _pendingUpdate = package;
      if (_transfersActive) {
        _updateNotice(tr(context, "Обновление установится после завершения передач"));
      }
      _applyReadyUpdate();
    } catch (_) {
      if (mounted && (!automatic || accepted)) {
        _updateNotice(tr(context, "Не удалось обновить LinkInDrop"));
      }
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  bool get _transfersActive => c.node?.hasActiveTransfers == true || c.queue?.active != null;

  void _applyReadyUpdate() {
    final package = _pendingUpdate;
    final platform = _updatePlatform;
    if (!mounted || package == null || platform == null || _applyingUpdate ||
        _androidUpdateStep != null || _transfersActive) return;
    if (platform == UpdatePlatform.android && !c.mobileActive) return;
    _applyingUpdate = true;
    unawaited(_applyUpdate(package, platform));
  }

  void _allowTransfers(bool allowed) {
    c.node?.acceptingRequests = allowed;
    c.queue?.setDispatchPaused(!allowed);
  }

  Future<void> _applyUpdate(ReleaseUpdatePackage package, UpdatePlatform platform) async {
    Process? installer;
    try {
      await package.verify();
      if (!mounted || _transfersActive ||
          (platform == UpdatePlatform.android && !c.mobileActive)) return;
      _allowTransfers(false);
      if (platform == UpdatePlatform.android) {
        if (await openAndroidUpdate(package.file)) {
          _pendingUpdate = null;
          _androidUpdateStep = _AndroidUpdateStep.confirmation;
        } else {
          _androidUpdateStep = _AndroidUpdateStep.permission;
          _allowTransfers(true);
        }
        return;
      }
      installer = platform == UpdatePlatform.windows
          ? await package.launchWindowsInstaller()
          : await launchAppImageUpdate(package.file, expectedChecksum: package.checksum);
      if (platform == UpdatePlatform.linux) {
        try { await package.discard(); } catch (_) {}
      }
      await c.shutdown();
      exit(0);
    } catch (_) {
      installer?.kill();
      _allowTransfers(true);
      _pendingUpdate = null;
      try { await package.discard(); } catch (_) {}
      if (mounted) _updateNotice(tr(context, "Не удалось обновить LinkInDrop"));
    } finally {
      if (mounted) setState(() => _applyingUpdate = false);
    }
  }

  Future<void> _resumeAndroidUpdate() async {
    if (_applyingUpdate) return;
    switch (_androidUpdateStep) {
      case _AndroidUpdateStep.confirmation:
        setState(() => _androidUpdateStep = null);
        _allowTransfers(true);
      case _AndroidUpdateStep.permission:
        _applyingUpdate = true;
        var permitted = false;
        try {
          permitted = await canInstallAndroidUpdate();
        } catch (_) {}
        if (!mounted) return;
        setState(() {
          _applyingUpdate = false;
          _androidUpdateStep = null;
        });
        if (permitted) {
          _applyReadyUpdate();
        } else {
          final package = _pendingUpdate;
          setState(() => _pendingUpdate = null);
          try { await package?.discard(); } catch (_) {}
          if (mounted) _updateNotice(tr(context, "Разрешите LinkInDrop устанавливать обновления Android"));
        }
      case null:
        _applyReadyUpdate();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    c.mobileActive = state == AppLifecycleState.resumed;
    if (c.mobileActive && _deferredRelease != null) {
      unawaited(_checkUpdates(automatic: true));
    }
    if (state == AppLifecycleState.resumed && c.isAndroid && !c.loading) {
      unawaited(_resumeAndroidUpdate());
      unawaited(c.refreshBackground());
      unawaited(c.handleShared());
      unawaited(c.node?.checkPeers());
      unawaited(c.backup?.scan());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    c.removeListener(_feedback);
    c.removeListener(_onUpdateStateChanged);
    _updatePromptRetry?.cancel();
    c.pairingApproval = null;
    _scroll.dispose();
    super.dispose();
  }

  void _feedback() {
    final activity = c.activities.isEmpty ? null : c.activities.first;
    if (activity == null || activity == _lastActivity) return;
    _lastActivity = activity;
    if (!activity.error) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)..removeCurrentSnackBar()..showSnackBar(SnackBar(backgroundColor: Theme.of(context).colorScheme.errorContainer,
        content: Text(activity.detail, maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(color: Theme.of(context).colorScheme.onErrorContainer)),
        action: SnackBarAction(label: tr(context, 'Подробнее'), onPressed: () => _showActivity(activity))));
    });
  }

  Future<bool> _approve(String name) async {
    if (!mounted) return false;
    return await showDialog<bool>(context: context, barrierDismissible: false,
      builder: (context) => AlertDialog(title: Text(tr(context, "Подключить устройство?")),
        content: Text(tr(context, "{0} получит доступ к отправке файлов и общему буферу. Подтвердите, если это ваше устройство.", [name])),
        actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, "Отклонить"))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr(context, "Подключить")))])) ?? false;
  }

  Future<void> _showInvite() async {
    final node = c.node;
    if (node == null) return;
    final addresses = await node.addresses();
    if (!mounted) return;
    if (addresses.isEmpty && node.relayUrl == null) {
      await _relaySettings();
      return;
    }
    await showDialog<void>(context: context, builder: (_) => InviteDialog(
      controller: c, host: addresses.firstOrNull ?? '127.0.0.1'));
  }

  Future<void> _enterCode({String initial = ''}) async {
    final value = await showDialog<String>(context: context, builder: (_) => CodeDialog(
      initial: initial, currentRelay: c.relayAddress));
    if (value == null || !mounted) return;
    var connected = false;
    await c.run(() async {
      await c.pair(value);
      connected = true;
    });
    if (connected && mounted) {
      _navigate(0);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr(context, 'Устройство подключено'))));
    }
  }

  Future<void> _scan() async {
    final code = await Navigator.push<String>(context,
      MaterialPageRoute(builder: (_) => ScanScreen()));
    if (code != null && mounted) await _enterCode(initial: code);
  }

  Future<void> _sendFiles() async {
    if (c.isAndroid) {
      final uris = await AndroidFolders().pickFiles();
      if (uris.isEmpty) return;
      final paths = await const MediaLibrary().importItems(uris);
      await c.stageFiles(paths);
    } else {
      final files = await openFiles();
      if (!mounted || files.isEmpty) return;
      await c.run(() => c.stageFiles(files.map((file) => file.path).toList(), names: {for (final file in files) file.path: file.name}));
    }
  }

  Future<void> _remoteAddress(Peer peer) async {
    final host = TextEditingController(text: peer.remoteHost ?? '');
    final port = TextEditingController(text: '${peer.remotePort ?? peer.port}');
    final value = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text(tr(context, "Адрес: {0}", [peer.name])),
      content: SizedBox(width: 420, child: SingleChildScrollView(child: Column(
        mainAxisSize: MainAxisSize.min, children: [
          Text(tr(context, "Для доступа через интернет подключите оба устройства к одной VPN-сети, например Tailscale. Укажите IPv4 или DNS-имя другого устройства. LinkInDrop должен быть запущен.")),
          SizedBox(height: 16),
          TextField(controller: host, decoration: InputDecoration(
            labelText: 'IPv4 / DNS', hintText: '100.64.0.12')),
          SizedBox(height: 10),
          TextField(controller: port, keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: tr(context, "Порт LinkInDrop"))),
          SizedBox(height: 10),
          Text(tr(context, "Пустой адрес возвращает локальное подключение. На Windows разрешите входящий TCP из адреса VPN в брандмауэре."),
            style: TextStyle(color: subdued)),
        ]))),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, "Отмена"))),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr(context, "Проверить и сохранить")))]));
    final address = host.text.trim();
    final number = int.tryParse(port.text);
    host.dispose();
    port.dispose();
    if (value == true) await c.run(() => c.node!.setRemoteAddress(peer,
      address.isEmpty ? null : address, number));
  }

  Future<void> _manageSharedFiles() async {
    final node = c.node;
    if (node == null) return;
    Future<List<SharedFile>> ownEntries() async => [
      ...node.sharedFolders.roots(), ...await node.sharedFiles.list()];
    var entries = await ownEntries();
    if (!mounted) return;
    await showDialog<void>(context: context, builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        title: Text(tr(context, "Мои файлы и папки")),
        content: SizedBox(width: 460, height: 320, child: ListView(children: [
          Text(c.shareFiles ? tr(context, "Доступ включён. Привязанные устройства видят выбранные файлы и папки.") : tr(context, "Доступ выключен. Включите его ниже или добавьте файлы и папки.")),
          if (!c.shareFiles) TextButton(onPressed: () async { await c.setSettings(fileSharing: true); if (context.mounted) setDialogState(() {}); }, child: Text(tr(context, "Включить доступ"))),
          Text(tr(context, "На телефоне выберите папку системным диалогом и подтвердите «Использовать эту папку». Для повторного доступа разрешение сохраняется.")),
          SizedBox(height: 12),

            if (entries.isEmpty) Text(tr(context, "Файлы и папки пока не выбраны")),
            for (final entry in entries) ListTile(
              leading: Icon(entry.isDirectory ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
              title: Text(entry.name, maxLines: 2, overflow: TextOverflow.ellipsis),
              subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(entry.isDirectory ? tr(context, "Папка со всем содержимым") : _fileSize(entry.size)),
                Wrap(children: [
                IconButton(tooltip: tr(context, "Кому доступно и срок"), icon: Icon(Icons.manage_accounts_outlined),
                  onPressed: () => _shareAccess(entry)),
                IconButton(tooltip: tr(context, "Закрыть доступ"), icon: Icon(Icons.remove_circle_outline),
                onPressed: () async {
                  await c.run(() => entry.isDirectory
                    ? node.sharedFolders.remove(entry.id) : node.sharedFiles.remove(entry.id));
                  final updated = await ownEntries();
                  if (context.mounted) setDialogState(() => entries = updated);
                })]),
              ])),
        ])),
        actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, "Закрыть"))),
          FilledButton.icon(icon: Icon(Icons.add), label: Text(tr(context, "Добавить файлы")),
            onPressed: () async {
              await c.run(() async {
                final paths = c.isAndroid ? await AndroidFolders().pickFiles() : (await openFiles()).map((file) => file.path).toList();
                for (final path in paths) { await node.sharedFiles.add(path); }
                if (paths.isNotEmpty) await c.setSettings(fileSharing: true);
              });
              final updated = await ownEntries();
              if (context.mounted) setDialogState(() => entries = updated);
            }),
          OutlinedButton.icon(icon: Icon(Icons.create_new_folder_outlined), label: Text(tr(context, "Добавить папку")),
            onPressed: () async {
              await c.run(() async {
                if (c.isAndroid) {
                  final selected = await AndroidFolders().pick();
                  if (selected != null) await node.sharedFolders.add(selected['uri'] as String,
                    name: selected['name'] as String?);
                  if (selected != null) await c.setSettings(fileSharing: true);
                } else {
                  final selected = await getDirectoryPath(confirmButtonText: tr(context, "Открыть доступ к папке"));
                  if (selected != null) { await node.sharedFolders.add(selected); await c.setSettings(fileSharing: true); }
                }
              });
              final updated = await ownEntries();
              if (context.mounted) setDialogState(() => entries = updated);
            })])));
  }

  Future<void> _browseFiles({Peer? target, SharedFile? initial}) async {
    var peer = target ?? c.selectedPeer;
    final node = c.node;
    if (node == null) return;
    if (peer == null && c.peers.isNotEmpty) {
      peer = await showDialog<Peer>(context: context, builder: (context) => SimpleDialog(
        title: Text(tr(context, "Файлы какого устройства открыть?")),
        children: c.peers.map((device) => SimpleDialogOption(
          onPressed: () => Navigator.pop(context, device),
          child: Text('${device.name}${device.online ? '' : tr(context, " · не в сети")}'))).toList()));
      if (peer != null) c.selectPeer(peer.id);
    }
    if (!mounted) return;
    if (peer == null) {
      if (c.peers.isEmpty) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr(context, "Сначала добавьте устройство по QR или коду подключения"))));
      return;
    }
    final device = peer;
    final chosen = await showDialog<SharedFile>(context: context, builder: (context) => RemoteFilesDialog(
      deviceName: device.name, canDownload: c.receiveFiles, initialFolder: initial,
      isFavorite: (folder) => c.isFavorite(device.id, folder),
      toggleFavorite: (folder) => c.toggleFavorite(device.id, folder),
      load: (folder, offset) => node.browseFiles(device, folder: folder, offset: offset),
      search: (folder, query, cursor) => node.searchFiles(device, query, folder: folder, cursor: cursor),
      preview: (entry) => node.previewFile(device, entry)));
    if (chosen != null) {
      try { await c.enqueueDownload(device, chosen); }
      catch (error) { c.record(Activity(tr(context, "Не получилось скачать"), '$error', error: true)); }
    }
  }

  String _remaining(int seconds) => seconds < 60 ? tr(context, "{0} с", [seconds]) : seconds < 3600 ? tr(context, "{0} мин", [seconds ~/ 60]) : tr(context, "{0} ч {1} мин", [seconds ~/ 3600, (seconds % 3600) ~/ 60]);

  String _fileSize(int bytes) => stringsOf(context).size(bytes);

  Future<void> _shareAccess(SharedFile entry) async {
    final old = c.node!.access.rules[entry.id] ?? ShareAccess();
    var all = old.peerIds == null;
    final selected = Set<String>.from(old.peerIds ?? c.peers.map((p) => p.id));
    var duration = old.expiresAt == null ? 'never' : 'keep';
    final saved = await showDialog<bool>(context: context, builder: (context) => StatefulBuilder(
      builder: (context, update) => AlertDialog(title: Text(tr(context, "Доступ: {0}", [entry.name])),
        content: SizedBox(width: 430, child: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          SwitchListTile(title: Text(tr(context, "Все привязанные устройства")), value: all,
            onChanged: (value) => update(() => all = value)),
          if (!all) for (final peer in c.peers) CheckboxListTile(title: Text(peer.name),
            value: selected.contains(peer.id), onChanged: (value) => update(() {
              if (value == true) selected.add(peer.id); else selected.remove(peer.id);
            })),
          ChoiceField<String>(label: tr(context, 'Срок доступа'), value: duration, options: {
            if (old.expiresAt != null) 'keep': tr(context, 'Не менять срок'), 'never': tr(context, 'Бессрочно'),
            '15': tr(context, 'На 15 минут'), '60': tr(context, 'На час'), '1440': tr(context, 'На сутки')},
            onChanged: (value) => update(() => duration = value)),
        ]))), actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, "Отмена"))),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr(context, "Сохранить")))])));
    if (saved == true) await c.run(() => c.setShareAccess(entry.id, all ? null : selected,
      duration == 'keep' ? old.expiresAt : duration == 'never' ? null : DateTime.now().add(Duration(minutes: int.parse(duration)))));
  }

  Future<void> _relaySettings() async {
    final result = await showDialog<(BridgeAction, String?)>(context: context,
      builder: (_) => BridgeDialog(controller: c));
    if (result == null || !mounted) return;
    switch (result.$1) {
      case BridgeAction.temporary:
        await c.run(c.startQuickBridge);
        if (mounted && c.hostingBridge) await _showInvite();
      case BridgeAction.save:
        await c.run(() => c.setRelay(result.$2!));
      case BridgeAction.disable:
        await c.run(() => c.setRelay(''));
      case BridgeAction.stop:
        await c.run(c.stopTemporaryRelay);
    }
  }

  Future<void> _backupFolder() async {
    await c.run(() async {
      if (c.isAndroid) {
        final selected = await AndroidFolders().pick();
        if (selected != null) await c.backup!.sources.add(selected['uri'] as String, name: selected['name'] as String?);
      } else {
        final selected = await getDirectoryPath(confirmButtonText: tr(context, "Выбрать папку с фото"));
        if (selected != null) await c.backup!.sources.add(selected);
      }
      c.changed();
    });
  }

  Widget _queue() {
    final queue = c.queue;
    final jobs = queue?.jobs ?? <TransferJob>[];
    final visible = [...jobs.where((j) => j.state != 'completed' && j.state != 'cancelled'),
      ...jobs.reversed.where((j) => j.state == 'completed' || j.state == 'cancelled')].take(30);
    final labels = {'waiting': tr(context, "Ожидает"), 'running': tr(context, "Передаётся"), 'paused': tr(context, "Приостановлено"),
      'failed': tr(context, "Не получилось"), 'completed': tr(context, "Готово"), 'cancelled': tr(context, "Отменено")};
    return _panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [Expanded(child: Text(tr(context, "Очередь передач"), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600))),
        if (jobs.isNotEmpty) TextButton(onPressed: () => queue!.clearFinished(), child: Text(tr(context, "Убрать готовые")))]),
      if (jobs.isEmpty) Padding(padding: EdgeInsets.symmetric(vertical: 12),
        child: Text(tr(context, "Здесь появятся файлы и папки. Передачи можно приостановить и продолжить."), style: TextStyle(color: subdued))),
      for (final job in visible) Padding(padding: EdgeInsets.symmetric(vertical: 10), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [Icon(job.kind == 'download' ? Icons.download_rounded : job.kind == 'backup' ? Icons.photo_library_outlined : Icons.upload_rounded), SizedBox(width: 12),
          Expanded(child: Text(job.name, maxLines: 2, overflow: TextOverflow.ellipsis))]),
        SizedBox(height: 6),
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (job.state == 'waiting' && c.node?.peers[job.peerId]?.online == false)
            Text(tr(context, 'Продолжим, когда {0} появится в сети', [c.node!.peers[job.peerId]!.name]),
              style: TextStyle(color: warningColor(context)))
          else ...[
            Text('${job.backupPaused ? tr(context, "Фотобэкап выключен") : job.state == 'completed' && job.skipped ? tr(context, "Пропущено") : labels[job.state] ?? job.state}${job.state == 'running' ? ' · ${(job.progress * 100).round()}%' : ''}', style: TextStyle(color: job.state == 'completed' ? successColor(context) : job.state == 'failed' ? Theme.of(context).colorScheme.error : job.state == 'paused' ? warningColor(context) : subdued)),
            if (job.error != null) Text(job.error!, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
          if (job.state == 'running') ...[
            Text(tr(context, "{0} / {1} · {2}/с{3}", [_fileSize(job.doneBytes), _fileSize(job.totalBytes), _fileSize(job.bytesPerSecond.round()), job.remainingSeconds == null ? '' : tr(context, " · осталось {0}", [_remaining(job.remainingSeconds!)])])),
            LinearProgressIndicator(value: job.progress),
          ],
          if (job.batchId != null) Text(tr(context, "Папка: {0}%", [(queue!.batchProgress(job.batchId!) * 100).round()])),
        ]),
        Wrap(spacing: 4, children: [
          if (job.state == 'waiting' || job.state == 'paused' || job.state == 'failed') PopupMenuButton<int>(tooltip: tr(context, "Приоритет"),
            onSelected: (priority) => queue!.setPriority(job, priority),
            itemBuilder: (_) => [PopupMenuItem(value: 1, child: Text(tr(context, "Высокий приоритет"))), PopupMenuItem(value: 0, child: Text(tr(context, "Обычный приоритет"))), PopupMenuItem(value: -1, child: Text(tr(context, "Низкий приоритет")))]),
          if (job.state == 'completed' && (job.kind == 'upload' || job.kind == 'download')) IconButton(tooltip: tr(context, "Отправить снова"), icon: Icon(Icons.replay), onPressed: () => c.run(() => c.repeat(job))),
          if (job.state == 'running' || job.state == 'waiting') IconButton(tooltip: tr(context, "Пауза"), icon: Icon(Icons.pause_rounded),
            onPressed: () => queue!.pause(job)),
          if (job.state == 'paused' || job.state == 'failed') IconButton(tooltip: tr(context, "Продолжить"), icon: Icon(Icons.play_arrow_rounded),
            onPressed: job.kind == 'backup' && c.backup?.enabled != true ? null : () => queue!.resume(job)),
          if (job.state != 'completed' && job.state != 'cancelled') IconButton(tooltip: tr(context, "Отменить"), icon: Icon(Icons.close_rounded),
            onPressed: () => queue!.cancel(job)),
        ]),
      ])),
    ]));
  }

  Widget _settings() {
    final backup = c.backup;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (c.isAndroid) BackgroundSettings(controller: c),
      if (!c.isAndroid) SectionHeading(tr(context, 'Фоновая работа')),
      if (!c.isAndroid && (Platform.isWindows || Platform.isLinux)) ...[
        SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, "Сворачивать в трей при закрытии")),
          value: c.closeToTray, onChanged: (value) => c.run(() => c.setDesktop(hide: value))),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, "Запускать вместе с системой")),
          value: c.desktop?.startupEnabled ?? false,
          onChanged: c.desktop == null ? null : (value) => c.run(() => c.setDesktop(startup: value))),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, 'Запускать свёрнутым')),
          subtitle: Text(tr(context, 'При запуске системы приложение остаётся в трее')),
          value: c.startMinimized,
          onChanged: c.desktop?.startupEnabled != true ? null : (value) => c.run(() => c.setDesktop(minimized: value))),
      ],
      Divider(height: 32),
      SectionHeading(tr(context, 'Резервное копирование фото'), help: tr(context, 'Фото сохраняются в папке получения с исходными именами и подпапками: DCIM/Camera/photo.jpg. Оригиналы остаются на устройстве; уже скопированные файлы по тому же пути повторно не отправляются.')),
      if (backup != null) ...[
        ChoiceField<String>(label: tr(context, 'Куда копировать фото'), value: c.peers.any((peer) => peer.id == backup.peerId) ? backup.peerId : null,
          options: {for (final peer in c.peers) peer.id: peer.name}, onChanged: (value) async { backup.peerId = value; await backup.save(); c.changed(); }), const SizedBox(height: 12),
        for (final root in backup.sources.roots()) ListTile(contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.folder_outlined), title: Text(root.name),
          trailing: IconButton(tooltip: tr(context, "Убрать из резервного копирования"), icon: Icon(Icons.close_rounded),
            onPressed: () => c.run(() async {
              for (final job in c.queue!.jobs.where((j) => j.sourceFolder == root.id).toList()) { await c.queue!.cancel(job); }
              await backup.sources.remove(root.id); c.changed();
            }))),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, "Автоматически копировать новые фото")), value: backup.enabled,
          subtitle: Text(backup.enabled ? tr(context, "Выключение остановит поиск и приостановит передачи фото") : tr(context, "Копирование выключено; уже полученные фото сохраняются")),
          onChanged: !backup.enabled && (backup.peerId == null || backup.sources.roots().isEmpty) ? null : (value) => c.setPhotoBackup(value)),
        Wrap(spacing: 8, runSpacing: 8, children: [
          OutlinedButton.icon(onPressed: c.busy ? null : _backupFolder, icon: Icon(Icons.add_photo_alternate_outlined), label: Text(tr(context, "Выбрать папку с фото"))),
          TextButton(onPressed: backup.scanning || !backup.enabled ? null : () => backup.scan(), child: Text(tr(context, "Проверить сейчас"))),
        ]),
        Text(!backup.enabled ? tr(context, "Копирование выключено · скопировано: {0}", [backup.copied]) : backup.scanning ? tr(context, "Проверяем новые снимки…") : tr(context, "Скопировано: {0}", [backup.copied]), style: TextStyle(color: subdued)),
        if (backup.lastError != null) SelectableText(backup.lastError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
    ]);
  }

  Future<void> _sendText() async {
    final value = await showDialog<String>(context: context, builder: (_) => TextComposeDialog(recipient: c.selectedPeer?.name));
    if (value != null) await c.run(() => c.sendText(value));
  }

  Future<void> _rename() async {
    final text = TextEditingController(text: c.deviceName);
    final value = await showDialog<String>(context: context, builder: (context) => AlertDialog(
      title: Text(tr(context, "Имя устройства")), content: TextField(controller: text, maxLength: 80),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, "Отмена"))),
        FilledButton(onPressed: () => Navigator.pop(context, text.text), child: Text(tr(context, "Сохранить")))]));
    text.dispose();
    if (value != null) await c.run(() => c.rename(value));
  }

  Future<void> _networkHelp() => showDialog<void>(context: context,
    builder: (context) => AlertDialog(title: Text(tr(context, "Подключение по локальной сети")),
      content: SingleChildScrollView(child: SelectableText(
        tr(context, "Оба устройства в одной сети?\nУбедитесь, что LinkInDrop запущен на обоих. Гостевая сеть и VPN могут мешать прямому соединению. В Windows нажмите «Разрешить локальные подключения».\n\nУстройства в разных сетях?\nОткройте «Связь через интернет» на компьютере, запустите мост и отправьте код. При наличии общей VPN-сети можно указать удалённый адрес в меню устройства."))),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, "Закрыть")))]));

  Future<void> _openFile(Activity item, {bool folder = false}) async {
    final location = item.path;
    if (location == null || !item.isReceivedFile) return;
    try {
      if (folder) {
        await c.revealReceivedFile(item);
      } else if (location.startsWith('content://')) {
        await c.platformChannel.invokeMethod<void>('openReceivedFile', {'location': location});
      } else {
        if (!await File(location).exists()) throw const FileSystemException();
        final result = await OpenFilex.open(location);
        if (result.type == ResultType.fileNotFound) throw const FileSystemException();
        if (result.type != ResultType.done) throw StateError(result.message);
      }
    } catch (error) {
      if (!mounted) return;
      final message = switch (error) {
        PlatformException(code: 'folderAccess') => tr(context, 'Нет доступа к этой папке. Выберите её заново в разделе «Полученные».'),
        PlatformException(code: 'fileMissing') || FileSystemException() => tr(context, 'Файл перемещён или удалён'),
        _ => folder ? tr(context, 'Не удалось открыть папку') : tr(context, 'Не удалось открыть файл'),
      };
      ScaffoldMessenger.of(context)..removeCurrentSnackBar()..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  String _receivedLocation(Activity item) {
    final path = item.path!;
    if (!path.startsWith('content://') && !c.isAndroid) return path;
    final relative = item.relative ?? path.split('/inbox/').last;
    final parts = relative.split('/')..removeLast();
    return [if (!path.startsWith('content://')) tr(context, 'Встроенная папка LinkInDrop'),
      if (!relative.startsWith('content://')) ...parts, item.name ?? item.title].join(' / ');
  }

  Future<void> _showActivity(Activity activity) => showDialog<void>(context: context,
    builder: (context) => AlertDialog(scrollable: true, title: Text(activity.name ?? activity.title),
      content: SizedBox(width: 480, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (activity.name != null) Text(activity.title),
        if (activity.detail.isNotEmpty) SelectableText(activity.detail),
        if (activity.isReceivedFile) ...[
          const SizedBox(height: 18),
          Text(tr(context, 'Расположение'), style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          SelectableText(_receivedLocation(activity)),
        ],
      ])),
      actions: [
        if (activity.error && activity.kind == null)
          TextButton(onPressed: _networkHelp, child: Text(tr(context, 'Проверить сеть'))),
        if (activity.isReceivedFile) ...[
          TextButton.icon(onPressed: () { Navigator.pop(context); _openFile(activity); },
            icon: const Icon(Icons.open_in_new_rounded), label: Text(tr(context, 'Открыть файл'))),
          TextButton.icon(onPressed: () { Navigator.pop(context); _openFile(activity, folder: true); },
            icon: const Icon(Icons.folder_open_rounded), label: Text(tr(context, 'Показать в папке'))),
        ],
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Закрыть'))),
      ]));

  Future<void> _forget(Peer peer) async {
    final yes = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text(tr(context, "Отключить {0}?", [peer.name])),
      content: Text(tr(context, "Доступ к файлам и буферу будет отозван. Для подключения понадобится новый код.")),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr(context, "Отмена"))),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(tr(context, "Отключить")))]));
    if (yes == true) await c.run(() => c.forget(peer));
  }

  int _page = 0;
  double _viewportWidth = 800;
  Color get mint => Theme.of(context).colorScheme.primary;
  Color get background => Theme.of(context).scaffoldBackgroundColor;
  Color get surface => Theme.of(context).colorScheme.surface;
  Color get subdued => Theme.of(context).colorScheme.onSurfaceVariant;
  bool get _compact => _viewportWidth < 700;

  void _navigate(int value) {
    if (_page == value) return;
    setState(() => _page = value);
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Widget _themeSwitch() => PopupMenuButton<String>(key: const ValueKey('theme-menu'), tooltip: tr(context, 'Тема'),
    initialValue: c.themePreference, position: PopupMenuPosition.under,
    onSelected: (value) => c.run(() => c.setAppearance(theme: value)),
    icon: Icon(switch (c.themePreference) { 'light' => Icons.light_mode_outlined, 'dark' => Icons.dark_mode_outlined, _ => Icons.brightness_auto_outlined }),
    itemBuilder: (context) => [for (final item in [('light', Icons.light_mode_outlined, 'Светлая'), ('dark', Icons.dark_mode_outlined, 'Тёмная'), ('system', Icons.brightness_auto_outlined, 'Как в системе')])
      PopupMenuItem(value: item.$1, child: Row(children: [Icon(item.$2, color: mint), const SizedBox(width: 12), Expanded(child: Text(tr(context, item.$3))),
        if (c.themePreference == item.$1) Icon(Icons.check_rounded, color: mint)]))]);

  Widget _brandHeader(bool compact) => Container(
    padding: EdgeInsets.symmetric(horizontal: compact ? 16 : 24, vertical: 12),
    decoration: BoxDecoration(border: Border(bottom: BorderSide(color: Theme.of(context).colorScheme.outlineVariant))),
    child: Row(children: [Image.asset('assets/icons/brand.png', width: 36, height: 36, semanticLabel: 'LinkInDrop'), const SizedBox(width: 10),
      Expanded(child: Text('LinkInDrop', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: -.6))),
      if (!compact) ...[const Icon(Icons.desktop_windows_outlined, size: 22), const SizedBox(width: 8),
        ConstrainedBox(constraints: const BoxConstraints(maxWidth: 260), child: TextButton(onPressed: _rename, child: Text(c.deviceName, maxLines: 1, overflow: TextOverflow.ellipsis))), const SizedBox(width: 16)],
      _themeSwitch(),
    ]));

  Widget _destination(int index, IconData icon, String label) => Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    child: TextButton(key: ValueKey('nav-$index'), style: TextButton.styleFrom(alignment: Alignment.centerLeft,
      foregroundColor: _page == index ? mint : subdued, backgroundColor: _page == index ? mint.withValues(alpha: .10) : null),
      onPressed: () => _navigate(index), child: Row(children: [Icon(icon), const SizedBox(width: 12), Expanded(child: Text(label))])));

  Widget _rail() => Container(width: 184, decoration: BoxDecoration(border: Border(right: BorderSide(color: Theme.of(context).colorScheme.outlineVariant))),
    child: Column(children: [const SizedBox(height: 16), _destination(0, Icons.file_upload_outlined, tr(context, 'Передача')),
      _destination(1, Icons.file_download_outlined, tr(context, 'Полученные')), _destination(2, Icons.devices_outlined, tr(context, 'Устройства')),
      const Spacer(), _destination(3, Icons.settings_outlined, tr(context, 'Настройки')), const SizedBox(height: 16)]));

  Widget _pageHeader(String title) => Text(title, style: TextStyle(fontSize: _compact ? 26 : 32, fontWeight: FontWeight.w700, letterSpacing: -.6));

  Widget _connectPanel({bool devices = false}) => ConnectionPanel(
    controller: c, showInvite: _showInvite, enterCode: _enterCode, scan: _scan,
    devices: devices, openBridge: _relaySettings);

  String _route(Peer peer) {
    if (!peer.online) return tr(context, 'Не в сети');
    final mode = peer.activeRelay ? tr(context, 'Через интернет')
      : peer.remoteHost == peer.connectionHost ? tr(context, 'VPN / удалённый адрес') : tr(context, 'Напрямую');
    return peer.latencyMs == null ? mode : '$mode${tr(context, " · {0} мс", [peer.latencyMs])}';
  }

  Widget _recipient() {
    final peer = c.selectedPeer;
    final multiple = c.peers.length > 1;
    final online = peer?.online == true;
    final color = online ? successColor(context) : subdued;
    final device = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(peer?.name ?? tr(context, 'Выберите устройство'), maxLines: 2, overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
      if (peer != null) ...[
        const SizedBox(height: 4),
        Row(children: [
          Icon(Icons.circle, size: 8, color: color), const SizedBox(width: 6),
          Flexible(child: Text(_route(peer), style: TextStyle(color: color, fontSize: 13))),
        ]),
      ],
    ]);
    final selector = multiple ? ChoiceField<String>(key: const ValueKey('recipient'),
      label: tr(context, 'Получатель'), showLabel: false, value: peer?.id,
      options: {for (final target in c.peers) target.id:
        '${target.name} · ${target.online ? tr(context, 'В сети') : tr(context, 'Не в сети')}'},
      icon: Icons.devices_outlined, selectedChild: device, onChanged: c.busy ? null : c.selectPeer)
      : Row(key: const ValueKey('recipient'), children: [
        Container(width: 48, height: 48, decoration: BoxDecoration(color: mint.withValues(alpha: .09),
          borderRadius: BorderRadius.circular(14)), child: Icon(Icons.devices_rounded, color: mint)),
        const SizedBox(width: 12), Expanded(child: device),
      ]);
    final browse = TextButton.icon(onPressed: c.node == null ? null : _browseFiles,
      icon: const Icon(Icons.folder_open_outlined), label: Text(peer == null ? tr(context, 'Файлы устройства') :
        tr(context, 'Открыть файлы {0}', [peer.name]), maxLines: 2, overflow: TextOverflow.ellipsis));
    return _panel(Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(tr(context, 'Получатель'), style: TextStyle(color: subdued, fontSize: 13, fontWeight: FontWeight.w500)),
      const SizedBox(height: 8),
      if (_compact || MediaQuery.textScalerOf(context).scale(16) > 20) ...[
        selector, const SizedBox(height: 4), Align(alignment: Alignment.centerLeft, child: browse),
      ] else Row(children: [Expanded(flex: 3, child: selector), const SizedBox(width: 12),
        Flexible(flex: 2, child: Align(alignment: Alignment.centerRight, child: browse))]),
      if (peer?.online == false) Text(tr(context, 'Файлы останутся в очереди и отправятся, когда устройство появится в сети.'),
        style: TextStyle(color: subdued, fontSize: 13)),
      if (peer?.online == false || peer?.relayOffer != null) ...[
        const Divider(height: 22), BridgeStatus(controller: c, onTap: _relaySettings),
      ],
    ]));
  }

  Future<void> _selectFolder() async {
    if (c.isAndroid) {
      final selected = await AndroidFolders().pick();
      if (selected == null) return;
      final path = await const MediaLibrary().exportFolder(selected['uri'] as String);
      if (path != null) await c.stageFiles([path]);
    } else {
      final selected = await getDirectoryPath();
      if (selected != null && mounted) await c.run(() => c.stageFiles([selected]));
    }
  }

  Future<void> _attachments() async {
    final next = await showModalBottomSheet<bool>(context: context, isScrollControlled: true, useSafeArea: true, showDragHandle: false,
      builder: (context) => AttachmentSheet(controller: c, pickFiles: _sendFiles, pickFolder: _selectFolder));
    if (next == true && mounted) await _composeMedia();
  }

  Future<void> _composeMedia() => showModalBottomSheet<void>(context: context, isScrollControlled: true, useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 620), builder: (context) => SizedBox(height: MediaQuery.sizeOf(context).height * .88,
      child: MediaComposer(controller: c, addFiles: () async { Navigator.pop(context); await _attachments(); })));

  Future<void> _pushClipboard() async {
    final before = c.activities.isEmpty ? null : c.activities.first;
    await c.run(c.pushClipboard);
    if (!mounted) return;
    final activity = c.activities.isEmpty ? null : c.activities.first;
    if (activity != null && activity != before && !activity.error) {
      ScaffoldMessenger.of(context)..removeCurrentSnackBar()..showSnackBar(SnackBar(
        duration: const Duration(seconds: 2),
        content: Row(children: [
          Icon(Icons.check_circle_outline_rounded, size: 20, color: Theme.of(context).colorScheme.onInverseSurface),
          const SizedBox(width: 10),
          Expanded(child: Text(activity.title)),
        ])));
    }
  }

  Widget _sourceRow(SelectedSource source) => Padding(padding: EdgeInsets.symmetric(vertical: 6), child: Row(children: [
    source.directory ? Container(width: 56, height: 56, decoration: BoxDecoration(color: mint.withValues(alpha: .08), borderRadius: BorderRadius.circular(10)),
      child: Icon(Icons.folder_outlined, color: mint)) : MediaThumbnail(path: source.path, name: source.name),
    SizedBox(width: 12), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(source.name, maxLines: 2, overflow: TextOverflow.ellipsis),
      Text(source.directory ? tr(context, "Папка со всем содержимым") : _fileSize(source.size), style: TextStyle(color: subdued, fontSize: 12)),
    ])), IconButton(tooltip: tr(context, "Убрать файл"), onPressed: c.busy || c.selection.sending ? null : () => c.run(() => c.removeSelected(source)), icon: Icon(Icons.close, size: 20)),
  ]));

  Widget _selectionPreview() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    const SizedBox(height: 20), SectionHeading(tr(context, 'К отправке')),
    Text('${c.selection.items.length} · ${_fileSize(c.selection.totalBytes)}${c.selection.hasDirectories ? tr(context, ' + папки') : ''}', style: TextStyle(color: subdued)),
    const SizedBox(height: 8), for (final source in c.selection.items) ...[InkWell(onTap: source.image || source.video ? _composeMedia : null, child: _sourceRow(source)), const Divider(height: 1)],
  ]);

  Widget _transferPage() {
    final disabled = c.busy || c.selection.loading || c.selection.sending;
    final peer = c.selectedPeer;
    final selected = c.selection.items.isNotEmpty;
    final canSendNow = !disabled && peer?.online == true;
    final text = OutlinedButton.icon(key: const ValueKey('compose-text'), onPressed: disabled ? null : _sendText,
      icon: const Icon(Icons.edit_note_rounded), label: Text(tr(context, 'Текст')));
    final clipboard = OutlinedButton.icon(key: const ValueKey('send-clipboard'),
      onPressed: canSendNow ? _pushClipboard : null, icon: const Icon(Icons.content_paste_go_rounded),
      label: Text(tr(context, 'Отправить буфер')));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _pageHeader(tr(context, 'Передача')), const SizedBox(height: 18),
      if (c.peers.isEmpty) _connectPanel() else _recipient(),
      const SizedBox(height: 16),
      if (c.isAndroid)
        if (!selected) FilledButton.icon(key: const ValueKey('attach'), onPressed: disabled ? null : _attachments,
          icon: const Icon(Icons.attach_file_rounded), label: Text(tr(context, 'Прикрепить')))
        else OutlinedButton.icon(key: const ValueKey('attach'), onPressed: disabled ? null : _attachments,
          icon: const Icon(Icons.add_rounded), label: Text(tr(context, 'Прикрепить')))
      else _dropZone(disabled),
      if (c.selection.loading) const Padding(padding: EdgeInsets.all(8), child: LinearProgressIndicator()),
      if (selected) ...[
        _selectionPreview(),
        const SizedBox(height: 12),
        Align(alignment: _compact ? Alignment.center : Alignment.centerRight, child: FilledButton.icon(
          key: const ValueKey('send-selection'), onPressed: disabled || peer == null ? null : () => c.run(c.sendSelection),
          icon: Icon(peer?.online == false ? Icons.schedule_rounded : Icons.send_rounded),
          label: Text(c.selection.sending ? tr(context, 'Добавляем в очередь…') :
            peer?.online == false ? tr(context, 'Добавить в очередь') :
            c.selection.hasDirectories ? tr(context, 'Передать выбранное') : trFiles(context, c.selection.items.length)))),
      ],
      const SizedBox(height: 10),
      if (c.peers.isNotEmpty)
        Row(children: [
          Expanded(child: Text(peer == null ? tr(context, 'Выберите устройство') :
            peer.online ? tr(context, 'Отправка сразу на {0}', [peer.name]) : tr(context, 'Для текста и буфера нужна связь с устройством'),
            style: TextStyle(color: subdued, fontSize: 13))),
          HelpButton(title: tr(context, 'Отправить буфер'),
            message: tr(context, 'Сразу отправляет текущий текст или изображение из буфера выбранному получателю. Для редактирования используйте «Текст».')),
        ]),
      ActionRow(flexes: const [2, 3], children: [text, clipboard]),
      const SizedBox(height: 20),
      if ((c.queue?.pending ?? 0) > 0) ...[_queue(), const SizedBox(height: 20)],
      _history(),
    ]);
  }

  Widget _receivedPage() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    _pageHeader(tr(context, 'Полученные')), const SizedBox(height: 24), ReceiveDestination(controller: c), const SizedBox(height: 16),
    SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, 'Разрешить приём файлов')),
      value: c.receiveFiles, onChanged: (value) => c.run(() => c.setSettings(filesReceiving: value))),
    const SizedBox(height: 24), _history(receivedOnly: true),
  ]);

  Widget _appearance() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    SectionHeading(tr(context, 'Оформление и язык')),
    ChoiceField<String>(label: tr(context, 'Тема'), value: c.themePreference, icon: Icons.palette_outlined,
      options: {'system': tr(context, 'Как в системе'), 'light': tr(context, 'Светлая'), 'dark': tr(context, 'Тёмная')},
      onChanged: (value) => c.run(() => c.setAppearance(theme: value))), const SizedBox(height: 16),
    ChoiceField<String>(label: tr(context, 'Язык'), value: c.languagePreference, icon: Icons.language_rounded,
      options: {'system': tr(context, 'Как в системе'), 'ru': 'Русский', 'en': 'English'}, onChanged: (value) => c.run(() => c.setAppearance(language: value))),
    const SizedBox(height: 12), ListTile(contentPadding: EdgeInsets.zero, title: Text(c.deviceName), subtitle: Text(tr(context, 'Имя устройства')),
      trailing: IconButton(tooltip: tr(context, 'Изменить имя'), onPressed: _rename, icon: const Icon(Icons.edit_outlined))),
  ]);

  @override
  Widget build(BuildContext context) => AnimatedBuilder(animation: c, builder: (context, _) => LayoutBuilder(builder: (context, constraints) {
    _viewportWidth = constraints.maxWidth;
    final compact = _compact;
    final sections = <Widget>[
      if (c.loading) Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator())),
      if (c.startupError != null) ...[Text(tr(context, 'Не удалось запустить соединение')), SizedBox(height: 12), SelectableText(c.startupError!)],
      if (!c.loading && c.startupError == null) ...[
        if (_page == 0) _transferPage(),
        if (_page == 1) _receivedPage(),
        if (_page == 2) ...[
          _pageHeader(tr(context, 'Устройства')), SizedBox(height: 20), _devices(), SizedBox(height: 24),
          _section(tr(context, 'Мои файлы и папки'), Icons.folder_shared_outlined, Column(children: [
            SwitchListTile(title: Text(tr(context, 'Разрешить доступ к моим файлам и папкам')),
              subtitle: Text(tr(context, 'Доступ только для привязанных устройств')), value: c.shareFiles,
              onChanged: (value) => c.setSettings(fileSharing: value)),
            Align(alignment: Alignment.centerLeft, child: OutlinedButton.icon(onPressed: _manageSharedFiles, icon: const Icon(Icons.folder_outlined), label: Text(tr(context, 'Выбрать файлы и папки')))),
          ])),
        ],
        if (_page == 3) ...[
          _pageHeader(tr(context, 'Настройки')), SizedBox(height: 20), _appearance(), Divider(height: 32),
          _section(tr(context, 'Общий буфер'), Icons.content_paste, _clipboard()), SizedBox(height: 16),
          _settings(), SizedBox(height: 16),
          BridgeStatus(controller: c, onTap: _relaySettings),
          const Divider(height: 32),
          ReliabilityPanel(controller: c, openFolder: (peer, folder) => _browseFiles(target: peer, initial: folder),
            onCheckUpdates: _checkingUpdate || _applyingUpdate || _pendingUpdate != null || _androidUpdateStep != null
              ? null : _checkUpdates),
        ],
      ],
    ];
    final content = SingleChildScrollView(key: PageStorageKey('home-scroll'), controller: _scroll,
      padding: EdgeInsets.fromLTRB(compact ? 18 : 36, compact ? 16 : 24, compact ? 18 : 36, 24),
      child: Align(alignment: Alignment.topCenter, heightFactor: 1, child: ConstrainedBox(constraints: BoxConstraints(maxWidth: 1280),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: sections))));
    return Scaffold(
      body: SafeArea(child: Column(children: [
        _brandHeader(compact),
        if (c.busy) LinearProgressIndicator(minHeight: 2) else SizedBox(height: 2),
        Expanded(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (!compact) _rail(),
          Expanded(child: Scrollbar(controller: _scroll, thumbVisibility: !compact, child: content)),
        ])),
      ])),
      bottomNavigationBar: compact ? NavigationBar(selectedIndex: _page, onDestinationSelected: _navigate, destinations: [
        NavigationDestination(icon: Icon(Icons.file_upload_outlined), label: tr(context, 'Передача')),
        NavigationDestination(icon: Icon(Icons.file_download_outlined), label: tr(context, 'Полученные')),
        NavigationDestination(icon: Icon(Icons.devices_outlined), label: tr(context, 'Устройства')),
        NavigationDestination(icon: Icon(Icons.settings_outlined), label: tr(context, 'Настройки')),
      ]) : null);
  }));

  Widget _devices() => _panel(Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Row(children: [Expanded(child: Text(tr(context, 'Мои устройства'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600))),
      _badge(tr(context, "{0} в сети", [c.onlineCount]), successColor(context))]),
    SizedBox(height: 18),
    for (final peer in c.peers) Padding(padding: EdgeInsets.only(bottom: 8), child: _device(peer)),
    _connectPanel(devices: true),
    if (c.node?.nearby.isNotEmpty == true) Padding(padding: EdgeInsets.only(top: 16),
      child: Text(tr(context, "Рядом: {0}", [c.node!.nearby.values.map((d) => d['name']).join(', ')]),
        style: TextStyle(color: subdued, fontSize: 12))),
    SizedBox(height: 12),
    TextButton.icon(onPressed: _networkHelp, icon: Icon(Icons.wifi_rounded),
      label: Text(tr(context, "Не получается подключиться?"))),
    if (Platform.isWindows) ...[
      Text(tr(context, "Windows запросит разрешение администратора. Доступ получит только LinkInDrop из локальной подсети."),
        style: TextStyle(color: subdued, fontSize: 12)),
      TextButton.icon(onPressed: c.busy ? null : () => c.run(c.configureNetwork),
        icon: Icon(Icons.settings_ethernet_rounded), label: Text(tr(context, "Разрешить локальные подключения"))),
    ],
  ]));

  Widget _device(Peer peer) {
    final tile = Container(decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(14),
      border: Border.all(color: _draggingPeer == peer.id || c.selectedPeer?.id == peer.id ? mint : Colors.transparent)),
      child: ListTile(onTap: () => c.selectPeer(peer.id),
        leading: Icon(Icons.devices_rounded, color: peer.online ? mint : subdued),
        title: Text(peer.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(_route(peer), style: TextStyle(color: peer.online ? successColor(context) : subdued)),
        trailing: PopupMenuButton<String>(onSelected: (value) {
          if (value == 'files') unawaited(_browseFiles(target: peer));
          if (value == 'forget') unawaited(_forget(peer));
          if (value == 'clipboard') unawaited(c.setPeerClipboard(peer, !peer.clipboardEnabled));
          if (value == 'address') unawaited(_remoteAddress(peer));
          if (value == 'incoming') unawaited(c.setIncomingFiles(peer, !peer.incomingFilesEnabled));
        }, itemBuilder: (_) => [
          PopupMenuItem(value: 'files', child: Text(tr(context, "Открыть файлы устройства"))),
          PopupMenuItem(value: 'clipboard', child: Text(peer.clipboardEnabled ? tr(context, "Отключить общий буфер") : tr(context, "Включить общий буфер"))),
          PopupMenuItem(value: 'incoming', child: Text(peer.incomingFilesEnabled ? tr(context, "Запретить приём файлов") : tr(context, "Разрешить приём файлов"))),
          PopupMenuItem(value: 'address', child: Text(tr(context, "Локальный / удалённый адрес"))),
          PopupMenuItem(value: 'forget', child: Text(tr(context, "Забыть устройство")))])));
    if (!Platform.isWindows && !Platform.isLinux) return tile;
    return DropTarget(onDragEntered: (_) => setState(() => _draggingPeer = peer.id),
      onDragExited: (_) => setState(() => _draggingPeer = null),
      onDragDone: (detail) {
        setState(() => _draggingPeer = null);
        c.selectPeer(peer.id);
        _navigate(0);
        unawaited(_dropFiles(detail.files.map((f) => f.path).toList()));
      }, child: tile);
  }

  Widget _clipboard() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, 'Отправлять изменения')),
      subtitle: Text(c.isAndroid ? tr(context, 'Пока приложение открыто') :
        tr(context, 'Работает и в трее. При обрыве связи повторяем отправку последней копии в течение минуты.')),
      value: c.autoClipboard, onChanged: (value) => c.run(() => c.setSettings(automatic: value))),
    SwitchListTile(contentPadding: EdgeInsets.zero, title: Text(tr(context, 'Принимать в буфер')),
      value: c.receiveClipboard, onChanged: (value) => c.run(() => c.setSettings(clipboardReceiving: value))),
  ]);

  Widget _history({bool receivedOnly = false}) => _panel(TransferHistory(
    key: ValueKey(receivedOnly), activities: c.activities, receivedOnly: receivedOnly,
    onDetails: _showActivity, onOpen: _openFile, onReveal: (item) => _openFile(item, folder: true),
  ));

  Future<void> _dropFiles(List<String> paths) async {
    final failure = tr(context, 'Не получилось');
    try { await c.stageFiles(paths); }
    catch (error) { c.record(Activity(failure, '$error', error: true)); }
  }

  Widget _dropZone(bool disabled) {
    final choose = c.selection.items.isEmpty ? FilledButton.icon(onPressed: disabled ? null : _sendFiles,
      icon: const Icon(Icons.note_add_outlined), label: Text(tr(context, 'Выбрать файлы')))
      : OutlinedButton.icon(onPressed: disabled ? null : _sendFiles,
          icon: const Icon(Icons.add_rounded), label: Text(tr(context, 'Выбрать файлы')));
    final folder = OutlinedButton.icon(onPressed: disabled ? null : _selectFolder,
      icon: const Icon(Icons.create_new_folder_outlined), label: Text(tr(context, 'Добавить папку')));
    final message = Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      Icon(Icons.file_upload_outlined, color: mint), const SizedBox(width: 10),
      Flexible(child: Text(_dropping ? tr(context, 'Отпустите, чтобы добавить') :
        tr(context, 'Перетащите сюда файлы или папки'), style: TextStyle(color: subdued))),
    ]);
    final content = AnimatedContainer(key: const ValueKey('file-drop-zone'), duration: const Duration(milliseconds: 150),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      decoration: BoxDecoration(color: mint.withValues(alpha: _dropping ? .13 : .035), borderRadius: BorderRadius.circular(12)),
      child: LayoutBuilder(builder: (context, constraints) {
        if (constraints.maxWidth < 740 || MediaQuery.textScalerOf(context).scale(14) > 17) {
          return Column(children: [message, const SizedBox(height: 14), ActionRow(children: [choose, folder])]);
        }
        return Row(children: [Expanded(child: message), const SizedBox(width: 14), choose, const SizedBox(width: 10), folder]);
      }));
    return DropTarget(onDragEntered: (_) => setState(() => _dropping = true), onDragExited: (_) => setState(() => _dropping = false),
      onDragDone: (detail) { setState(() => _dropping = false); unawaited(_dropFiles(detail.files.map((file) => file.path).toList())); },
      child: CustomPaint(foregroundPainter: _DropBorder(mint.withValues(alpha: _dropping ? 1 : .4)), child: content));
  }

  Widget _section(String title, IconData icon, Widget child) => _panel(Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
    SectionHeading(title, help: title == tr(context, 'Общий буфер') ? tr(context, 'Скопируйте здесь — вставьте на связанном устройстве. Приложение должно оставаться запущенным.') : null), child,
  ]));

  Widget _panel(Widget child) => Container(width: double.infinity, padding: EdgeInsets.all(_viewportWidth < 500 ? 12 : 16),
    decoration: BoxDecoration(color: surface, borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Theme.of(context).colorScheme.outlineVariant)), child: child);

  Widget _badge(String text, Color color) => Container(padding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: color.withValues(alpha: .08), borderRadius: BorderRadius.circular(30)),
    child: Text(text, style: TextStyle(color: color, fontSize: 12)));
}

class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});
  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  final controller = MobileScannerController();
  bool done = false;
  @override
  void dispose() { unawaited(controller.dispose()); super.dispose(); }
  @override
  Widget build(BuildContext context) => Scaffold(appBar: AppBar(title: Text(tr(context, "Сканировать код"))),
    body: MobileScanner(controller: controller, onDetect: (capture) {
      if (done) return;
      for (final barcode in capture.barcodes) {
        final value = barcode.rawValue;
        if (value != null && value.startsWith('linkindrop://pair/')) {
          done = true;
          Navigator.pop(context, value);
          break;
        }
      }
    }));
}


class _DropBorder extends CustomPainter {
  const _DropBorder(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)));
    final paint = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1;
    for (final metric in path.computeMetrics()) {
      for (double start = 0; start < metric.length; start += 12) { canvas.drawPath(metric.extractPath(start, start + 6), paint); }
    }
  }
  @override
  bool shouldRepaint(_DropBorder oldDelegate) => color != oldDelegate.color;
}
