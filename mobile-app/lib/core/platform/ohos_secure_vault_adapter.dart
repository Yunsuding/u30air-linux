import 'dart:async';

import 'package:flutter/services.dart';

import 'platform_adapters.dart';

/// HarmonyOS NEXT 7.0 `SecureVault` backed directly by the registered
/// `flutter_secure_storage_ohos` native plugin channel.
///
/// Standard `flutter_secure_storage` 9.2.4 lacks an `ohos` branch in
/// `_selectOptions()` and throws `UnsupportedError('unsupported_platform')`.
/// Calling the native channel directly keeps Android/iOS pub dependencies
/// unchanged while ensuring full encrypted persistence on HarmonyOS NEXT.
class OhosMethodChannelSecureVaultAdapter implements SecureVault {
  OhosMethodChannelSecureVaultAdapter({MethodChannel? channel})
      : _channel = channel ?? defaultChannel;

  static const MethodChannel defaultChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  /// Matches `OhosOptions.defaultOptions.toMap()` in
  /// `flutter_secure_storage_ohos-1.0.0`.
  static const Map<String, String> defaultOptions = {
    'encryptedSharedPreferences': 'false',
    'resetOnError': 'false',
    'ohosKeyCipherAlgorithm': 'RSA_ECB_PKCS1Padding',
    'ohosStorageCipherAlgorithm': 'AES_CBC_PKCS7Padding',
    'sharedPreferencesName': '',
    'preferencesKeyPrefix': '',
  };

  final MethodChannel _channel;
  Future<void> _tail = Future<void>.value();

  /// Serializes all native storage calls so cold-start RSA/AES key generation
  /// in `StorageCipher18Implementation.ets` never races across concurrent calls.
  Future<T> _serialized<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    final prev = _tail;
    _tail = prev.then((_) async {
      try {
        final result = await op();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<String?> _read(String key) => _serialized(() async {
        final value = await _channel.invokeMethod<String>(
          'read',
          <String, dynamic>{
            'key': key,
            'options': defaultOptions,
          },
        );
        if (value == null || value.isEmpty) return null;
        return value;
      });

  Future<void> _write(String key, String value) => _serialized(() async {
        if (value.isEmpty) {
          // Avoid HarmonyOS AES128|CBC|PKCS7 doFinalSync failure on empty input.
          await _channel.invokeMethod<void>(
            'delete',
            <String, dynamic>{
              'key': key,
              'options': defaultOptions,
            },
          );
          return;
        }
        await _channel.invokeMethod<void>(
          'write',
          <String, dynamic>{
            'key': key,
            'value': value,
            'options': defaultOptions,
          },
        );
      });

  Future<void> _delete(String key) => _serialized(() async {
        await _channel.invokeMethod<void>(
          'delete',
          <String, dynamic>{
            'key': key,
            'options': defaultOptions,
          },
        );
      });

  @override
  Future<String?> readToken(String deviceId) => _read('u30_tok_$deviceId');

  @override
  Future<void> writeToken(String deviceId, String token) =>
      _write('u30_tok_$deviceId', token);

  @override
  Future<void> deleteToken(String deviceId) => _delete('u30_tok_$deviceId');

  @override
  Future<String?> readMetadata(String key) => _read('u30_m_$key');

  @override
  Future<void> writeMetadata(String key, String value) =>
      _write('u30_m_$key', value);

  @override
  Future<String?> readSecret(String key) => _read('u30_sec_$key');

  @override
  Future<void> writeSecret(String key, String value) =>
      _write('u30_sec_$key', value);

  @override
  Future<void> deleteSecret(String key) => _delete('u30_sec_$key');
}
