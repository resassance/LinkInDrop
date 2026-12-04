import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkindrop/core/release_info.dart';
import 'package:linkindrop/core/release_update.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Windows updates select stable releases and require all three assets', () {
    const name = 'linkindrop-2.0.0-windows-x64-setup.exe';
    final releases = [
      {'tag_name': 'v2.2.0', 'draft': true},
      {'tag_name': 'v2.1.0-beta.1', 'prerelease': true},
      {
        'tag_name': 'v2.0.0',
        'assets': [
          {'name': name},
          {'name': '$name.sha256'},
        ],
      },
    ];
    final incomplete = selectRelease(
      releases,
      installedVersion: '1.0.1',
      stableOnly: true,
    )!;
    expect(incomplete['version'], 'v2.0.0');
    expect(incomplete['installer'], isNull);
    (releases.last['assets'] as List).add({'name': '$name.sha256.sig'});
    final signed = selectRelease(
      releases,
      installedVersion: '1.0.1',
      stableOnly: true,
    )!;
    expect(
      signed['installer'],
      'https://github.com/resassance/LinkInDrop/releases/download/v2.0.0/$name',
    );
  });

  test(
    'Linux and Android select the matching package and verification files',
    () {
      const linux = 'linkindrop-2.0.0-linux-x64.AppImage';
      const android = 'linkindrop-2.0.0-android.apk';
      final assets = [
        linux,
        '$linux.sha256',
        android,
        '$android.sha256',
      ].map((name) => {'name': name}).toList();
      final entries = [
        {'tag_name': 'v2.0.0', 'assets': assets},
      ];
      Map<String, String> select(UpdatePlatform platform) => selectRelease(
        entries,
        installedVersion: '1.0.1',
        stableOnly: true,
        platform: platform,
      )!;

      expect(
        select(UpdatePlatform.android)['installer'],
        endsWith('/$android'),
      );
      expect(select(UpdatePlatform.linux)['installer'], isNull);
      assets.add({'name': '$linux.sha256.sig'});
      expect(select(UpdatePlatform.linux)['installer'], endsWith('/$linux'));
      expect(select(UpdatePlatform.windows)['installer'], isNull);
    },
  );

  test('the signed checksum is bound to the expected installer filename', () {
    final keys = CryptoUtils.generateRSAKeyPair();
    final publicKey = keys.publicKey as RSAPublicKey;
    final privateKey = keys.privateKey as RSAPrivateKey;
    const name = 'linkindrop-2.0.0-windows-x64-setup.exe';
    final hash = 'a' * 64;
    final manifest = Uint8List.fromList(utf8.encode('$hash  $name\n'));
    final signature = CryptoUtils.rsaSign(privateKey, manifest);

    expect(
      verifiedInstallerChecksum(publicKey, manifest, signature, name),
      hash,
    );
    expect(
      () => verifiedInstallerChecksum(
        publicKey,
        manifest,
        signature,
        'linkindrop-2.1.0-windows-x64-setup.exe',
      ),
      throwsFormatException,
    );
    manifest[0] = 'b'.codeUnitAt(0);
    expect(
      () => verifiedInstallerChecksum(publicKey, manifest, signature, name),
      throwsFormatException,
    );
  });

  test(
    'Android handoff distinguishes permission settings from confirmation',
    () async {
      const channel = MethodChannel('linkindrop/system');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final apk = File(
        '/cache/LinkInDrop-update-test/linkindrop-2.0.0-android.apk',
      );
      var permitted = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'canInstallAndroidUpdate') return permitted;
        expect(call.method, 'openAndroidUpdate');
        expect(call.arguments, {'path': apk.path});
        return permitted ? 'confirmation' : 'permissionRequired';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      expect(await canInstallAndroidUpdate(), isFalse);
      expect(await openAndroidUpdate(apk), isFalse);
      permitted = true;
      expect(await canInstallAndroidUpdate(), isTrue);
      expect(await openAndroidUpdate(apk), isTrue);
    },
  );
}
