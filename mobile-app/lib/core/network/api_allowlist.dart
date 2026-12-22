/// Determines whether a request can be automatically retried across failovers.
/// Evaluates both method and parameters: `euicc.overview` is retry-safe only
/// when `no_reset` is strictly `true` and `force` is absent or strictly `false`.
///
/// NOTE: `vowifi.sim_check` holds a device lock / performs AT inspection and MUST
/// stay in `_singleShotReadMethods` (never auto-retried). Mutating RPCs such as
/// `wifi.set`, `sim.card_save`, `vpn.merge`, `comm.push_test`, `comm.tg_test`,
/// `comm.push_retry_now`, `vowifi.probe`, and `vowifi.entitlement` are strictly
/// excluded and must go through tracked writes.
bool isSafeAutoRetry(String methodOrPath, Map<String, dynamic>? params) {
  switch (methodOrPath) {
    case '/api/ping':
    case '/api/auth/status':
    case '/api/overview':
    case '/api/realtime_net':
    case '/api/battery':
    case '/api/cellular_ip':
    case '/api/cellular/ip':
    case '/api/cellular_qos':
    case '/api/wifi/clients':
    case '/api/lan/policies':
    case '/api/logs/status':
    case '/api/cockpit/status':
    case '/api/bluetooth/status':
    case 'vpn.status':
    case 'vpn.profiles':
    case 'vpn.nodes':
    case 'vpn.subs':
    case 'vpn.sub_auto_status':
    case 'tailscale.status':
    case 'lan.policies':
    case 'wifi.get':
    case 'traffic.get':
    case 'data.get':
    case 'lock.get':
    case 'power.get':
    case 'perf.get':
    case 'cpu.get':
    case 'zram.get':
    case 'led.get':
    case 'sim.overview':
    case 'sim.switch_status':
    case 'cellular.health':
    case 'comm.push_get':
    case 'job.status':
    case 'vowifi.status':
    case 'vowifi.inbox':
    case 'vowifi.messages':
    case 'vowifi.sms_status':
    case 'vowifi.probe_status':
    case 'vowifi.keepalive_list':
    case 'vowifi.bot_status':
    case 'call.status':
    case 'sms.list':
    case 'euicc.parse_lpa':
    case 'euicc.download_status':
    case 'euicc.op_status':
      return true;
    case 'sms.send':
      return params != null && params['query_only'] == true;
    case 'euicc.overview':
      if (params == null || params['no_reset'] != true) return false;
      if (!params.containsKey('force')) return true;
      return params['force'] == false;
    default:
      return false;
  }
}
