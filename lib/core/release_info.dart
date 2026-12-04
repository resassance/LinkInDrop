import '../l10n/messages.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

const appVersion = '1.0.2';

enum UpdatePlatform {
  windows('windows-x64-setup.exe'),
  linux('linux-x64.AppImage'),
  android('android.apk');

  const UpdatePlatform(this.suffix);
  final String suffix;
  bool get needsDetachedSignature => this != android;
  String filename(String version) => 'linkindrop-$version-$suffix';
}

final _versionPattern = RegExp(r'^v?([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$');

int compareVersions(String a, String b) {
  final x = _versionPattern.firstMatch(a), y = _versionPattern.firstMatch(b);
  if (x == null || y == null) return x == null ? (y == null ? 0 : -1) : 1;
  for (var i = 1; i <= 3; i++) {
    final d = int.parse(x[i]!).compareTo(int.parse(y[i]!));
    if (d != 0) return d;
  }
  final preX = x[4], preY = y[4];
  if (preX == null || preY == null) return preX == null ? (preY == null ? 0 : 1) : -1;
  final left = preX.split('.'), right = preY.split('.');
  for (var i = 0; i < left.length && i < right.length; i++) {
    final l = int.tryParse(left[i]), r = int.tryParse(right[i]);
    final d = l != null && r != null ? l.compareTo(r) : l != null ? -1 : r != null ? 1 : left[i].compareTo(right[i]);
    if (d != 0) return d;
  }
  return left.length.compareTo(right.length);
}

Map<String, String>? selectRelease(List<dynamic> entries, {
  required String installedVersion, bool stableOnly = false,
  UpdatePlatform platform = UpdatePlatform.windows,
}) {
  final releases = entries.whereType<Map>().where((release) {
    final tag = release['tag_name'];
    if (release['draft'] == true || tag is! String || !tag.startsWith('v')) return false;
    final version = _versionPattern.firstMatch(tag);
    return version != null && (!stableOnly || (release['prerelease'] != true && version[4] == null));
  }).toList()..sort((a, b) => compareVersions(b['tag_name'] as String, a['tag_name'] as String));
  if (releases.isEmpty) return null;
  final release = releases.first;
  final tag = release['tag_name'] as String;
  if (compareVersions(tag, installedVersion) <= 0) return null;
  final name = platform.filename(tag.substring(1));
  final rawAssets = release['assets'];
  final assets = rawAssets is List ? rawAssets.whereType<Map>().map((asset) => asset['name']).toSet() : const <Object?>{};
  const base = 'https://github.com/resassance/LinkInDrop/releases';
  return {
    'version': tag,
    'url': '$base/tag/$tag',
    if (assets.containsAll([name, '$name.sha256', if (platform.needsDetachedSignature) '$name.sha256.sig']))
      'installer': '$base/download/$tag/$name',
  };
}

Future<Map<String, String>?> checkRelease(UpdatePlatform platform) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    return await (() async {
      final request = await client.getUrl(Uri.parse('https://api.github.com/repos/resassance/LinkInDrop/releases?per_page=30'));
      request.headers.set(HttpHeaders.userAgentHeader, 'LinkInDrop/$appVersion');
      request.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final response = await request.close();
      if (response.statusCode != 200) throw HttpException(localizeMessage("Не удалось проверить обновления: {0}", [response.statusCode]));
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length > 2 * 1024 * 1024) throw FormatException(localizeMessage("Ответ сервера слишком большой"));
      }
      return selectRelease(jsonDecode(utf8.decode(bytes)) as List,
        installedVersion: appVersion, stableOnly: true, platform: platform);
    })().timeout(const Duration(seconds: 20));
  } finally { client.close(force: true); }
}

Future<void> openRelease(String url) async {
  final uri = Uri.parse(url);
  if (uri.scheme != 'https' || uri.host != 'github.com' || !uri.path.startsWith('/resassance/LinkInDrop/releases/')) throw const FormatException('Invalid release URL');
  if (Platform.isAndroid) {
    await const MethodChannel('linkindrop/system').invokeMethod<void>('openRelease', {'url': url});
  } else {
    final result = Platform.isWindows
      ? await Process.run('rundll32.exe', ['url.dll,FileProtocolHandler', url])
      : await Process.run('xdg-open', [url]);
    if (result.exitCode != 0) throw StateError(localizeMessage("Откройте {0} в браузере", [url]));
  }
}
