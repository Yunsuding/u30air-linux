part of 'power_page.dart';

mixin _PowerPolicyCardsMixin on _PowerPageStateBase {
  Widget _buildChargePolicyCard(
    BuildContext context,
    PowerPolicyConfig? policy,
    bool saving,
  ) {
    final policyReady = policy != null;
    final fullOnce = policy?.fullOnce == true;
    final paused = policy?.chargePause == true;
    final autoDrain = policy?.autoDrainEnabled ?? false;
    final hizNow = policy?.hizNow == true;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '电池防鼓包限充与 HIZ 回落',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: (saving || !policyReady)
                        ? null
                        : () => ref
                            .read(powerProvider.notifier)
                            .applyChargePreset('preset_server_60'),
                    child: const Text('60% 长期插电'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: (saving || !policyReady)
                        ? null
                        : () => ref
                            .read(powerProvider.notifier)
                            .applyChargePreset('preset_portable_80'),
                    child: const Text('80% 日常随身'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _sliderRow(
              label: '充电上限 (CHARGE_TO)',
              valueLabel: '${_chargeTo.round()}%',
              value: _chargeTo,
              min: 50,
              max: 100,
              onChanged: (!policyReady || saving)
                  ? null
                  : (v) {
                      setState(() {
                        _chargeSlidersDirty = true;
                        _chargeTo = v.roundToDouble();
                        if (_chargeTo < 100 && _resumeAt >= _chargeTo) {
                          _resumeAt = math.max(0, _chargeTo - 10);
                        }
                      });
                    },
            ),
            _sliderRow(
              label: '恢复充电阈值 (RESUME_AT)',
              valueLabel: _chargeTo >= 100 ? '自动' : '${_resumeAt.round()}%',
              value: _resumeAt.clamp(0, 95),
              min: 0,
              max: 95,
              onChanged: (!policyReady || saving || _chargeTo >= 100)
                  ? null
                  : (v) {
                      final clamped = math.min(v.roundToDouble(), _chargeTo - 1);
                      setState(() {
                        _chargeSlidersDirty = true;
                        _resumeAt = math.max(0, clamped);
                      });
                    },
            ),
            _sliderRow(
              label: '低电量省电阈值 (SAVER_BELOW)',
              valueLabel: '${_saverBelow.round()}%',
              value: _saverBelow,
              min: 5,
              max: 50,
              onChanged: (!policyReady || saving)
                  ? null
                  : (v) => setState(() {
                        _chargeSlidersDirty = true;
                        _saverBelow = v.roundToDouble();
                      }),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: (saving || !policyReady)
                    ? null
                    : () async {
                        await ref.read(powerProvider.notifier).saveChargeThresholds(
                              chargeTo: _chargeTo.round(),
                              resumeAt: _chargeTo >= 100 ? 0 : _resumeAt.round(),
                              saverBelow: _saverBelow.round(),
                            );
                        if (mounted && ref.read(powerProvider).error == null) {
                          setState(() => _chargeSlidersDirty = false);
                        }
                      },
                child: Text(!policyReady ? '等待读取当前限充策略' : '保存自定义限充阈值'),
              ),
            ),
            const Divider(height: 20),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('插电超限免拔线自动放电回落 (HIZ)',
                  style: TextStyle(fontSize: 13)),
              subtitle: Text(
                policy == null
                    ? '等待读取硬件策略'
                    : (policy.hizStopPending
                        ? '停止放电尚未确认，等待守护重试'
                        : (hizNow ? '正在免拔线内部放电回落中' : '超上限自动消耗至设定上限')),
                style: const TextStyle(fontSize: 11),
              ),
              value: autoDrain,
              onChanged: (saving || !policyReady)
                  ? null
                  : (v) => ref
                      .read(powerProvider.notifier)
                      .toggleAutoHizDrain(v),
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  onPressed: (saving || !policyReady)
                      ? null
                      : () => ref
                          .read(powerProvider.notifier)
                          .triggerHizDrain(hizNow),
                  child: Text(!policyReady
                      ? 'HIZ 状态未知'
                      : (hizNow ? '停止 HIZ 放电' : '立即回落')),
                ),
                OutlinedButton(
                  onPressed: (saving || !policyReady)
                      ? null
                      : () => ref
                          .read(powerProvider.notifier)
                          .toggleFullOnce(fullOnce),
                  child: Text(fullOnce ? '取消单次充满' : '单次充满 100%'),
                ),
                OutlinedButton(
                  onPressed: (saving || !policyReady)
                      ? null
                      : () => ref
                          .read(powerProvider.notifier)
                          .toggleChargePause(paused),
                  child: Text(paused ? '恢复自动充电' : '手动停充直供'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _sliderRow({
    required String label,
    required String valueLabel,
    required double value,
    required double min,
    required double max,
    ValueChanged<double>? onChanged,
  }) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: Text(label, style: const TextStyle(fontSize: 12)),
            ),
            Text(
              valueLabel,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.bold,
                color: Color(0xFF22D3EE),
              ),
            ),
          ],
        ),
        Slider(
          value: value.clamp(min, max),
          min: min,
          max: max,
          divisions: (max - min).round(),
          onChanged: onChanged,
        ),
      ],
    );
  }

  Widget _buildCpuCard(
    BuildContext context,
    PowerPolicyConfig? policy,
    PerfStatusInfo perf,
    bool saving,
  ) {
    final policyReady = policy != null;
    final ecoOn = perf.cpuEcoActive;
    final rssTxt = perf.mihomoRssMb != null
        ? ' · Mihomo ${perf.mihomoRssMb!.toStringAsFixed(1)}MB'
        : '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'CPU 档位、RPS 与 ZRAM 优化',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 4),
            Text(
              'CPU7 ${perf.cpu7Online == null ? '未知' : (perf.cpu7Online! ? '在线' : '已下线')}'
              ' · A76 ${perf.bigClusterMaxMhz ?? '--'}MHz'
              ' · 绑核 ${perf.mihomoCpus}$rssTxt',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: ecoOn == false
                      ? FilledButton.icon(
                          onPressed: (saving || !policyReady)
                              ? null
                              : () => ref
                                  .read(powerProvider.notifier)
                                  .setCpuEco(false),
                          icon: const Icon(Icons.bolt_rounded, size: 16),
                          label: const Text('8 核满血'),
                        )
                      : OutlinedButton.icon(
                          onPressed: (saving || !policyReady)
                              ? null
                              : () => ref
                                  .read(powerProvider.notifier)
                                  .setCpuEco(false),
                          icon: const Icon(Icons.bolt_rounded, size: 16),
                          label: const Text('8 核满血'),
                        ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: ecoOn == true
                      ? FilledButton.icon(
                          onPressed: (saving || !policyReady)
                              ? null
                              : () => ref
                                  .read(powerProvider.notifier)
                                  .setCpuEco(true),
                          icon: const Icon(Icons.eco_rounded, size: 16),
                          label: const Text('Eco 低温'),
                        )
                      : OutlinedButton.icon(
                          onPressed: (saving || !policyReady)
                              ? null
                              : () => ref
                                  .read(powerProvider.notifier)
                                  .setCpuEco(true),
                          icon: const Icon(Icons.eco_rounded, size: 16),
                          label: const Text('Eco 低温'),
                        ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('多核网络软中断加速 (RPS CPU 1-3)',
                  style: TextStyle(fontSize: 13)),
              subtitle: Text(
                policyReady ? 'Swappiness=${perf.swappiness}' : '等待读取 RPS 状态',
                style: const TextStyle(fontSize: 11),
              ),
              value: perf.rpsEnabled,
              onChanged: (saving || !policyReady)
                  ? null
                  : (v) => ref.read(powerProvider.notifier).toggleRps(v),
            ),
            const SizedBox(height: 6),
            DropdownButtonFormField<String>(
              value: (_cpuProfile == 'balanced' ||
                      _cpuProfile == 'performance' ||
                      _cpuProfile == 'saving')
                  ? _cpuProfile
                  : null,
              hint: const Text('未读取/未知档位，请选择'),
              decoration: const InputDecoration(
                labelText: 'CPU 调度策略',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: const [
                DropdownMenuItem(value: 'balanced', child: Text('Balanced（智能均衡）')),
                DropdownMenuItem(value: 'performance', child: Text('Performance（全核高频）')),
                DropdownMenuItem(value: 'saving', child: Text('Saving（省电低频）')),
              ],
              onChanged: (v) {
                if (v != null) {
                  setState(() {
                    _cpuProfile = v;
                    _cpuDirty = true;
                  });
                }
              },
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('ZRAM 内存压缩交换', style: TextStyle(fontSize: 13)),
              subtitle: _zramEnabled == null
                  ? const Text('尚未读取 ZRAM 状态', style: TextStyle(fontSize: 11))
                  : null,
              value: _zramEnabled ?? false,
              onChanged: (_zramEnabled == null || saving)
                  ? null
                  : (v) => setState(() {
                        _zramEnabled = v;
                        _zramDirty = true;
                      }),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonal(
                onPressed: (saving || (!_cpuDirty && !_zramDirty))
                    ? null
                    : () => ref.read(powerProvider.notifier).saveCpuAndZram(
                          profile: _cpuDirty ? _cpuProfile : null,
                          zramEnabled: _zramDirty ? _zramEnabled : null,
                        ),
                child: const Text('应用已修改的 CPU / ZRAM 配置'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUnattendedCard(
    BuildContext context,
    PowerPolicyConfig? policy,
    String ledMode,
    bool saving,
  ) {
    final policyReady = policy != null;
    final poc = policy?.powerOnCharger == true;
    final batIdle = policy?.batteryWifiIdle ?? 10;
    final saverIdle = policy?.saverWifiIdle ?? 5;
    final plugIdle = policy?.pluggedWifiIdle ?? 0;

    List<DropdownMenuItem<int>> idleItems(int current, List<int> presets) {
      final vals = {...presets, current}.toList()..sort();
      return vals
          .map(
            (m) => DropdownMenuItem<int>(
              value: m,
              child: Text(m == 0 ? '0 分钟（永不休眠）' : '$m 分钟无连接自动休眠'),
            ),
          )
          .toList();
    }

    final normalizedLed =
        (ledMode == 'on' || ledMode == 'breath' || ledMode == 'off')
            ? ledMode
            : 'custom';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '无人值守供电、指示灯与 Wi-Fi 休眠',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('断电再来电自动开机', style: TextStyle(fontSize: 13)),
              subtitle: Text(
                policyReady ? '恢复供电后自动进入系统防失联' : '等待读取电源策略',
                style: const TextStyle(fontSize: 11),
              ),
              value: poc,
              onChanged: (saving || !policyReady)
                  ? null
                  : (_) => ref
                      .read(powerProvider.notifier)
                      .togglePowerOnCharger(poc),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              value: normalizedLed,
              decoration: const InputDecoration(
                labelText: '机身指示灯 (LED)',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: [
                const DropdownMenuItem(value: 'on', child: Text('常亮状态指示')),
                const DropdownMenuItem(value: 'breath', child: Text('亮 60 秒后自动熄灭')),
                const DropdownMenuItem(value: 'off', child: Text('静默全黑（零光扰）')),
                if (normalizedLed == 'custom')
                  const DropdownMenuItem(
                    value: 'custom',
                    child: Text('自定义灯光（保持当前设置）'),
                  ),
              ],
              onChanged: saving
                  ? null
                  : (v) {
                      if (v == null || v == 'custom') return;
                      ref.read(powerProvider.notifier).setLedMode(v);
                    },
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<int>(
              value: batIdle,
              decoration: const InputDecoration(
                labelText: '纯电池模式 Wi-Fi 空闲休眠',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: idleItems(batIdle, const [0, 5, 10, 15, 30]),
              onChanged: (saving || !policyReady)
                  ? null
                  : (v) {
                      if (v != null && v != batIdle) {
                        ref
                            .read(powerProvider.notifier)
                            .saveWifiIdlePolicy(batteryMinutes: v);
                      }
                    },
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<int>(
              value: saverIdle,
              decoration: const InputDecoration(
                labelText: '节能模式 Wi-Fi 空闲休眠',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: idleItems(saverIdle, const [0, 5, 10, 15, 30]),
              onChanged: (saving || !policyReady)
                  ? null
                  : (v) {
                      if (v != null && v != saverIdle) {
                        ref
                            .read(powerProvider.notifier)
                            .saveWifiIdlePolicy(saverMinutes: v);
                      }
                    },
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<int>(
              value: plugIdle,
              decoration: const InputDecoration(
                labelText: '插电模式 Wi-Fi 空闲休眠',
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: idleItems(plugIdle, const [0, 15, 30, 60]),
              onChanged: (saving || !policyReady)
                  ? null
                  : (v) {
                      if (v != null && v != plugIdle) {
                        ref
                            .read(powerProvider.notifier)
                            .saveWifiIdlePolicy(pluggedMinutes: v);
                      }
                    },
            ),
          ],
        ),
      ),
    );
  }
}
