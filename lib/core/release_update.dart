import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../l10n/messages.dart';
import 'release_info.dart';

const _publicKey = String.fromEnvironment('LINKINDROP_UPDATE_PUBLIC_KEY_B64');
const _installerLimit = 256 * 1024 * 1024;

bool get isInstalledWindowsApp =>
    Platform.isWindows &&
    File(
      p.join(p.dirname(Platform.resolvedExecutable), 'linkindrop-installed'),
    ).existsSync();
bool get hasDesktopUpdateKey => _publicKey.isNotEmpty;

String verifiedInstallerChecksum(
  RSAPublicKey key,
  Uint8List manifest,
  Uint8List signature,
  String filename,
) {
  if (!CryptoUtils.rsaVerify(key, manifest, signature)) {
    throw FormatException(
      localizeMessage("Подпись обновления не прошла проверку"),
    );
  }
  return _installerChecksum(manifest, filename);
}

String _installerChecksum(Uint8List manifest, String filename) {
  final match = RegExp(
    r'^([a-f0-9]{64})  ([^\r\n]+)\r?\n?$',
  ).firstMatch(utf8.decode(manifest));
  if (match == null || match[2] != filename) {
    throw FormatException(
      localizeMessage("Контрольная сумма обновления не совпала"),
    );
  }
  return match[1]!;
}

class ReleaseUpdatePackage {
  ReleaseUpdatePackage._(this.file, this.checksum);

  final File file;
  final String checksum;

  Future<void> verify() async {
    final digest = await sha256.bind(file.openRead()).first;
    if (digest.toString() != checksum) {
      throw FormatException(
        localizeMessage("Контрольная сумма обновления не совпала"),
      );
    }
  }

  Future<Process> launchWindowsInstaller() => Process.start(
    file.path,
    ['/S', '/UPDATEPID=$pid'],
    workingDirectory: file.parent.path,
    mode: ProcessStartMode.detached,
  );

  Future<void> discard() => file.parent.delete(recursive: true);
}

const _androidChannel = MethodChannel('linkindrop/system');

Future<bool> canInstallAndroidUpdate() async =>
    await _androidChannel.invokeMethod<bool>('canInstallAndroidUpdate') == true;

Future<bool> openAndroidUpdate(File file) async {
  final status = await _androidChannel.invokeMethod<String>(
    'openAndroidUpdate',
    {'path': file.path},
  );
  return switch (status) {
    'confirmation' => true,
    'permissionRequired' => false,
    _ => throw StateError(localizeMessage("Не удалось обновить LinkInDrop")),
  };
}

Future<ReleaseUpdatePackage> downloadReleaseUpdate(
  String url,
  UpdatePlatform platform,
) async {
  final uri = Uri.parse(url);
  final match = RegExp(
    r'^/resassance/LinkInDrop/releases/download/v(\d+\.\d+\.\d+)/([^/]+)$',
  ).firstMatch(uri.path);
  if (uri.scheme != 'https' ||
      uri.authority != 'github.com' ||
      uri.hasQuery ||
      uri.hasFragment ||
      match == null ||
      match[2] != platform.filename(match[1]!) ||
      compareVersions(match[1]!, appVersion) <= 0) {
    throw FormatException(localizeMessage("Недопустимый адрес обновления"));
  }
  final key = platform.needsDetachedSignature
      ? CryptoUtils.rsaPublicKeyFromPem(utf8.decode(base64.decode(_publicKey)))
      : null;
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  Directory? folder;
  try {
    Future<HttpClientResponse> fetch(String suffix) async {
      final request = await client
          .getUrl(uri.replace(path: '${uri.path}$suffix'))
          .timeout(const Duration(seconds: 15));
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          localizeMessage("Не удалось скачать обновление ({0})", [
            response.statusCode,
          ]),
        );
      }
      return response;
    }

    Stream<List<int>> limited(HttpClientResponse response, int limit) async* {
      var size = 0;
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        size += chunk.length;
        if (size > limit)
          throw FormatException(
            localizeMessage("Ответ сервера слишком большой"),
          );
        yield chunk;
      }
    }

    Future<Uint8List> read(String suffix) async {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in limited(await fetch(suffix), 4096)) {
        bytes.add(chunk);
      }
      return bytes.takeBytes();
    }

    final name = uri.pathSegments.last;
    final manifest = await read('.sha256');
    final checksum = key == null
        ? _installerChecksum(manifest, name)
        : verifiedInstallerChecksum(
            key,
            manifest,
            await read('.sha256.sig'),
            name,
          );
    final temporary = platform == UpdatePlatform.android
        ? await getTemporaryDirectory()
        : Directory.systemTemp;
    folder = await temporary.createTemp('LinkInDrop-update-');
    final package = ReleaseUpdatePackage._(
      File(p.join(folder.path, name)),
      checksum,
    );
    final response = await fetch('');
    if (response.contentLength > _installerLimit) {
      throw FormatException(localizeMessage("Ответ сервера слишком большой"));
    }
    final output = package.file.openWrite();
    try {
      await output
          .addStream(limited(response, _installerLimit))
          .timeout(const Duration(minutes: 10));
    } finally {
      client.close(force: true);
      await output.close();
    }
    await package.verify();
    return package;
  } catch (_) {
    if (folder != null) await folder.delete(recursive: true);
    rethrow;
  } finally {
    client.close(force: true);
  }
}
