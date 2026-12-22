import 'package:flutter_test/flutter_test.dart';
import 'package:u30air_app/core/models/overview_models.dart';
import 'package:u30air_app/core/models/vpn_models.dart';

void main() {
  group('Overview, thermal & power models', () {
    test('parses full /api/overview snapshot with 8 thermal sensors and 4 highlights', () {
      final snap = OverviewSnapshot.fromJson({
        'ok': 1,
        'panel_version': '1.0.0',
        'system_version': '2026.12',
        'hostname': 'u30air-node',
        'uptime': 90061,
        'memory': {'total_kb': 1400000, 'avail_kb': 700000},
        'active_sim_slot': 2,
        'wifi_clients_count': 4,
        'realtime': {
          'iface': 'sipa_eth8',
          'sim_slot': 2,
          'rx_rate': 2097152,
          'tx_rate': 524288,
          'rx_bytes': 100000,
          'tx_bytes': 50000,
        },
        'cellular_qos': {
          'connected': true,
          'operator_name': 'Carrier A',
          'rat': '5G SA',
          'band': 'n41',
          'qci': 9,
          'rsrp': -88,
          'sinr': 14.5,
        },
        'battery_details': {
          'capacity': 60,
          'plugged': true,
          'charging': false,
          'current_ma': 0,
          'voltage_v': 3.91,
          'charge_limit': 60,
          'resume_below': 50,
          'status_text': '限充暂停',
          'temp_c': 32.5,
          'soh_pct': 98.2,
          'charge_full_mah': 4419,
          'charge_design_mah': 4500,
        },
        'thermal_details': {
          'max_temp': 51.2,
          'level': 'normal',
          'level_text': '良好',
          'sensors': [
            {'id': 'soc', 'name': 'SoC 核心总温', 'temp': 48.0},
            {'id': 'cpu_big', 'name': 'CPU 大核集群', 'temp': 47.5},
            {'id': 'cpu_lit', 'name': 'CPU 小核集群', 'temp': 43.0},
            {'id': 'modem', 'name': '5G NR 基带', 'temp': 51.2},
            {'id': 'pa', 'name': '5G 射频功放', 'temp': 49.0},
            {'id': 'battery', 'name': '内置锂电池', 'temp': 32.5},
            {'id': 'charger', 'name': '充电管理芯片', 'temp': 36.1},
            {'id': 'board', 'name': '主板环境温度', 'temp': 34.0},
          ],
        },
        'data': {
          'traffic': {
            'today': {'rx': 1024, 'tx': 2048},
            'cycle': {'used': 85 * 1024 * 1024 * 1024, 'days_left': 5},
            'cap': {'bytes': 100 * 1024 * 1024 * 1024, 'warn': 80},
          },
        },
        'tailscale': {'installed': true, 'running': true, 'ip': '100.64.0.99'},
      });

      expect(snap.activeSimSlot, 2);
      expect(snap.wifiClientsCount, 4);
      expect(snap.battery.isZeroCycleBypass, isTrue);
      expect(snap.thermal.sensors.length, 8);
      expect(
        snap.thermal.overviewHighlights.map((e) => e.id).toList(),
        ['soc', 'modem', 'pa', 'battery'],
      );
      expect(snap.traffic.todayTotalBytes, 3072);
      expect(snap.traffic.isOverWarn, isTrue);
      expect(snap.traffic.isOverCap, isFalse);
      expect(snap.tailscale.running, isTrue);
      expect(formatRate(snap.realtime!.rxRateBytesPerSec), '2.00 MB/s');
      expect(formatBytes(1536), '1.50 KB');
      expect(formatUptime(90061), '1天1时');
    });

    test('parses PowerPolicyConfig and led/cpu responses defensively', () {
      final cfg = PowerPolicyConfig.fromJson({
        'ok': 1,
        'conf': {
          'CHARGE_TO': 60,
          'RESUME_AT': 50,
          'SAVER_BELOW': 20,
          'FULL_ONCE': 0,
          'CHARGE_PAUSE': 0,
          'POWER_ON_CHARGER': 1,
          'battery_WIFI_IDLE': 10,
          'plugged_WIFI_IDLE': 0,
          'saver_WIFI_IDLE': 5,
        },
        'auto_drain_enabled': true,
        'hiz_active': false,
        'perf': {
          'rps_enabled': true,
          'cpu_eco_active': true,
          'cpu7_online': false,
          'big_cluster_max_mhz': 1500,
          'mihomo_cpus': '4-7',
          'mihomo_rss_mb': 42.5,
        },
      });
      expect(cfg.chargeTo, 60);
      expect(cfg.resumeAt, 50);
      expect(cfg.powerOnCharger, isTrue);
      expect(cfg.perf.cpuEcoActive, isTrue);
      expect(cfg.perf.cpu7Online, isFalse);
      expect(cfg.perf.bigClusterMaxMhz, 1500);

      expect(parseCpuProfile({'cpu': {'governor': 'powersave'}}), 'saving');
      expect(parseCpuProfile({'profile': 'performance'}), 'performance');
      expect(
        parseLedMode({'settings': {'network': false, 'wifi': false, 'battery': false, 'timeout': 0}}),
        'off',
      );
      expect(
        parseLedMode({'led': {'network': true, 'wifi': true, 'battery': true, 'timeout': 60}}),
        'breath',
      );
      expect(
        parseLedMode({'settings': {'network': true, 'wifi': false, 'battery': true, 'timeout': 0}}),
        'custom',
      );
    });
  });

  group('VPN & LAN models and payload builders', () {
    test('preserves delay null timeout vs DIRECT 1ms vs untested', () {
      final payload = VpnNodesPayload.fromJson({
        'ok': 1,
        'id': 'mihomo',
        'groups': [
          {
            'name': 'GroupA',
            'selected': 'Node-1',
            'actual': 'Node-1',
            'nodes': [
              {'name': 'DIRECT', 'type': 'direct', 'delay': 1, 'tested': true},
              {'name': 'Node-1', 'type': 'vless', 'xudp': true, 'delay': null, 'tested': true},
              {'name': 'Node-2', 'type': 'hy2', 'udp': true, 'delay': null, 'tested': false},
            ],
          },
        ],
        'ui_meta': {'default_group': 'GroupA', 'quick_groups': ['GroupA', 'DIRECT']},
      });
      final nodes = payload.groups.first.nodes;
      expect(nodes[0].delayMs, 1);
      expect(nodes[1].delayMs, isNull);
      expect(nodes[1].tested, isTrue);
      expect(nodes[2].delayMs, isNull);
      expect(nodes[2].tested, isFalse);
    });

    test('buildLanBindPayload always includes explicit group and validates inputs', () {
      expect(
        () => buildLanBindPayload(mac: '', ip: '', name: 'Phone', group: 'GroupA'),
        throwsArgumentError,
      );
      expect(
        () => buildLanBindPayload(mac: 'aa:bb:cc:dd:ee:ff', ip: '', name: 'Phone', group: ''),
        throwsArgumentError,
      );
      final bind = buildLanBindPayload(
        policyId: 'pol-1',
        mac: 'AA:BB:CC:DD:EE:FF',
        ip: '192.168.78.20',
        name: 'Phone',
        group: 'GroupA',
      );
      expect(bind['policy_id'], 'pol-1');
      expect(bind['mac'], 'aa:bb:cc:dd:ee:ff');
      expect(bind['group'], 'GroupA');
      expect(bind['static_dhcp'], isTrue);

      final unbind = buildLanUnbindPayload(policyId: 'pol-1', ip: '192.168.78.20');
      expect(unbind['policy_id'], 'pol-1');
      expect(unbind.containsKey('group'), isFalse);
    });

    test('runWithConcurrencyLimit caps active workers at 4 and honors cancel', () async {
      var active = 0;
      var peak = 0;
      var done = 0;
      final items = List<int>.generate(20, (i) => i);

      await runWithConcurrencyLimit<int>(
        items,
        maxConcurrent: 4,
        task: (item) async {
          active++;
          if (active > peak) {
            peak = active;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
          active--;
          done++;
        },
      );
      expect(peak, lessThanOrEqualTo(4));
      expect(done, 20);

      var totalStarted = 0;
      var startedAfterCancel = 0;
      var cancelNow = false;
      await runWithConcurrencyLimit<int>(
        items,
        maxConcurrent: 4,
        shouldCancel: () => cancelNow,
        task: (item) async {
          if (cancelNow) {
            startedAfterCancel++;
          }
          totalStarted++;
          if (totalStarted >= 2) {
            cancelNow = true;
          }
          await Future<void>.delayed(const Duration(milliseconds: 5));
        },
      );
      expect(cancelNow, isTrue);
      expect(startedAfterCancel, 0);
      expect(totalStarted, lessThan(20));
    });
  });
}
