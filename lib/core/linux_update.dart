import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

File? get _runningImage {
  if (!Platform.isLinux) return null;
  final image = Platform.environment['APPIMAGE'];
  final appdir = Platform.environment['APPDIR'];
  if (image == null ||
      appdir == null ||
      !p.isAbsolute(image) ||
      !p.isAbsolute(appdir) ||
      !p.isWithin(appdir, Platform.resolvedExecutable)) {
    return null;
  }
  try {
    if (FileSystemEntity.typeSync(image, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final file = File(image);
    final handle = file.openSync();
    try {
      final header = handle.readSync(11);
      return header.length == 11 &&
              header[8] == 65 &&
              header[9] == 73 &&
              header[10] == 2
          ? file
          : null;
    } finally {
      handle.closeSync();
    }
  } on FileSystemException {
    return null;
  }
}

bool get isRunningAppImage => _runningImage != null;

String? get runningAppImagePath => _runningImage?.path;

bool get appImageUsesExtraction =>
    Platform.environment['APPIMAGE_EXTRACT_AND_RUN'] == '1' ||
    p
        .basename(Platform.environment['APPDIR'] ?? '')
        .startsWith('appimage_extracted_');

String appImageDesktopExec(String path, {bool extractAndRun = false}) {
  final quoted = path
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll(r'$', r'\$')
      .replaceAll('`', r'\`')
      .replaceAll('%', '%%');
  final escaped = quoted
      .replaceAll(r'\', r'\\')
      .replaceAll('\t', r'\t')
      .replaceAll('\r', r'\r')
      .replaceAll('\n', r'\n');
  return extractAndRun ? '"$escaped" --appimage-extract-and-run' : '"$escaped"';
}

Future<bool> migrateAppImageAutostart(File entry, String command) async {
  final type = await FileSystemEntity.type(entry.path, followLinks: false);
  if (type != FileSystemEntityType.file) {
    return type == FileSystemEntityType.link;
  }
  final previous = await entry.readAsString();
  final disabled = RegExp(
    r'^[ \t]*(?:Hidden[ \t]*=[ \t]*true|X-GNOME-Autostart-enabled[ \t]*=[ \t]*false)[ \t]*\r?$',
    multiLine: true,
    caseSensitive: false,
  );
  if (disabled.hasMatch(previous)) return false;
  final owned = RegExp(
    r'^Comment=LinkInDrop startup script\r?$',
    multiLine: true,
  );
  if (!owned.hasMatch(previous)) return true;
  final current = previous.replaceFirst(
    RegExp(r'^Exec=[^\r\n]*', multiLine: true),
    'Exec=$command',
  );
  if (current == previous) return true;
  final stage = await entry.parent.createTemp('.linkindrop-autostart-');
  try {
    final staged = await File(
      p.join(stage.path, 'entry.desktop'),
    ).writeAsString(current, flush: true);
    if (!await entry.exists()) return false;
    if (await entry.readAsString() == previous) await staged.rename(entry.path);
    return true;
  } finally {
    await stage.delete(recursive: true);
  }
}

Future<Process> launchAppImageUpdate(
  File verifiedAsset, {
  String? expectedChecksum,
}) {
  final image = _runningImage;
  if (image == null) {
    throw StateError('LinkInDrop is not running from an AppImage');
  }
  return launchAppImageReplacement(
    image,
    verifiedAsset,
    parentPid: pid,
    expectedChecksum: expectedChecksum,
  );
}

@visibleForTesting
Future<Process> launchAppImageReplacement(
  File current,
  File verifiedAsset, {
  required int parentPid,
  String? expectedChecksum,
}) async {
  final process = await File('/proc/$parentPid/stat').readAsString();
  final start = process.substring(process.lastIndexOf(') ') + 2).split(' ')[19];
  final stage = await current.parent.createTemp('.linkindrop-update-');
  try {
    final replacement = await verifiedAsset.copy(
      p.join(stage.path, 'replacement'),
    );
    if (expectedChecksum != null &&
        (await sha256.bind(replacement.openRead()).first).toString() !=
            expectedChecksum) {
      throw const FormatException('The staged AppImage checksum did not match');
    }
    final mode = FileStat.statSync(current.path).mode & 0x1FF | 0x40;
    final chmod = await Process.run('/bin/chmod', [
      mode.toRadixString(8),
      replacement.path,
    ]);
    if (chmod.exitCode != 0) {
      throw FileSystemException(
        'Could not make the AppImage executable',
        replacement.path,
      );
    }
    final originalDirectory = Platform.environment['OWD'];
    final workdir =
        originalDirectory != null &&
            p.isAbsolute(originalDirectory) &&
            Directory(originalDirectory).existsSync()
        ? originalDirectory
        : current.parent.path;
    final updater = await Process.start(
      '/bin/sh',
      [
        '-c',
        _replaceImage,
        'linkindrop-update',
        current.path,
        stage.path,
        '$parentPid',
        start,
      ],
      workingDirectory: workdir,
      environment: appImageUsesExtraction
          ? const {'APPIMAGE_EXTRACT_AND_RUN': '1'}
          : null,
      mode: ProcessStartMode.detached,
    );
    final ready = File(p.join(stage.path, 'ready'));
    for (var attempt = 0; attempt < 40; attempt++) {
      if (await ready.exists()) return updater;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    updater.kill();
    throw const ProcessException(
      '/bin/sh',
      [],
      'The AppImage updater did not start',
    );
  } catch (_) {
    if (await stage.exists()) await stage.delete(recursive: true);
    rethrow;
  }
}

const _replaceImage = r'''
set -eu
image=$1
stage=$2
parent=$3
parent_start=$4
candidate=$stage/replacement
previous=$stage/previous
ready=0
installed=0
new_pid=
unset APPIMAGE APPDIR ARGV0 OWD

process_start() {
  IFS= read -r line 2>/dev/null < "/proc/$1/stat" || return 1
  set -- ${line##*) }
  [ "$1" != Z ] && printf '%s\n' "${20}"
}

finish() {
  if [ "$ready" -eq 1 ] && [ "$installed" -eq 0 ]; then
    if [ -n "$new_pid" ]; then kill "$new_pid" 2>/dev/null || true; fi
    if [ ! -e "$candidate" ] && [ -f "$previous" ]; then
      mv -fT -- "$previous" "$image" || return
    fi
    "$image" 9<&- &
  fi
  rm -rf -- "$stage"
}

trap finish EXIT
trap 'exit 1' HUP INT TERM
directory=${image%/*}
exec 9<"${directory:-/}"
flock -n 9
: > "$stage/ready"

checks=0
while [ "$(process_start "$parent")" = "$parent_start" ]; do
  checks=$((checks + 1))
  [ "$checks" -lt 120 ] || exit 1
  sleep 1
done

ready=1
ln -- "$image" "$previous" || cp -p -- "$image" "$previous"
mv -fT -- "$candidate" "$image"
"$image" 9<&- &
new_pid=$!
sleep 2
[ -n "$(process_start "$new_pid")" ] || exit 1
installed=1
''';
