import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import '../../core/config/app_build_info.dart';
import 'ed25519_verify.dart';
import 'update_models.dart';

class UpdateVerificationException implements Exception {
  const UpdateVerificationException(this.message);
  final String message;

  @override
  String toString() => message;
}

class AppUpdateService {
  AppUpdateService({
    Dio? dio,
    String? expectedManifestPublicKeyHex,
  })  : _expectedManifestPublicKeyHex = (expectedManifestPublicKeyHex ??
                AppBuildInfo.defaultUpdateManifestPubKey)
            .trim(),
        _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 12),
                receiveTimeout: const Duration(seconds: 60),
                sendTimeout: const Duration(seconds: 12),
                followRedirects: false,
                validateStatus: (code) => code != null && code >= 200 && code < 400,
              ),
            );

  static const int maxManifestBytes = 256 * 1024;
  static const int maxApkBytes = 256 * 1024 * 1024;

  final Dio _dio;
  final String _expectedManifestPublicKeyHex;

  Future<Response<T>> _getSameOrigin<T>(
    Uri initialUri, {
    required ResponseType responseType,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
    int maxRedirects = 2,
    Map<String, String>? headers,
  }) async {
    var current = initialUri;
    for (var hop = 0; hop <= maxRedirects; hop++) {
      final resp = await _dio.getUri<T>(
        current,
        cancelToken: cancelToken,
        onReceiveProgress: onReceiveProgress,
        options: Options(
          responseType: responseType,
          followRedirects: false,
          headers: headers,
          validateStatus: (code) => code != null && code >= 200 && code < 400,
        ),
      );
      final code = resp.statusCode ?? 0;
      if (code >= 300 && code < 400) {
        final location = resp.headers.value('location');
        if (location == null || location.isEmpty) {
          throw const UpdateVerificationException('更新源重定向缺少目标地址');
        }
        final next = current.resolve(location);
        if (!isSameOriginHttps(initialUri, next)) {
          throw const UpdateVerificationException('已拒绝跨源或非 HTTPS 重定向');
        }
        current = next;
        continue;
      }
      return resp;
    }
    throw const UpdateVerificationException('更新源重定向次数过多');
  }

  Future<UpdateManifest> fetchManifest(Uri manifestUri) async {
    final resp = await _getSameOrigin<List<int>>(
      manifestUri,
      responseType: ResponseType.bytes,
      headers: const {'Accept': 'application/json', 'Cache-Control': 'no-cache'},
    );
    final bytes = resp.data ?? const <int>[];
    if (bytes.isEmpty) {
      throw const FormatException('更新清单内容为空');
    }
    if (bytes.length > maxManifestBytes) {
      throw const FormatException('更新清单体积超出安全上限');
    }
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw const FormatException('更新清单 JSON 根节点必须是对象');
    }
    final map = Map<String, dynamic>.from(decoded);
    if (_expectedManifestPublicKeyHex.isNotEmpty) {
      final ok = verifySignedManifestJson(
        manifest: map,
        publicKeyHex: _expectedManifestPublicKeyHex,
      );
      if (!ok) {
        throw const UpdateVerificationException('更新清单签名校验失败，已拒绝本次更新');
      }
    }
    return UpdateManifest.fromJson(map);
  }

  Future<String> downloadAndVerifyApk({
    required Uri manifestUri,
    required UpdateArtifact artifact,
    required String cacheDir,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (!isValidSha256Hex(artifact.sha256)) {
      throw const UpdateVerificationException('安装包缺少有效的 SHA-256 校验值');
    }
    if (!isSafeArtifactUrl(manifestUri, artifact.url)) {
      throw const UpdateVerificationException('已拒绝非同源或非 HTTPS 下载地址');
    }
    if (artifact.sizeBytes <= 0 || artifact.sizeBytes > maxApkBytes) {
      throw const UpdateVerificationException('安装包大小超出安全范围');
    }

    final downloadUri = Uri.parse(artifact.url);
    final dir = Directory(cacheDir);
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }

    final rawName = artifact.fileName;
    final apkName = rawName.toLowerCase().endsWith('.apk') ? rawName : '$rawName.apk';
    final partFile = File('${dir.path}${Platform.pathSeparator}$apkName.part');
    final finalFile = File('${dir.path}${Platform.pathSeparator}$apkName');

    if (partFile.existsSync()) {
      await partFile.delete();
    }

    final sink = partFile.openWrite();
    var received = 0;
    try {
      final resp = await _getSameOrigin<ResponseBody>(
        downloadUri,
        responseType: ResponseType.stream,
        cancelToken: cancelToken,
      );
      final body = resp.data;
      if (body == null) {
        throw const UpdateVerificationException('下载响应为空');
      }
      final expectedTotal = artifact.sizeBytes;
      await for (final chunk in body.stream) {
        if (cancelToken?.isCancelled == true) {
          throw DioException.requestCancelled(
            requestOptions: resp.requestOptions,
            reason: '用户取消下载',
          );
        }
        received += chunk.length;
        if (received > maxApkBytes) {
          throw const UpdateVerificationException('下载文件体积超出安全上限');
        }
        sink.add(chunk);
        onProgress?.call(received, expectedTotal);
      }
      await sink.flush();
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      if (partFile.existsSync()) {
        await partFile.delete();
      }
      rethrow;
    }

    final actualSize = await partFile.length();
    if (actualSize != artifact.sizeBytes) {
      await partFile.delete();
      throw UpdateVerificationException(
        '安装包大小校验失败（期望 ${artifact.sizeBytes} 字节，实际 $actualSize 字节）',
      );
    }

    final digest = await sha256.bind(partFile.openRead()).first;
    final actualHex = digest.toString().toLowerCase();
    if (actualHex != artifact.sha256.toLowerCase()) {
      await partFile.delete();
      throw const UpdateVerificationException('安装包 SHA-256 校验失败，已自动删除损坏文件');
    }

    if (finalFile.existsSync()) {
      await finalFile.delete();
    }
    await partFile.rename(finalFile.path);
    return finalFile.path;
  }
}
