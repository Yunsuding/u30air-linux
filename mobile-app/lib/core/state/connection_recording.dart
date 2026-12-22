part of 'connection_controller.dart';

mixin _ConnectionRecordingMixin on _ConnectionControllerBase {
  /// Downloads a VoWiFi recording through the active authenticated endpoint
  /// with full identity, epoch, and endpoint-version guards without exposing
  /// the raw Bearer token to feature code.
  Future<RecordingStreamDownloadResult?> downloadAuthorizedRecording({
    required String audioId,
    required File targetFile,
    required String expectedDeviceId,
    required int expectedEpoch,
    int maxBytes = 8 * 1024 * 1024,
    CancelToken? cancelToken,
    Duration receiveTimeout = const Duration(seconds: 30),
  }) async {
    final dev = state.activeDevice;
    final ep = state.activeEndpoint;
    final token = state.bearerToken;
    if (dev == null ||
        ep == null ||
        token == null ||
        token.isEmpty ||
        !state.isAuthenticated ||
        dev.id != expectedDeviceId ||
        state.sessionEpoch != expectedEpoch ||
        state.endpointSelectionRequired ||
        state.deviceIdMismatchWarning != null) {
      return null;
    }
    final snap = _epochGuard.snapshot();
    final credVer = _credentialVersion;
    final version = _endpointVersion(ep.id);
    final origin = _originKey(ep);
    bool live() {
      if (_disposed || !_epochGuard.isCurrent(snap)) return false;
      final cur = state.activeEndpoint;
      return _credentialVersion == credVer &&
          state.bearerToken == token &&
          state.isAuthenticated &&
          state.activeDeviceId == dev.id &&
          state.sessionEpoch == expectedEpoch &&
          !state.endpointSelectionRequired &&
          state.deviceIdMismatchWarning == null &&
          cur != null &&
          cur.id == ep.id &&
          _originKey(cur) == origin &&
          _endpointVersion(cur.id) == version &&
          cur.canSendCredentials &&
          !_isEndpointDeviceMismatched(cur);
    }

    var keep = false;
    try {
      if (!live() || cancelToken?.isCancelled == true) return null;
      if (maxBytes <= 0 ||
          !RegExp(r'^[A-Za-z0-9_-]{4,80}\.(wav|amr|awb)$').hasMatch(audioId)) {
        return const RecordingStreamDownloadResult(
          ok: false,
          httpStatus: 0,
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: '录音下载参数无效',
        );
      }
      final check = await _verifyIdentityForCredentialEgress(dev, ep, snap);
      if (!live() || cancelToken?.isCancelled == true) return null;
      if (!check.ok) {
        return RecordingStreamDownloadResult(
          ok: false,
          httpStatus: 0,
          errorKind: ApiErrorKind.transportRejected,
          errorMessage: check.error ?? '设备身份校验失败',
        );
      }
      final result = await _api.downloadRecordingToFile(
        ep,
        audioId: audioId,
        bearerToken: token,
        targetFile: targetFile,
        maxBytes: maxBytes,
        cancelToken: cancelToken,
        receiveTimeout: receiveTimeout,
      );
      if (!live() || cancelToken?.isCancelled == true) return null;
      if (result.httpStatus == 401) {
        await _handleUnauthorized(snap, usedToken: token);
      }
      keep = result.ok;
      return result;
    } on Object catch (e) {
      if (!live()) return null;
      return RecordingStreamDownloadResult(
        ok: false,
        httpStatus: 0,
        errorKind: ApiErrorKind.transportRejected,
        errorMessage: formatNetworkError(e),
      );
    } finally {
      if (!keep) {
        try {
          await targetFile.delete();
        } on FileSystemException {
          /* Best effort, including already removed files. */
        }
      }
    }
  }
}
