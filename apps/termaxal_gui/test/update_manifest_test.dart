// Copyright (c) 2026 Termaxal Authors. All rights reserved.
// Use of this source code is governed by a proprietary license.

import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' as ed;
import 'package:flutter_test/flutter_test.dart';
import 'package:termaxal_gui/services/update_service.dart';

/// Seed [n; 32] — same throwaway keys as the Rust tests in
/// crates/termaxal-cli/src/update/manifest.rs.
Future<(String, ed.SimpleKeyPair)> testKey(int n) async {
  final kp = await ed.Ed25519().newKeyPairFromSeed(List.filled(32, n));
  final pub = await kp.extractPublicKey();
  return (base64.encode(pub.bytes), kp);
}

Future<Map<String, dynamic>> sign(List<int> payload, ed.SimpleKeyPair kp) async {
  final pub = await kp.extractPublicKey();
  final sig = await ed.Ed25519().sign([...utf8.encode('termaxal-update-manifest-v1\n'), ...payload], keyPair: kp);
  return {
    'payload': base64.encode(payload),
    'key_id': UpdateService.keyIdOf(pub.bytes),
    'signature': base64.encode(sig.bytes),
  };
}

Map<String, dynamic> manifest({String name = 'Termaxal-x86_64.AppImage', String sha = ''}) => {
      'schema': 1,
      'product': 'termaxal',
      'version': '0.1.11',
      'build': 70,
      'commit': 'abc1234',
      'channel': 'prerelease',
      'issued_at': 1,
      'artifacts': [
        {
          'name': name,
          'os': 'linux',
          'arch': 'x86_64',
          'kind': 'appimage',
          'size': 3,
          'sha256': sha.isEmpty ? 'a' * 64 : sha,
        },
      ],
    };

void main() {
  test('signature vector matches the Rust signer', () async {
    final (pub, kp) = await testKey(1);
    expect(pub, 'iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w=');
    final s = await sign(utf8.encode('{"hello":"termaxal"}'), kp);
    expect(s['key_id'], '34750f98bd59fcfc');
    expect(s['signature'], rustVectorSig);
  });

  test('verifies a signed manifest and pins it to the trusted key', () async {
    final (pub, kp) = await testKey(7);
    final signed = await sign(utf8.encode(jsonEncode(manifest())), kp);
    final rel = await UpdateService.verifySignedManifest(signed, keys: [pub]);
    expect(rel.version, '0.1.11');
    expect(rel.build, 70);
    expect(rel.artifacts.single.signature, 'ed25519:${signed['key_id']}');

    // Default trust list = the real release key: a test key must be rejected.
    expect(UpdateService.verifySignedManifest(signed), throwsA(isA<Exception>()));
  });

  test('rejects tampered payloads, foreign keys and unsafe names', () async {
    final (pub, kp) = await testKey(7);
    final (_, other) = await testKey(9);
    final signed = await sign(utf8.encode(jsonEncode(manifest())), kp);

    final tampered = Map<String, dynamic>.from(signed)
      ..['payload'] = base64.encode(utf8.encode(jsonEncode(manifest(sha: 'b' * 64))));
    expect(UpdateService.verifySignedManifest(tampered, keys: [pub]), throwsA(isA<Exception>()));

    final foreign = await sign(utf8.encode(jsonEncode(manifest())), other);
    foreign['key_id'] = signed['key_id']; // claiming the trusted id does not help
    expect(UpdateService.verifySignedManifest(foreign, keys: [pub]), throwsA(isA<Exception>()));

    final evil = await sign(utf8.encode(jsonEncode(manifest(name: '../../bin/sh'))), kp);
    expect(UpdateService.verifySignedManifest(evil, keys: [pub]), throwsA(isA<Exception>()));
  });

  test('download must match signed size and hash', () async {
    final dir = await Directory.systemTemp.createTemp('termaxal-upd');
    final f = File('${dir.path}/Termaxal-x86_64.AppImage')..writeAsBytesSync([0x7F, 0x45, 0x4C, 0x46]);
    final sha = (await UpdateService.computeFileSha256(f.path))!;
    ArtifactDef art(int size, String sha) => ArtifactDef(
        name: 'Termaxal-x86_64.AppImage', kind: 'appimage', size: size, sizeHuman: '', sha256: sha, url: '');
    await UpdateService.verifyDownload(f, art(4, sha));
    expect(UpdateService.verifyDownload(f, art(5, sha)), throwsA(isA<Exception>()));
    expect(UpdateService.verifyDownload(f, art(4, 'c' * 64)), throwsA(isA<Exception>()));
    dir.deleteSync(recursive: true);
  });

  test('release ordering: semver, then build number, never downgrade', () {
    expect(UpdateService.compareRelease('0.1.11', 1, '0.1.10', 99), greaterThan(0));
    expect(UpdateService.compareRelease('0.1.10', 70, '0.1.10', 64), greaterThan(0));
    expect(UpdateService.compareRelease('0.1.10', 64, '0.1.10', 64), 0);
    expect(UpdateService.compareRelease('0.1.9', 999, '0.1.10', 1), lessThan(0));
  });
}

const rustVectorSig = 'DAZzZIYMgx/Co+lRuKkgrNa5puIWjBgAFRzhuXIjK+MIOXDcwWUOUVl6+PU6ZYB5oRpToRa5ywqDuIkxMlJhCg==';
