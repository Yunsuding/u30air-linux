import '../models/device_profile.dart';
import '../network/api_client.dart';
import 'write_outcome.dart';

export 'write_outcome.dart';

enum ReconciliationDecision {
  confirmed,
  failed,
  partial,
  stillPending,
  stillUnknown,
}

class ReconciliationResult {
  const ReconciliationResult({
    required this.decision,
    required this.phase,
    required this.summary,
    this.pendingFields = const [],
  });

  final ReconciliationDecision decision;
  final WriteLifecyclePhase phase;
  final String summary;
  final List<String> pendingFields;
}

typedef SafeReadRunner = Future<ApiResponseEnvelope?> Function(
  String rpcMethod,
  Map<String, dynamic> params,
);

const Set<String> _simSwitchSuccessPhases = {'done'};
const Set<String> _simSwitchPartialPhases = {'partial'};
const Set<String> _simSwitchFailurePhases = {'failed'};

/// Unified check for whether a `job.status` entry represents an eSIM/eUICC job.
bool isEuiccBackgroundJobKind(String? raw) {
  final kind = raw?.trim().toLowerCase() ?? '';
  return kind.isEmpty || kind.contains('euicc') || kind.contains('esim');
}

int? _strictSlot(dynamic raw) {
  if (raw == 1 || raw == 2) return raw as int;
  return null;
}

String _formatLockField(Map? map) {
  if (map == null || !map.containsKey('locked')) return '未知';
  final raw = map['locked'];
  if (raw is! String) return '未知';
  final trimmed = raw.trim();
  return trimmed.isEmpty ? '自动' : sanitizeLedgerText(trimmed, maxLen: 32);
}

String _formatNonEmptyScalar(dynamic raw, {String suffix = '', int maxLen = 12}) {
  if (raw is! String && raw is! num) return '未知';
  final trimmed = raw.toString().trim();
  if (trimmed.isEmpty) return '未知';
  return '${sanitizeLedgerText(trimmed, maxLen: maxLen)}$suffix';
}

/// Strictly read-only post-reconnect reconciliation for a pending write record.
/// NEVER dispatches any state-changing RPC.
Future<ReconciliationResult> reconcilePendingWriteRecord(
  PendingWriteRecord record,
  SafeReadRunner readOnly,
) async {
  try {
    final action = record.action;
    ReconciliationResult unknown(String summary) => ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: summary,
        );
    if (action == 'vowifi.probe') {
      final env = await readOnly('vowifi.probe_status', const {});
      final probe = env?.data['probe'];
      if (env?.ok != true || probe is! Map) {
        return unknown('无法读取探活状态，请稍后核对');
      }
      if (probe['running'] == true) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillPending,
          phase: WriteLifecyclePhase.accepted,
          summary: '设备正在探活，请等待任务结束后核对',
        );
      }
      final result = probe['result'];
      // This summary persists in the ledger. Never copy arbitrary server text.
      final summary = (probe['error']?.toString().trim() ?? '').isNotEmpty
          ? '最近一次探活出错'
          : result is Map
              ? (result['any_replied'] == true ? '最近探活收到回复' : '最近探活未确认回复')
              : '暂无探活结果';
      return unknown('$summary，设备未提供任务编号，请到诊断页核对后确认');
    }
    if (action == 'vowifi.keepalive_set' ||
        action == 'vowifi.keepalive_touch') {
      final env = await readOnly('vowifi.keepalive_list', const {});
      final items = env?.data['items'];
      return unknown(env?.ok == true && items is List
          ? '当前共 ${items.length} 条保号规则，请核对周期和活动日期后确认'
          : '无法读取保号规则，请稍后核对');
    }
    if (action == 'vowifi.entitlement') {
      return unknown('运营商资格检查不会自动重试，请核对运营商返回的状态后确认');
    }
    if (action == 'vowifi.voice_retranscribe') {
      return unknown('请在收件箱核对录音转写状态及文字后确认，避免重复上传');
    }
    if (action == 'sim.switch' || action == 'sim.flash_switch') {
      final env = await readOnly('sim.switch_status', const {});
      if (env == null || !env.ok) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '无法读取切卡状态，请稍后重试核对',
        );
      }
      final isFlash = action == 'sim.flash_switch';
      final hasNested = env.data['switch'] is Map || env.data['flash'] is Map;
      final Map<String, dynamic>? sub;
      if (hasNested) {
        final sibling = isFlash ? env.data['switch'] : env.data['flash'];
        if (sibling is Map && sibling['running'] == true) {
          return ReconciliationResult(
            decision: ReconciliationDecision.stillPending,
            phase: WriteLifecyclePhase.accepted,
            summary: isFlash
                ? '设备仍在执行切卡，请勿重复操作'
                : '设备仍在执行闪切，请勿重复操作',
          );
        }
        final ownKey = isFlash ? 'flash' : 'switch';
        sub = env.data[ownKey] is Map
            ? Map<String, dynamic>.from(env.data[ownKey] as Map)
            : null;
      } else {
        sub = env.data;
      }
      if (sub == null) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '切卡状态缺少任务详情，请核对当前主卡后知情归档',
        );
      }
      if (sub['running'] == true) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillPending,
          phase: WriteLifecyclePhase.accepted,
          summary: '设备仍在执行切卡，请勿重复操作',
        );
      }
      if (sub['running'] != false) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '切卡运行状态缺失，请核对当前主卡后知情归档',
        );
      }
      final expectedSlot = _strictSlot(record.simSlot);
      final targetSlot = _strictSlot(sub['target_slot']);
      final actualSlot = _strictSlot(sub['actual_slot']);
      final origSlot = _strictSlot(sub['orig_slot']);
      if (expectedSlot == null || targetSlot == null || targetSlot != expectedSlot) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '设备最近切卡记录目标卡槽缺失或与本地不符，请核对当前主卡后知情归档',
        );
      }
      final expectedTid = normalizeTrackingId(record.trackingId);
      final echoedTid = normalizeTrackingId(sub['operation_id']?.toString());
      if (expectedTid != null && echoedTid != null && echoedTid != expectedTid) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '设备最近切卡任务标识与本地记录不符（不属于本次操作），请核对当前主卡后知情归档',
        );
      }
      final hasVerifiedTaskId =
          expectedTid != null && echoedTid != null && echoedTid == expectedTid;
      final rawPhase = sub['phase']?.toString().trim().toLowerCase() ?? '';
      final strictOk = parseStrictBoolOk(sub['ok']);
      if (!hasVerifiedTaskId) {
        if (_simSwitchPartialPhases.contains(rawPhase)) {
          return const ReconciliationResult(
            decision: ReconciliationDecision.stillUnknown,
            phase: WriteLifecyclePhase.unknown,
            summary: '设备最近切卡显示部分完成，因后端无唯一任务 ID 归属，请核对当前主卡与数据通道后知情归档',
          );
        }
        if (_simSwitchFailurePhases.contains(rawPhase) || strictOk == false) {
          return const ReconciliationResult(
            decision: ReconciliationDecision.stillUnknown,
            phase: WriteLifecyclePhase.unknown,
            summary: '设备最近切卡记录显示失败或回滚，因后端无唯一任务 ID 归属，请确认当前主卡后知情归档',
          );
        }
        if (!isFlash &&
            _simSwitchSuccessPhases.contains(rawPhase) &&
            strictOk == true &&
            actualSlot == expectedSlot) {
          return ReconciliationResult(
            decision: ReconciliationDecision.stillUnknown,
            phase: WriteLifecyclePhase.unknown,
            summary: '设备最近切卡已完成（当前 SIM $actualSlot），因后端无唯一任务 ID，请核对当前主卡后点「知情归档」',
          );
        }
        if (isFlash &&
            _simSwitchSuccessPhases.contains(rawPhase) &&
            strictOk == true &&
            origSlot != null &&
            origSlot != expectedSlot &&
            actualSlot == origSlot) {
          return ReconciliationResult(
            decision: ReconciliationDecision.stillUnknown,
            phase: WriteLifecyclePhase.unknown,
            summary: '设备最近闪切已完成并恢复至原主卡 SIM $origSlot（目标 SIM $expectedSlot），因后端无唯一任务 ID，请核对短信与主卡后点「知情归档」',
          );
        }
        return ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '切卡状态为「${sanitizeLedgerText(rawPhase, maxLen: 24)}」，未能唯一确认完成，请核对主卡后知情归档',
        );
      }
      if (_simSwitchPartialPhases.contains(rawPhase)) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.partial,
          phase: WriteLifecyclePhase.partial,
          summary: '切卡已部分完成，请核对当前主卡与数据通道',
        );
      }
      if (_simSwitchFailurePhases.contains(rawPhase) || strictOk == false) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.failed,
          phase: WriteLifecyclePhase.failed,
          summary: '设备报告切卡失败或已回滚，请确认当前主卡状态',
        );
      }
      if (!isFlash) {
        if (_simSwitchSuccessPhases.contains(rawPhase) &&
            strictOk == true &&
            actualSlot == expectedSlot) {
          return ReconciliationResult(
            decision: ReconciliationDecision.confirmed,
            phase: WriteLifecyclePhase.succeeded,
            summary: '已核对切卡任务完成（目标 SIM $actualSlot）',
          );
        }
      } else {
        if (_simSwitchSuccessPhases.contains(rawPhase) &&
            strictOk == true &&
            origSlot != null &&
            origSlot != expectedSlot &&
            actualSlot == origSlot) {
          return ReconciliationResult(
            decision: ReconciliationDecision.confirmed,
            phase: WriteLifecyclePhase.succeeded,
            summary: '已核对闪切任务完成并恢复至原主卡 SIM $origSlot',
          );
        }
      }
      return ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '切卡状态为「${sanitizeLedgerText(rawPhase, maxLen: 24)}」，未能唯一确认完成，请核对主卡后知情归档',
      );
    }

    if (action.startsWith('euicc.')) {
      final jobEnv = await readOnly('job.status', const {});
      final job = jobEnv != null && jobEnv.ok && jobEnv.data['job'] is Map
          ? Map<String, dynamic>.from(jobEnv.data['job'] as Map)
          : null;
      if (job != null && job['running'] == true) {
        final kind = job['kind']?.toString().trim() ?? '';
        if (isEuiccBackgroundJobKind(kind)) {
          return ReconciliationResult(
            decision: ReconciliationDecision.stillPending,
            phase: WriteLifecyclePhase.accepted,
            summary: '后台 eSIM 任务仍在运行（${sanitizeLedgerText(kind.isEmpty ? 'euicc' : kind, maxLen: 32)}），请勿重复提交',
          );
        }
      }
      final tid = normalizeTrackingId(record.trackingId);
      final slot = record.simSlot;
      if (tid != null && (slot == 1 || slot == 2)) {
        final stMethod = action == 'euicc.download'
            ? 'euicc.download_status'
            : 'euicc.op_status';
        final stEnv = await readOnly(stMethod, {'operation_id': tid, 'slot': slot});
        final key = action == 'euicc.download' ? 'download' : 'operation';
        final sub = stEnv != null && stEnv.ok && stEnv.data[key] is Map
            ? Map<String, dynamic>.from(stEnv.data[key] as Map)
            : null;
        if (sub != null) {
          final echoedOpId = sub['operation_id']?.toString().trim() ?? '';
          final echoedSlot = sub['slot'];
          if (echoedOpId != tid || echoedSlot != slot) {
            return const ReconciliationResult(
              decision: ReconciliationDecision.stillUnknown,
              phase: WriteLifecyclePhase.unknown,
              summary: '返回的 eSIM 任务标识与本地记录不一致，请前往 eSIM 页强制刷新核对',
            );
          }
          if (sub['running'] == true) {
            return const ReconciliationResult(
              decision: ReconciliationDecision.stillPending,
              phase: WriteLifecyclePhase.accepted,
              summary: 'eSIM 任务仍在执行，请稍后继续核对',
            );
          }
          if (sub['running'] == false && sub['needs_confirmation'] != true) {
            final okVal = parseStrictBoolOk(sub['ok']);
            if (okVal == true) {
              return const ReconciliationResult(
                decision: ReconciliationDecision.confirmed,
                phase: WriteLifecyclePhase.succeeded,
                summary: '已确认 eSIM 任务成功完成',
              );
            }
            if (okVal == false) {
              return const ReconciliationResult(
                decision: ReconciliationDecision.failed,
                phase: WriteLifecyclePhase.failed,
                summary: '已确认 eSIM 任务执行失败（请刷新芯片列表核对后知情归档）',
              );
            }
          }
        }
      }
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '请前往 eSIM 页强制刷新核对芯片后再解除锁定',
      );
    }

    if (action == 'wifi.power' || action == 'wifi.set') {
      final env = await readOnly('wifi.get', const {});
      if (env == null || !env.ok) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '暂无法读取热点状态，请重连后核对',
        );
      }
      if (action == 'wifi.power') {
        final rawEn = env.data['enabled'];
        final stateText = rawEn is bool ? (rawEn ? '已开启' : '已关闭') : '未知';
        return ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '当前实读热点状态：$stateText；如与预期一致请点「知情归档」',
        );
      }
      final hasSsid = env.data['ssid'] is String &&
          (env.data['ssid'] as String).trim().isNotEmpty;
      final band = _formatNonEmptyScalar(env.data['band'], suffix: 'GHz');
      final ch = _formatNonEmptyScalar(env.data['channel']);
      return ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '当前实读 SSID=${hasSsid ? '已配置' : '未知'} / 频段=$band / 信道=$ch（SSID 与密码不入账本，请进入热点页核对后点「知情归档」）',
      );
    }

    if (action == 'data.power' || action == 'radio.set' || action == 'modem.restart') {
      final env = await readOnly('sim.overview', const {});
      if (env == null || !env.ok) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '暂无法读取蜂窝状态，请稍后重试核对',
        );
      }
      final rawAir = env.data['airplane_mode'];
      final airText = rawAir is bool ? (rawAir ? '飞行模式' : '射频在线') : '未知';
      final rawSlot = env.data['active_slot'];
      final slotText = (rawSlot == 1 || rawSlot == 2) ? 'SIM $rawSlot' : '槽位未知';
      return ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '当前实读蜂窝状态：$slotText · $airText；如与预期一致请点「知情归档」',
      );
    }

    if (action == 'sim.card_save') {
      final expectedSlot = record.simSlot;
      final expectedMasked = record.iccidMasked?.trim() ?? '';
      if ((expectedSlot != 1 && expectedSlot != 2) || expectedMasked.isEmpty) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '本地记录缺少目标卡槽或脱敏 ICCID，请进入卡片页面核对后知情归档',
        );
      }
      final env = await readOnly('sim.overview', const {});
      if (env == null || !env.ok || env.data['slots'] is! List) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '暂无法读取卡槽列表，请刷新后重试或知情归档',
        );
      }
      Map<String, dynamic>? matchedSlot;
      for (final raw in env.data['slots'] as List) {
        if (raw is Map && raw['slot'] == expectedSlot) {
          matchedSlot = Map<String, dynamic>.from(raw);
          break;
        }
      }
      if (matchedSlot == null ||
          matchedSlot['iccid_masked']?.toString().trim() != expectedMasked ||
          matchedSlot['profile'] is! Map) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '卡槽 ICCID 或档案信息无法唯一匹配，请核对卡片页面后知情归档',
        );
      }
      final prof = Map<String, dynamic>.from(matchedSlot['profile'] as Map);
      final pend = extractLedgerStringList(prof['traffic_pending']);
      final arch = prof['traffic_archive_pending'] == true;
      if (pend.isNotEmpty || arch) {
        final desc = <String>[
          if (pend.isNotEmpty) '待同步字段: ${pend.join('/')}',
          if (arch) '历史流量归档未完成',
        ].join('，');
        return ReconciliationResult(
          decision: ReconciliationDecision.partial,
          phase: WriteLifecyclePhase.partial,
          summary: sanitizeLedgerText('档案仍存在未完成项（$desc）'),
          pendingFields: [...pend, if (arch) 'ARCHIVE_PENDING'],
        );
      }
      return const ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '当前卡槽无待同步标记；请核对配额/备注字段与预期一致后点「知情归档」',
      );
    }

    if (action == 'lock.set') {
      final env = await readOnly('lock.get', const {});
      if (env == null || !env.ok) {
        return const ReconciliationResult(
          decision: ReconciliationDecision.stillUnknown,
          phase: WriteLifecyclePhase.unknown,
          summary: '暂无法读取锁频状态，请稍后重试核对',
        );
      }
      final data = env.data['data'] is Map
          ? Map<String, dynamic>.from(env.data['data'] as Map)
          : env.data;
      final nrMap = data['nr'] is Map ? data['nr'] as Map : null;
      final lteMap = data['lte'] is Map ? data['lte'] as Map : null;
      final nrText = _formatLockField(nrMap);
      final lteText = _formatLockField(lteMap);
      return ReconciliationResult(
        decision: ReconciliationDecision.stillUnknown,
        phase: WriteLifecyclePhase.unknown,
        summary: '当前实读频段：NR=$nrText / LTE=$lteText；如与预期一致请点「知情归档」',
      );
    }

    return const ReconciliationResult(
      decision: ReconciliationDecision.stillUnknown,
      phase: WriteLifecyclePhase.unknown,
      summary: '该操作暂无自动只读回读依据，请核对设备界面后知情归档',
    );
  } on Object {
    return const ReconciliationResult(
      decision: ReconciliationDecision.stillUnknown,
      phase: WriteLifecyclePhase.unknown,
      summary: '核对期间网络异常，请保持未决状态稍后重试',
    );
  }
}
