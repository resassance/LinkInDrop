import 'package:flutter/material.dart';

import '../core/models.dart';
import '../l10n/app_strings.dart';
import 'design_system.dart';
import 'media_thumbnail.dart';

enum _Direction { all, received, sent }

class TransferHistory extends StatefulWidget {
  const TransferHistory({
    super.key,
    required this.activities,
    required this.receivedOnly,
    required this.onDetails,
    required this.onOpen,
    required this.onReveal,
  });

  final List<Activity> activities;
  final bool receivedOnly;
  final ValueChanged<Activity> onDetails;
  final ValueChanged<Activity> onOpen;
  final ValueChanged<Activity> onReveal;

  @override
  State<TransferHistory> createState() => _TransferHistoryState();
}

class _TransferHistoryState extends State<TransferHistory> {
  final _search = TextEditingController();
  _Direction _filter = _Direction.all;
  int _limit = 8;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final query = _search.text.trim().toLowerCase();
    final entries = widget.activities
        .where((item) => widget.receivedOnly ? item.isReceivedFile : item.kind != null || item.path != null)
        .toList();
    final filters =
        !widget.receivedOnly &&
        entries.any((a) => a.isReceivedFile) &&
        entries.any((a) => a.kind == 'upload');
    final items = entries.where((a) {
      if (filters && _filter == _Direction.received && !a.isReceivedFile) return false;
      if (filters && _filter == _Direction.sent && a.kind != 'upload') return false;
      return query.isEmpty ||
          [a.name, a.detail, a.relative].any((s) => s?.toLowerCase().contains(query) == true);
    }).toList();
    final errors = widget.activities.where((item) => item.error && item.kind == null).take(2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeading(tr(context, widget.receivedOnly ? 'Полученные файлы' : 'Последние передачи')),
        if (filters)
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final direction in _Direction.values)
                ChoiceChip(
                  key: ValueKey('history-${direction.name}'),
                  showCheckmark: false,
                  label: Text(switch (direction) {
                    _Direction.all => tr(context, 'Все'),
                    _Direction.received => tr(context, 'Входящие'),
                    _Direction.sent => tr(context, 'Исходящие'),
                  }),
                  selected: _filter == direction,
                  selectedColor: colors.primary.withValues(alpha: .12),
                  backgroundColor: colors.surface,
                  labelStyle: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: _filter == direction ? colors.primary : colors.onSurfaceVariant,
                  ),
                  side: BorderSide(
                    color: _filter == direction
                        ? colors.primary.withValues(alpha: .28)
                        : colors.outlineVariant,
                  ),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  onSelected: (_) => setState(() {
                    _filter = direction;
                    _limit = 8;
                  }),
                ),
            ],
          ),
        if (widget.receivedOnly && entries.isNotEmpty) ...[
          TextField(
            key: const ValueKey('received-search'),
            controller: _search,
            onChanged: (_) => setState(() => _limit = 8),
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: tr(context, 'Имя файла или устройства'),
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: tr(context, 'Сбросить поиск'),
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => setState(() {
                        _search.clear();
                        _limit = 8;
                      }),
                    ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Column(
              children: [
                Icon(
                  query.isNotEmpty
                      ? Icons.search_off_rounded
                      : widget.receivedOnly
                      ? Icons.inbox_outlined
                      : Icons.swap_horiz_rounded,
                  size: 36,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(height: 8),
                Text(
                  query.isNotEmpty
                      ? tr(context, 'Совпадений нет')
                      : widget.receivedOnly
                      ? tr(context, 'Пока нет полученных файлов')
                      : tr(context, 'Здесь появятся результаты передачи'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colors.onSurfaceVariant),
                ),
              ],
            ),
          ),
        for (final (index, item) in items.take(_limit).indexed) ...[
          if (index > 0) const Divider(height: 1),
          _HistoryRow(
            key: ObjectKey(item),
            item: item,
            onDetails: () => widget.onDetails(item),
            onOpen: () => widget.onOpen(item),
            onReveal: () => widget.onReveal(item),
          ),
        ],
        if (items.length > _limit)
          TextButton.icon(
            onPressed: () => setState(() => _limit += 8),
            icon: const Icon(Icons.expand_more_rounded),
            label: Text(tr(context, 'Показать ещё ({0})', [items.length - _limit])),
          ),
        if (!widget.receivedOnly && (!filters || _filter == _Direction.all))
          for (final activity in errors)
            ListTile(
              contentPadding: EdgeInsets.zero,
              onTap: () => widget.onDetails(activity),
              leading: Icon(Icons.error_outline_rounded, color: colors.error),
              title: Text(activity.title),
              subtitle: Text(activity.detail.split(tr(context, "\n\nПодробности:")).first),
            ),
      ],
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    super.key,
    required this.item,
    required this.onDetails,
    required this.onOpen,
    required this.onReveal,
  });
  final Activity item;
  final VoidCallback onDetails;
  final VoidCallback onOpen;
  final VoidCallback onReveal;

  String _time(BuildContext context, DateTime time) {
    final local = time.toLocal();
    final hour = MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(local),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    if (DateUtils.isSameDay(local, DateTime.now())) return hour;
    return '${MaterialLocalizations.of(context).formatShortDate(local)} · $hour';
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final colors = Theme.of(context).colorScheme;
      final compact = constraints.maxWidth < 560 || MediaQuery.textScalerOf(context).scale(14) > 18;
      final name = item.name ?? item.title;
      final path = item.thumbnailPath ?? item.path;
      final accent = item.error
          ? colors.error
          : item.isReceivedFile
          ? successColor(context)
          : colors.primary;
      final detail = item.detail.replaceFirst(' · $name', '').replaceFirst('$name · ', '');
      final metadata = [
        if (detail.isNotEmpty && detail != name) detail,
        if (item.size case final size?) stringsOf(context).size(size),
        if (item.time case final time?) _time(context, time),
      ];
      final summary = InkWell(
        onTap: onDetails,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              if (path != null)
                MediaThumbnail(path: path, name: item.name ?? path, size: 48)
              else
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: .09),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    item.error
                        ? Icons.error_outline_rounded
                        : item.kind == 'upload'
                        ? Icons.north_east_rounded
                        : Icons.content_paste_rounded,
                    color: accent,
                  ),
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    if (item.title != name) ...[
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(
                            item.error
                                ? Icons.error_outline_rounded
                                : item.isReceivedFile
                                ? Icons.south_west_rounded
                                : Icons.north_east_rounded,
                            size: 15,
                            color: accent,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              item.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: accent, fontSize: 13, fontWeight: FontWeight.w500),
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (metadata.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        metadata.join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
                      ),
                    ],
                  ],
                ),
              ),
              if (!item.isReceivedFile) Icon(Icons.chevron_right_rounded, color: colors.onSurfaceVariant),
            ],
          ),
        ),
      );
      if (!item.isReceivedFile) return summary;
      final style = TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        minimumSize: const Size(48, 44),
      );
      final actions = Wrap(
        spacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Tooltip(
            message: tr(context, 'Открыть файл'),
            child: TextButton.icon(
              key: const ValueKey('open-received-file'),
              style: style,
              onPressed: onOpen,
              icon: const Icon(Icons.open_in_new_rounded, size: 18),
              label: Text(tr(context, 'Открыть')),
            ),
          ),
          Tooltip(
            message: tr(context, 'Показать в папке'),
            child: TextButton.icon(
              key: const ValueKey('reveal-received-file'),
              style: style.copyWith(
                backgroundColor: WidgetStatePropertyAll(colors.primary.withValues(alpha: .09)),
              ),
              onPressed: onReveal,
              icon: const Icon(Icons.folder_open_rounded, size: 20),
              label: Text(compact ? tr(context, 'В папку') : tr(context, 'Показать в папке')),
            ),
          ),
        ],
      );
      if (compact) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [summary, actions, const SizedBox(height: 8)],
        );
      }
      return Row(
        children: [
          Expanded(child: summary),
          const SizedBox(width: 10),
          actions,
        ],
      );
    },
  );
}
