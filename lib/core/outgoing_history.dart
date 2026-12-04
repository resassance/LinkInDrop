import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../l10n/messages.dart';
import 'models.dart';
import 'transfer_queue.dart';

class OutgoingHistory {
  OutgoingHistory(this.directory);

  static const limit = 40;
  final Directory directory;
  final _entries = <_OutgoingTransfer>[];
  File get _file => File(p.join(directory.path, 'outgoing-history.json'));
  Iterable<Activity> get activities => _entries.map((entry) => entry.activity);

  static bool includes(TransferJob job) =>
      job.kind == 'upload' || job.kind == 'backup';

  Future<void> load(
    Iterable<TransferJob> newestJobsFirst,
    String Function(String) peerName,
  ) async {
    final ids = <String>{};
    try {
      if (await _file.exists()) {
        final values = jsonDecode(await _file.readAsString());
        if (values is List) {
          for (final value in values.whereType<Map<String, dynamic>>()) {
            if (_entries.length == limit) break;
            final entry = _OutgoingTransfer.fromJson(value);
            if (entry != null && ids.add(entry.id)) _entries.add(entry);
          }
        }
      }
    } on FileSystemException {
    } on FormatException {}

    var recovered = false;
    for (final job in newestJobsFirst) {
      if (_entries.length == limit) break;
      if (job.state != 'completed' || !includes(job) || !ids.add(job.id)) {
        continue;
      }
      final cached = p.join(
        directory.path,
        'activity-thumbnails',
        '${p.basename(job.id)}.jpg',
      );
      final preview = await File(cached).stat();
      final hasPreview = preview.type == FileSystemEntityType.file;
      _entries.add(
        _OutgoingTransfer(
          job.id,
          job.name,
          peerName(job.peerId),
          job.skipped,
          time: hasPreview ? preview.modified : null,
          thumbnail: hasPreview ? cached : null,
        ),
      );
      recovered = true;
    }
    if (recovered) await _save();
  }

  Future<({Activity current, Activity? previous})> remember(
    TransferJob job,
    String peerName,
    DateTime time,
    String? thumbnail,
  ) async {
    final entry = _OutgoingTransfer(
      job.id,
      job.name,
      peerName,
      job.skipped,
      time: time,
      thumbnail: thumbnail,
    );
    final index = _entries.indexWhere((previous) => previous.id == job.id);
    final previous = index < 0 ? null : _entries.removeAt(index).activity;
    _entries.insert(0, entry);
    if (_entries.length > limit) _entries.removeLast();
    await _save();
    return (current: entry.activity, previous: previous);
  }

  Future<void> _save() async {
    final temporary = File('${_file.path}.new');
    try {
      await temporary.writeAsString(jsonEncode(_entries), flush: true);
      await temporary.rename(_file.path);
    } on FileSystemException {}
  }
}

class _OutgoingTransfer {
  _OutgoingTransfer(
    this.id,
    this.name,
    this.recipient,
    this.skipped, {
    this.thumbnail,
    this.time,
  });

  final String id;
  final String name;
  final String recipient;
  final bool skipped;
  final String? thumbnail;
  final DateTime? time;

  late final Activity activity = Activity.outgoing(
    localizeMessage(skipped ? 'Файл пропущен получателем' : 'Файл отправлен'),
    '${localizeMessage('На {0}', [recipient])} · $name',
    name: name,
    thumbnailPath: thumbnail,
    time: time,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'recipient': recipient,
    'skipped': skipped,
    'thumbnail': thumbnail,
    'time': time?.toUtc().toIso8601String(),
  };

  static _OutgoingTransfer? fromJson(Map<String, dynamic> row) {
    final id = row['id'];
    final name = row['name'];
    final recipient = row['recipient'];
    final thumbnail = row['thumbnail'];
    final time = row['time'];
    if (id is! String || name is! String || recipient is! String) return null;
    return _OutgoingTransfer(
      id,
      name,
      recipient,
      row['skipped'] == true,
      thumbnail: thumbnail is String ? thumbnail : null,
      time: time is String ? DateTime.tryParse(time)?.toLocal() : null,
    );
  }
}
