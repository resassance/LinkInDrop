import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/controller.dart';
import '../core/models.dart';
import '../core/quick_bridge.dart';
import '../core/relay_transport.dart';
import '../l10n/app_strings.dart';
import 'design_system.dart';

class ConnectionPanel extends StatelessWidget {
  const ConnectionPanel({
    super.key,
    required this.controller,
    required this.showInvite,
    required this.enterCode,
    required this.scan,
    required this.openBridge,
    this.devices = false,
  });
  final BridgeController controller;
  final VoidCallback showInvite;
  final VoidCallback enterCode;
  final VoidCallback scan;
  final VoidCallback openBridge;
  final bool devices;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final colors = Theme.of(context).colorScheme;
    final primary = colors.primary;
    final first = c.peers.isEmpty;
    final actions = ActionRow(
      children: [
        FilledButton.icon(
          key: const ValueKey('show-invite'),
          onPressed: c.busy ? null : showInvite,
          icon: const Icon(Icons.qr_code_rounded),
          label: Text(first && !devices ? tr(context, 'Показать QR') : tr(context, 'Добавить')),
        ),
        if (c.isAndroid)
          OutlinedButton.icon(
            onPressed: c.busy ? null : scan,
            icon: const Icon(Icons.qr_code_scanner_rounded),
            label: Text(tr(context, 'Сканировать QR')),
          ),
        if (!c.isAndroid)
          OutlinedButton.icon(
            onPressed: c.busy ? null : enterCode,
            icon: const Icon(Icons.content_paste_rounded),
            label: Text(tr(context, 'Ввести код')),
          ),
      ],
    );
    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        actions,
        if (c.isAndroid)
          TextButton.icon(
            onPressed: c.busy ? null : enterCode,
            icon: const Icon(Icons.content_paste_rounded, size: 19),
            label: Text(tr(context, 'Ввести код')),
          ),
        if (c.pairingStage case final stage?)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(stage, style: TextStyle(color: primary)),
          ),
      ],
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color.alphaBlend(primary.withValues(alpha: .1), colors.surface), colors.surface],
        ),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (first) ...[
              _DeviceLink(online: c.node?.relayHost?.online == true),
              Text(
                tr(context, 'Связать устройства'),
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                tr(
                  context,
                  'Покажите QR на одном устройстве и отсканируйте на другом. В одной сети этого достаточно.',
                ),
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.onSurfaceVariant, height: 1.4),
              ),
              const SizedBox(height: 18),
            ],
            controls,
            const Divider(height: 24),
            BridgeStatus(controller: c, onTap: openBridge),
          ],
        ),
      ),
    );
  }
}

class _DeviceLink extends StatelessWidget {
  const _DeviceLink({required this.online});
  final bool online;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget device(IconData icon) => Container(
      width: 58,
      height: 58,
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: colors.primary.withValues(alpha: .23)),
        boxShadow: [
          BoxShadow(color: colors.primary.withValues(alpha: .09), blurRadius: 14, offset: const Offset(0, 6)),
        ],
      ),
      child: Icon(icon, color: colors.primary, size: 32),
    );
    return SizedBox(
      height: 94,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 230),
          child: Row(
            children: [
              device(Icons.laptop_rounded),
              Expanded(child: Container(height: 2, color: colors.primary.withValues(alpha: .4))),
              AnimatedContainer(
                duration: const Duration(milliseconds: 260),
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: online ? successColor(context) : colors.primary,
                ),
                child: Icon(
                  online ? Icons.public_rounded : Icons.sync_alt_rounded,
                  color: online ? colors.surface : colors.onPrimary,
                  size: 23,
                ),
              ),
              Expanded(child: Container(height: 2, color: colors.primary.withValues(alpha: .4))),
              device(Icons.phone_android_rounded),
            ],
          ),
        ),
      ),
    );
  }
}

class BridgeStatus extends StatelessWidget {
  const BridgeStatus({super.key, required this.controller, required this.onTap});
  final BridgeController controller;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final colors = Theme.of(context).colorScheme;
    final host = c.node?.relayHost;
    final ready = host?.online == true;
    final pending = c.relayAddress != null || c.hostingBridge;
    final offer = c.peers.where((peer) => peer.relayOffer != null).firstOrNull;
    final accent = ready
        ? successColor(context)
        : pending
        ? warningColor(context)
        : colors.primary;
    final title = ready
        ? (c.temporaryRelay ? tr(context, 'Временный мост готов') : tr(context, 'Мост готов'))
        : pending
        ? tr(context, 'Подключаем мост…')
        : tr(context, 'Связь через интернет');
    final subtitle = ready
        ? tr(context, 'Прямое соединение в приоритете')
        : !pending && offer != null
        ? tr(context, 'Есть предложение от {0}', [offer.name])
        : !pending
        ? tr(context, 'Для устройств в разных сетях')
        : switch (host?.failure) {
            'tls' => tr(context, 'Проверьте сертификат сервера'),
            'server' => [
              if (host?.statusCode != null) 'HTTP ${host!.statusCode}',
              tr(context, 'Сервер отклонил запрос. Повторяем…'),
            ].join(' · '),
            'network' => tr(context, 'Нет связи с сервером. Повторяем…'),
            _ => tr(context, 'Можно работать в локальной сети'),
          };
    return InkWell(
      key: const ValueKey('bridge-status'),
      borderRadius: BorderRadius.circular(14),
      onTap: c.busy ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(color: accent.withValues(alpha: .12), shape: BoxShape.circle),
              child: Icon(ready ? Icons.cloud_done_outlined : Icons.public_rounded, color: accent),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(fontWeight: FontWeight.w600, color: ready ? accent : colors.onSurface),
                  ),
                  const SizedBox(height: 2),
                  Text(subtitle, style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant)),
                ],
              ),
            ),
            Icon(Icons.chevron_right_rounded, color: colors.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

enum BridgeAction { temporary, stop, disable, save }

class BridgeDialog extends StatefulWidget {
  const BridgeDialog({super.key, required this.controller});
  final BridgeController controller;
  @override
  State<BridgeDialog> createState() => _BridgeDialogState();
}

class _BridgeDialogState extends State<BridgeDialog> {
  BridgeController get c => widget.controller;
  late final _text = TextEditingController(text: c.temporaryRelay ? '' : c.relayAddress);
  final _form = GlobalKey<FormState>();
  bool _advanced = false;
  late final bool _installed = c.canHostBridge && QuickBridge.executable != null;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: c, builder: (context, _) => _dialog(context));

  Widget _dialog(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final offer = c.peers.where((peer) => peer.relayOffer != null).firstOrNull;
    void submit(BridgeAction action, [String? address]) => Navigator.pop(context, (action, address));
    void save() {
      if (_form.currentState!.validate()) submit(BridgeAction.save, _text.text);
    }

    final showServer = _advanced || !c.canHostBridge || (c.relayAddress != null && !c.temporaryRelay);
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.all(16),
      title: Text(tr(context, 'Связь через интернет')),
      content: SizedBox(
        width: 430,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              tr(
                context,
                'Когда прямой связи нет, LinkInDrop сам переключится на мост. Оставьте приложение открытым на обоих устройствах.',
              ),
            ),
            if (c.relayAddress != null) ...[
              const SizedBox(height: 14),
              Text(
                Uri.parse(c.relayAddress!).host,
                style: TextStyle(color: colors.primary, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Text(
                c.node?.relayHost?.online == true
                    ? tr(context, 'Мост готов. Передайте код второму устройству.')
                    : tr(context, 'Повторное подключение выполняется автоматически.'),
              ),
              if (c.temporaryRelay)
                OutlinedButton(
                  onPressed: () => submit(BridgeAction.stop),
                  child: Text(tr(context, 'Остановить временный мост')),
                ),
            ],
            if (offer != null) ...[
              const Divider(height: 26),
              Text(
                tr(context, '{0} предлагает мост', [offer.name]),
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Text(Uri.parse(offer.relayOffer!).host),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: () => submit(BridgeAction.save, offer.relayOffer),
                child: Text(tr(context, 'Использовать этот мост')),
              ),
            ],
            if (c.canHostBridge && !c.temporaryRelay) ...[
              const Divider(height: 26),
              Text(tr(context, 'Без своего сервера'), style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(
                tr(
                  context,
                  'Временный мост через Cloudflare работает до выхода из приложения. При новом запуске адрес изменится.',
                ),
              ),
              const SizedBox(height: 12),
              if (_installed)
                FilledButton.icon(
                  key: const ValueKey('start-quick-bridge'),
                  onPressed: () => submit(BridgeAction.temporary),
                  icon: const Icon(Icons.bolt_rounded),
                  label: Text(tr(context, 'Запустить и показать QR')),
                )
              else ...[
                Text(
                  tr(context, 'Установите cloudflared и снова откройте LinkInDrop.'),
                  style: TextStyle(color: warningColor(context)),
                ),
                SelectableText(
                  Platform.isWindows
                      ? 'winget install --id Cloudflare.cloudflared'
                      : 'https://github.com/cloudflare/cloudflared/releases/latest',
                  style: TextStyle(color: colors.primary),
                ),
              ],
            ],
            if (!c.canHostBridge && !c.temporaryRelay && c.relayAddress == null) ...[
              const SizedBox(height: 12),
              Text(
                tr(
                  context,
                  'Есть компьютер? Запустите мост в LinkInDrop на нём, затем отсканируйте QR на телефоне.',
                ),
                style: TextStyle(color: colors.primary),
              ),
            ],
            if (!c.temporaryRelay) ...[
              const Divider(height: 26),
              if (!showServer)
                OutlinedButton.icon(
                  onPressed: () => setState(() => _advanced = true),
                  icon: const Icon(Icons.dns_outlined),
                  label: Text(tr(context, 'У меня есть адрес сервера')),
                )
              else ...[
                Form(
                  key: _form,
                  child: TextFormField(
                    controller: _text,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: TextInputType.url,
                    textInputAction: TextInputAction.done,
                    onFieldSubmitted: (_) => save(),
                    validator: (value) {
                      final hint = tr(context, 'Укажите домен или ссылку HTTPS / WSS');
                      try {
                        return normalizeRelayUrl(value ?? '').isEmpty ? hint : null;
                      } on FormatException {
                        return hint;
                      }
                    },
                    decoration: InputDecoration(
                      labelText: tr(context, 'Адрес сервера'),
                      hintText: 'relay.example.org',
                      errorMaxLines: 2,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton(onPressed: save, child: Text(tr(context, 'Подключить'))),
              ],
            ],
            const SizedBox(height: 14),
            Text(
              tr(context, 'Содержимое зашифровано. Оператор моста видит IP-адреса, время и объём трафика.'),
              style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
      actions: [
        if (c.relayAddress != null && !c.temporaryRelay)
          TextButton(
            onPressed: () => submit(BridgeAction.disable),
            child: Text(tr(context, 'Выключить мост')),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Закрыть'))),
      ],
    );
  }
}

class InviteDialog extends StatefulWidget {
  const InviteDialog({super.key, required this.controller, required this.host});
  final BridgeController controller;
  final String host;

  @override
  State<InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<InviteDialog> {
  late final node = widget.controller.node!;
  late PairInvite invite;
  late final Timer timer;
  bool copied = false;

  @override
  void initState() {
    super.initState();
    invite = node.invite(widget.host);
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (node.relayUrl != invite.relayUrl || (!node.hasInvite && invite.expiresAt.isAfter(DateTime.now()))) {
        if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
        return;
      }
      setState(() {});
    });
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final left = (invite.expiresAt.difference(DateTime.now()).inMilliseconds / 1000).ceil();
    final code = invite.encode();
    final ready = node.relayHost?.online == true;
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.all(12),
      title: Text(tr(context, 'Добавить устройство')),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (left > 0) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
                child: QrImageView(
                  data: code,
                  size: 276,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Color(0xff102453)),
                ),
              ),
              const SizedBox(height: 14),
              LinearProgressIndicator(value: left / 300, borderRadius: BorderRadius.circular(8)),
              const SizedBox(height: 8),
              Text(
                tr(context, 'Код действует ещё {0}', [
                  '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}',
                ]),
                style: TextStyle(color: colors.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              Text(
                invite.relayUrl == null
                    ? tr(context, 'Отсканируйте QR в общей сети или отправьте код на второе устройство.')
                    : ready
                    ? tr(context, 'Мост готов. Можно отправить код на устройство в другой сети.')
                    : tr(context, 'Для подключения из другой сети дождитесь готовности моста.'),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: code));
                  if (mounted) setState(() => copied = true);
                },
                icon: Icon(copied ? Icons.check : Icons.copy_rounded),
                label: Text(copied ? tr(context, 'Код скопирован') : tr(context, 'Скопировать код')),
              ),
              const SizedBox(height: 8),
              Text(
                tr(context, 'Отправляйте код только своим устройствам.'),
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 12),
              ),
            ] else ...[
              const Icon(Icons.timer_off_outlined, size: 48),
              const SizedBox(height: 12),
              Text(tr(context, 'Код истёк. Создайте новый')),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => setState(() {
                  node.cancelInvite();
                  invite = node.invite(widget.host);
                  copied = false;
                }),
                child: Text(tr(context, 'Обновить код')),
              ),
            ],
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Закрыть')))],
    );
  }
}

class CodeDialog extends StatefulWidget {
  const CodeDialog({super.key, this.initial = '', this.currentRelay});
  final String initial;
  final String? currentRelay;
  @override
  State<CodeDialog> createState() => _CodeDialogState();
}

class _CodeDialogState extends State<CodeDialog> {
  late final text = TextEditingController(text: widget.initial);
  String? error;
  PairInvite? invite;

  @override
  void initState() {
    super.initState();
    if (widget.initial.isNotEmpty) _parse();
  }

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  void _parse() {
    invite = null;
    error = null;
    if (text.text.trim().isEmpty) return;
    try {
      invite = PairInvite.parse(text.text);
    } on ExpiredInvite {
      error = 'Код истёк. Создайте новый';
    } on FormatException {
      error = 'Неверный код подключения';
    } on ArgumentError {
      error = 'Неверный код подключения';
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final relay = invite?.relayUrl;
    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.all(16),
      title: Text(tr(context, 'Подключиться')),
      content: SizedBox(
        width: 410,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.initial.isEmpty || invite == null) ...[
              TextField(
                controller: text,
                maxLines: 3,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (_) => setState(_parse),
                decoration: InputDecoration(
                  hintText: tr(context, 'Вставьте код с другого устройства'),
                  errorText: error == null ? null : tr(context, error!),
                  errorMaxLines: 2,
                ),
              ),
              TextButton.icon(
                onPressed: () async {
                  final value = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
                  if (!mounted) return;
                  text.text = value?.trim() ?? '';
                  setState(() {
                    _parse();
                    if (text.text.isEmpty) error = 'Буфер обмена пуст';
                  });
                },
                icon: const Icon(Icons.content_paste_rounded),
                label: Text(tr(context, 'Вставить из буфера')),
              ),
            ],
            if (invite case final device?) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.devices_rounded, color: colors.primary),
                  const SizedBox(width: 10),
                  Expanded(child: Text(device.name, style: Theme.of(context).textTheme.titleMedium)),
                ],
              ),
              const SizedBox(height: 8),
              if (relay != null) ...[
                Text(
                  tr(context, 'Мост через {0}', [Uri.parse(relay).host]),
                  style: TextStyle(color: colors.primary),
                ),
                if (!sameRelay(relay, widget.currentRelay))
                  Text(
                    tr(
                      context,
                      'После подключения этот мост будет использоваться для связи через интернет. Продолжайте, если доверяете серверу.',
                    ),
                  ),
              ] else
                Text(tr(context, 'Прямое соединение (LAN/VPN)')),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr(context, 'Отмена'))),
        FilledButton(
          onPressed: invite == null ? null : () => Navigator.pop(context, text.text.trim()),
          child: Text(tr(context, 'Подключиться')),
        ),
      ],
    );
  }
}
