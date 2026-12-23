import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/features/update/ed25519_verify.dart';
import 'package:u30air_app/features/update/update_service.dart';

class _FixedAdapter implements HttpClientAdapter {
  _FixedAdapter(this.body);
  final String body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      ResponseBody.fromString(
        body,
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );

  @override
  void close({bool force = false}) {}
}

Uint8List _hex(String s) => tryDecodeHex(s)!;

void main() {
  test('RFC 8032 Section 7.1 official Ed25519 test vectors', () {
    final vectors = [
      (
        'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a',
        '',
        'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155'
            '5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b',
      ),
      (
        '3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c',
        '72',
        '92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
            '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00',
      ),
      (
        'fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025',
        'af82',
        '6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac'
            '18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a',
      ),
      (
        'ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf',
        'ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a'
            '2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f',
        'dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b589'
            '09351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704',
      ),
    ];

    for (final (pubHex, msgHex, sigHex) in vectors) {
      final pub = _hex(pubHex);
      final msg = msgHex.isEmpty ? Uint8List(0) : _hex(msgHex);
      final sig = _hex(sigHex);
      expect(verifyEd25519(publicKey: pub, message: msg, signature: sig), isTrue);

      final bad = Uint8List.fromList(sig);
      bad[63] ^= 0x01;
      expect(verifyEd25519(publicKey: pub, message: msg, signature: bad), isFalse);
    }
  });

  test('verifies Python-signed Chinese manifest and rejects tampering/missing sig', () async {
    const pubKeyHex = '207a067892821e25d770f1fba0c47c11ff4b813e54162ece9eb839e076231ab6';
    const signedJson =
        '{"schemaVersion": 1, "appName": "U30Air", "version": "1.2.8", "buildNumber": 11, '
        '"minSupportedBuild": 1, "publishedAt": "2026-12-23T00:00:00Z", '
        '"releaseNotes": "1. 新增 Ed25519 签名校验\\n2. 补齐鸿蒙音频中断与常亮", '
        '"platforms": {"android": {"apks": {"arm64-v8a": {"url": '
        '"https://updates.example.test/app-updates/u30air-v1.2.8-b11-arm64-v8a.apk", '
        '"sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", '
        '"size": 1234567}}}}, "signature": {"alg": "ed25519", "sig": '
        '"5e9ef6ec70e3c3d52e52dc51d927517c026d0a9795fb3c2954277c1c89d520c8'
        '159a763b5ead3e4f9d47e49abb3852a4ea42443b87b475ee2cf2ef55ac623b05"}}';

    final uri = Uri.parse('https://updates.example.test/app-updates/manifest.json');
    final svc = AppUpdateService(
      dio: Dio()..httpClientAdapter = _FixedAdapter(signedJson),
      expectedManifestPublicKeyHex: pubKeyHex,
    );
    final manifest = await svc.fetchManifest(uri);
    expect(manifest.version, '1.2.8');
    expect(manifest.buildNumber, 11);

    // Tampered buildNumber must fail verification
    final tamperedMap = jsonDecode(signedJson) as Map<String, dynamic>;
    tamperedMap['buildNumber'] = 12;
    final svcTampered = AppUpdateService(
      dio: Dio()..httpClientAdapter = _FixedAdapter(jsonEncode(tamperedMap)),
      expectedManifestPublicKeyHex: pubKeyHex,
    );
    expect(
      () => svcTampered.fetchManifest(uri),
      throwsA(isA<UpdateVerificationException>()),
    );

    // Missing signature must fail when pubkey is configured
    final unsignedMap = Map<String, dynamic>.from(jsonDecode(signedJson) as Map)
      ..remove('signature');
    final svcUnsigned = AppUpdateService(
      dio: Dio()..httpClientAdapter = _FixedAdapter(jsonEncode(unsignedMap)),
      expectedManifestPublicKeyHex: pubKeyHex,
    );
    expect(
      () => svcUnsigned.fetchManifest(uri),
      throwsA(isA<UpdateVerificationException>()),
    );

    // Unsigned manifest allowed when no pubkey is configured
    final svcOpen = AppUpdateService(
      dio: Dio()..httpClientAdapter = _FixedAdapter(jsonEncode(unsignedMap)),
      expectedManifestPublicKeyHex: '',
    );
    final openManifest = await svcOpen.fetchManifest(uri);
    expect(openManifest.version, '1.2.8');
  });
}
