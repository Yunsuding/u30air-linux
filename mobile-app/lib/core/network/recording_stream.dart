part of 'api_client.dart';

/// Result of a bounded, same-origin streaming recording download.
class RecordingStreamDownloadResult {
  const RecordingStreamDownloadResult({
    required this.ok,
    required this.httpStatus,
    this.filePath,
    this.bytes = 0,
    this.contentType = '',
    this.errorKind = ApiErrorKind.none,
    this.errorMessage,
    this.exceededMaxBytes = false,
  });

  final bool ok;
  final int httpStatus;
  final String? filePath;
  final int bytes;
  final String contentType;
  final ApiErrorKind errorKind;
  final String? errorMessage;
  final bool exceededMaxBytes;
}

extension U30ApiClientRecordingStream on U30ApiClient {
  /// Downloads `/api/vowifi/recording?id=<audioId>` via streaming response with
  /// a strict byte cap, Bearer header only, and no redirects.
  Future<RecordingStreamDownloadResult> downloadRecordingToFile(
    ServerEndpoint endpoint, {
    required String audioId,
    required String bearerToken,
    required File targetFile,
    int maxBytes = 8 * 1024 * 1024,
    CancelToken? cancelToken,
    Duration receiveTimeout = const Duration(seconds: 30),
  }) async {
    final cleanId = audioId.trim();
    const hardLimit = 8 * 1024 * 1024;
    const tooLarge = '录音文件超过 8 MiB 安全上限，已中止下载';
    final limit = maxBytes > hardLimit ? hardLimit : maxBytes;
    var status = 0;
    var complete = false;
    IOSink? sink;
    final child = CancelToken();
    RecordingStreamDownloadResult failure(
      String message, {
      ApiErrorKind kind = ApiErrorKind.transportRejected,
      bool oversized = false,
    }) =>
        RecordingStreamDownloadResult(
          ok: false,
          httpStatus: status,
          errorKind: kind,
          errorMessage: message,
          exceededMaxBytes: oversized,
        );

    try {
      if (!RegExp(r'^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$').hasMatch(cleanId) ||
          cleanId != audioId ||
          limit <= 0 ||
          bearerToken.isEmpty) {
        return failure('录音下载参数无效');
      }
      if (cancelToken?.isCancelled == true) return failure('请求已取消');
      cancelToken?.whenCancel.then((_) => child.cancel());
      _assertTransportAllowed(endpoint, sendAuth: true);
      final target = resolveApiUri(endpoint, '/api/vowifi/recording')
          .replace(queryParameters: {'id': cleanId});
      final response =
          await _clientFor(endpoint, probe: false).getUri<ResponseBody>(
        target,
        cancelToken: child,
        options: Options(
          headers: {
            ..._buildHeaders(endpoint, bearerToken),
            'Accept': 'audio/*, */*;q=0.1',
          },
          followRedirects: false,
          maxRedirects: 0,
          validateStatus: (_) => true,
          responseType: ResponseType.stream,
          receiveTimeout: receiveTimeout,
        ),
      );
      status = response.statusCode ?? 0;
      final body = response.data;
      Future<void> discard() async {
        final subscription = body?.stream.listen(null, onError: (Object _) {});
        child.cancel();
        try {
          await subscription?.cancel();
        } catch (_) {}
      }

      if (status != 200) {
        await discard();
        final env = parseApiResult(status, null);
        return failure(
          status >= 200 && status < 300
              ? 'HTTP $status'
              : env.errorMessage ?? '下载失败',
          kind: status >= 200 && status < 300
              ? ApiErrorKind.httpError
              : env.errorKind,
        );
      }
      final type = response.headers
              .value(HttpHeaders.contentTypeHeader)
              ?.split(';')
              .first
              .trim()
              .toLowerCase() ??
          '';
      final size = int.tryParse(
        response.headers.value(HttpHeaders.contentLengthHeader) ?? '',
      );
      if (size != null && size > limit) {
        await discard();
        return failure(tooLarge, oversized: true);
      }
      if (body == null ||
          (!type.startsWith('audio/') && type != 'application/octet-stream')) {
        await discard();
        return failure('设备未返回有效的录音文件', kind: ApiErrorKind.businessError);
      }

      var total = 0;
      sink = targetFile.openWrite();
      await for (final chunk in body.stream) {
        if (child.isCancelled) return failure('请求已取消');
        total += chunk.length;
        if (total > limit) {
          child.cancel();
          return failure(tooLarge, oversized: true);
        }
        sink.add(chunk);
        await sink.flush();
      }
      await sink.close();
      sink = null;
      if (child.isCancelled) return failure('请求已取消');
      if (total == 0) return failure('录音文件为空');
      complete = true;
      return RecordingStreamDownloadResult(
        ok: true,
        httpStatus: status,
        bytes: total,
        contentType: type,
        filePath: targetFile.path,
      );
    } on Object catch (e) {
      return failure(
          e is FileSystemException ? '无法保存临时录音' : formatNetworkError(e));
    } finally {
      if (!complete) {
        child.cancel();
        try {
          await sink?.close();
        } catch (_) {}
        try {
          await targetFile.delete();
        } on FileSystemException {
          /* Best effort, including already removed files. */
        }
      }
    }
  }
}
