#!/usr/bin/env bash
# ==============================================================================
# U30Air Linux — Lightweight WebUI & Hardware Enhancement Installer
# Target Device: ZTE U30 Air 5G (Unisoc T760 / UMS9620, Ubuntu 24.04 ARM64)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_DIR="${SCRIPT_DIR}/u30air-webui"
INSTALL_DIR="/opt/u30air-webui"
MU300_BIN_DIR="/opt/mu300/bin"

OPT_ALL=0
OPT_MIHOMO=0
OPT_BATTERY=0
OPT_KEEP_ONLINE=0
OPT_DISABLE_COCKPIT=0
NON_INTERACTIVE=0

usage() {
  cat <<EOF
Usage: sudo bash install.sh [OPTIONS]

Options:
  --all                   Enable all recommended hardware & performance optimizations
  --optimize-mihomo       Bind Mihomo to Cortex-A76 big cores (CPU 4-7) & install Unix socket helper
  --enable-battery-limit  Install SQC hardware charge limiter (default 80% stop / 75% resume if unconfigured)
  --keep-online           Keep 5G cellular online when Wi-Fi is idle (*_WIFI_IDLE=0, *_RADIO_IDLE=keep)
  --disable-cockpit       Stop and disable cockpit.socket (frees ~110MB RAM)
  -y, --yes               Run non-interactively with selected flags (defaults to --all if none given)
  -h, --help              Show this help message
EOF
}

ensure_power_conf() {
  mkdir -p /etc/mu300
  touch /etc/mu300/power.conf
}

set_kv() {
  local file="$1" key="$2" val="$3"
  if grep -q "^${key}=" "${file}" 2>/dev/null; then
    sed -i "s|^${key}=.*|${key}=${val}|" "${file}"
  else
    printf '%s=%s\n' "${key}" "${val}" >> "${file}"
  fi
}

POWER_CONF_CHANGED=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)
      OPT_ALL=1
      shift
      ;;
    --optimize-mihomo)
      OPT_MIHOMO=1
      shift
      ;;
    --enable-battery-limit)
      OPT_BATTERY=1
      shift
      ;;
    --keep-online)
      OPT_KEEP_ONLINE=1
      shift
      ;;
    --disable-cockpit)
      OPT_DISABLE_COCKPIT=1
      shift
      ;;
    -y|--yes)
      NON_INTERACTIVE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[!] Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [[ "${EUID}" -ne 0 ]]; then
  echo "[!] Please run this installer as root: sudo bash install.sh"
  exit 1
fi

if [[ ! -d "${SRC_DIR}" ]]; then
  echo "[!] Source directory not found: ${SRC_DIR}"
  exit 1
fi

if [[ "${OPT_ALL}" -eq 1 ]]; then
  OPT_MIHOMO=1
  OPT_BATTERY=1
  OPT_KEEP_ONLINE=1
  OPT_DISABLE_COCKPIT=1
elif [[ "${NON_INTERACTIVE}" -eq 1 && "${OPT_MIHOMO}" -eq 0 && "${OPT_BATTERY}" -eq 0 && "${OPT_KEEP_ONLINE}" -eq 0 && "${OPT_DISABLE_COCKPIT}" -eq 0 ]]; then
  OPT_MIHOMO=1
  OPT_BATTERY=1
  OPT_KEEP_ONLINE=1
  OPT_DISABLE_COCKPIT=1
elif [[ -t 0 && "${OPT_MIHOMO}" -eq 0 && "${OPT_BATTERY}" -eq 0 && "${OPT_KEEP_ONLINE}" -eq 0 && "${OPT_DISABLE_COCKPIT}" -eq 0 ]]; then
  echo "=================================================================="
  echo "  U30Air Linux (ZTE U30 Air) Lightweight WebUI & Optimization Suite"
  echo "=================================================================="
  read -r -p "Apply all recommended optimizations (A76 big-core Mihomo, 80% charge limit, 5G keep-online, disable Cockpit)? [Y/n]: " ans
  ans="${ans:-Y}"
  if [[ "${ans}" =~ ^[Yy]$ ]]; then
    OPT_MIHOMO=1
    OPT_BATTERY=1
    OPT_KEEP_ONLINE=1
    OPT_DISABLE_COCKPIT=1
  fi
fi

echo "[1/6] Installing u30air-webui files to ${INSTALL_DIR} ..."
mkdir -p "${INSTALL_DIR}/web" "${INSTALL_DIR}/modules" "${INSTALL_DIR}/web/modules" "${INSTALL_DIR}/bin" "${INSTALL_DIR}/service"
cp -f "${SRC_DIR}/server.py" "${INSTALL_DIR}/server.py"
rm -f "${INSTALL_DIR}/modules/"*.py "${INSTALL_DIR}/vpn_overlay.json"
if [[ -d "${SRC_DIR}/modules" ]] && compgen -G "${SRC_DIR}/modules/*.py" >/dev/null; then
  cp -f "${SRC_DIR}/modules/"*.py "${INSTALL_DIR}/modules/"
  chmod 644 "${INSTALL_DIR}/modules/"*.py
fi
cp -f "${SRC_DIR}/web/index.html" "${INSTALL_DIR}/web/index.html"
cp -f "${SRC_DIR}/web/app.css" "${INSTALL_DIR}/web/app.css"
cp -f "${SRC_DIR}/web/app.js" "${INSTALL_DIR}/web/app.js"
rm -f "${INSTALL_DIR}/web/modules/"*.js
if [[ -d "${SRC_DIR}/web/modules" ]] && compgen -G "${SRC_DIR}/web/modules/*.js" >/dev/null; then
  cp -f "${SRC_DIR}/web/modules/"*.js "${INSTALL_DIR}/web/modules/"
  chmod 644 "${INSTALL_DIR}/web/modules/"*.js
fi
if [[ -f "${SRC_DIR}/web/jsqr.min.js" ]]; then
  cp -f "${SRC_DIR}/web/jsqr.min.js" "${INSTALL_DIR}/web/jsqr.min.js"
fi
rm -f "${INSTALL_DIR}/web/tailwindcss.js"
cp -f "${SRC_DIR}/bin/mu300-mihomo" "${INSTALL_DIR}/bin/mu300-mihomo"
cp -f "${SRC_DIR}/bin/mu300-sqc-charge" "${INSTALL_DIR}/bin/mu300-sqc-charge"
if [[ -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/mu300-euicc" ]]; then
  mkdir -p "${MU300_BIN_DIR}"
  cp -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/mu300-euicc" "${MU300_BIN_DIR}/mu300-euicc"
  chmod 755 "${MU300_BIN_DIR}/mu300-euicc"
  ln -sf "${MU300_BIN_DIR}/mu300-euicc" /usr/local/bin/mu300-euicc
fi
if [[ -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/lpac" ]]; then
  mkdir -p "${MU300_BIN_DIR}"
  cp -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/lpac" "${MU300_BIN_DIR}/lpac"
  chmod 755 "${MU300_BIN_DIR}/lpac"
fi
if [[ -d "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/lib/vowifi" ]]; then
  mkdir -p /opt/mu300/lib/vowifi
  cp -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/lib/vowifi/"*.py /opt/mu300/lib/vowifi/
  chmod 644 /opt/mu300/lib/vowifi/*.py
fi
if [[ -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/mu300-vowifi" ]]; then
  mkdir -p "${MU300_BIN_DIR}"
  cp -f "${SCRIPT_DIR}/standalone/device-runtime/opt-mu300/bin/mu300-vowifi" "${MU300_BIN_DIR}/mu300-vowifi"
  chmod 755 "${MU300_BIN_DIR}/mu300-vowifi"
  ln -sf "${MU300_BIN_DIR}/mu300-vowifi" /usr/local/bin/mu300-vowifi
fi
if [[ -f "${SCRIPT_DIR}/standalone/device-runtime/systemd/mu300-vowifi.service" ]]; then
  cp -f "${SCRIPT_DIR}/standalone/device-runtime/systemd/mu300-vowifi.service" /etc/systemd/system/mu300-vowifi.service
  chmod 644 /etc/systemd/system/mu300-vowifi.service
fi
cp -f "${SRC_DIR}/service/"* "${INSTALL_DIR}/service/"
chmod 755 "${INSTALL_DIR}/server.py" "${INSTALL_DIR}/bin/mu300-mihomo" "${INSTALL_DIR}/bin/mu300-sqc-charge"

echo "[2/6] Configuring systemd journald 8MB cap (eMMC protection) ..."
mkdir -p /etc/systemd/journald.conf.d
cp -f "${SRC_DIR}/service/10-mu300-journald.conf" /etc/systemd/journald.conf.d/10-mu300-journald.conf
systemctl restart systemd-journald || true

if [[ "${OPT_MIHOMO}" -eq 1 ]]; then
  echo "[3/6] Applying Mihomo Cortex-A76 big-core affinity (CPU 4-7) & Unix socket helper ..."
  mkdir -p "${MU300_BIN_DIR}"
  if [[ -f "${MU300_BIN_DIR}/mu300-mihomo" && ! -f "${MU300_BIN_DIR}/mu300-mihomo.orig" ]]; then
    cp -a "${MU300_BIN_DIR}/mu300-mihomo" "${MU300_BIN_DIR}/mu300-mihomo.orig"
  fi
  cp -f "${SRC_DIR}/bin/mu300-mihomo" "${MU300_BIN_DIR}/mu300-mihomo"
  chmod 755 "${MU300_BIN_DIR}/mu300-mihomo"
  ln -sf "${MU300_BIN_DIR}/mu300-mihomo" /usr/local/bin/mu300-mihomo

  mkdir -p /etc/systemd/system/mu300-vpn.service.d
  cp -f "${SRC_DIR}/service/mihomo-affinity.conf" /etc/systemd/system/mu300-vpn.service.d/affinity.conf
  rm -f /etc/systemd/system/mu300-vpn-mihomo.service.d/affinity.conf
  rmdir /etc/systemd/system/mu300-vpn-mihomo.service.d 2>/dev/null || true
else
  echo "[3/6] Skipping Mihomo optimization (pass --optimize-mihomo to enable)."
fi

if [[ "${OPT_BATTERY}" -eq 1 ]]; then
  echo "[4/6] Installing SQC hardware battery charge limiter (preserving custom CHARGE_TO if set) ..."
  mkdir -p "${MU300_BIN_DIR}" /etc/mu300
  cp -f "${SRC_DIR}/bin/mu300-sqc-charge" "${MU300_BIN_DIR}/mu300-sqc-charge"
  chmod 755 "${MU300_BIN_DIR}/mu300-sqc-charge"
  ensure_power_conf
  cur_limit="$(awk -F= '/^CHARGE_TO=/{print $2; exit}' /etc/mu300/power.conf 2>/dev/null || true)"
  if [[ -z "${cur_limit}" || "${cur_limit}" == "100" ]]; then
    set_kv /etc/mu300/power.conf CHARGE_TO 80
    set_kv /etc/mu300/power.conf RESUME_AT 75
    POWER_CONF_CHANGED=1
  else
    echo "[*] Keeping existing CHARGE_TO=${cur_limit}% in /etc/mu300/power.conf."
  fi
else
  echo "[4/6] Skipping SQC battery charge limit (pass --enable-battery-limit to enable)."
fi

if [[ "${OPT_KEEP_ONLINE}" -eq 1 ]]; then
  echo "[5/6] Configuring 5G cellular & Wi-Fi keep-online in /etc/mu300/power.conf ..."
  ensure_power_conf
  keep_added=0
  for kv in \
    "plugged_WIFI_IDLE=0" \
    "plugged_RADIO_IDLE=keep" \
    "battery_WIFI_IDLE=0" \
    "battery_RADIO_IDLE=keep" \
    "saver_WIFI_IDLE=0" \
    "saver_RADIO_IDLE=keep"; do
    key="${kv%%=*}"
    val="${kv#*=}"
    if ! grep -q "^${key}=" /etc/mu300/power.conf 2>/dev/null; then
      set_kv /etc/mu300/power.conf "${key}" "${val}"
      keep_added=1
      POWER_CONF_CHANGED=1
    fi
  done
  if [[ "${keep_added}" -eq 0 ]]; then
    echo "[*] Keeping existing keep-online profile settings in /etc/mu300/power.conf."
  fi
else
  echo "[5/6] Skipping keep-online power tuning (pass --keep-online to enable)."
fi

if [[ "${OPT_DISABLE_COCKPIT}" -eq 1 ]]; then
  echo "[*] Disabling Cockpit (9090) to save ~110MB RAM ..."
  systemctl stop cockpit.socket cockpit.service 2>/dev/null || true
  systemctl disable cockpit.socket cockpit.service 2>/dev/null || true
fi

echo "[6/6] Enabling Dual-SIM AT brokers (if standalone runtime is present) and starting u30air-webui.service on port 8080 ..."
RT_DIR="${SCRIPT_DIR}/standalone/device-runtime"
if [[ -d "${RT_DIR}" ]]; then
  install -D -o root -g root -m 644 "${RT_DIR}/opt-mu300/lib/sim-config.sh" /opt/mu300/lib/sim-config.sh
  for b in mu300-api mu300-nfc mu300-sim mu300-sim-u30 mu300-sim2-start mu300-sim2-warmup mu300-sim-boot-prep mobile-data sms mu300-ussd; do
    if [[ -f "${RT_DIR}/opt-mu300/bin/${b}" ]]; then
      install -D -o root -g root -m 755 "${RT_DIR}/opt-mu300/bin/${b}" "/opt/mu300/bin/${b}"
    fi
  done
  ln -sf /opt/mu300/bin/mu300-nfc /usr/local/bin/mu300-nfc 2>/dev/null || true
  for u in mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service; do
    if [[ -f "${RT_DIR}/systemd/${u}" ]]; then
      install -D -o root -g root -m 644 "${RT_DIR}/systemd/${u}" "/etc/systemd/system/${u}"
    fi
  done
  install -D -o root -g root -m 644 "${RT_DIR}/systemd/mu300-atd.service.d/u30air-slot0.conf" /etc/systemd/system/mu300-atd.service.d/u30air-slot0.conf
  install -D -o root -g root -m 644 "${RT_DIR}/systemd/mu300-atd2.service.d/u30air-slot0.conf" /etc/systemd/system/mu300-atd2.service.d/u30air-slot0.conf
  install -D -o root -g root -m 644 "${RT_DIR}/systemd/mu300-mobile-data.service.d/fast-redial.conf" /etc/systemd/system/mu300-mobile-data.service.d/fast-redial.conf
fi
mkdir -p /etc/modules-load.d
printf 'i2c-dev\n' > /etc/modules-load.d/mu300-i2c.conf
modprobe i2c-dev 2>/dev/null || true
if [[ -x /opt/mu300/bin/mu300-nfc ]] && /opt/mu300/bin/mu300-nfc supported 2>/dev/null; then
  /opt/mu300/bin/mu300-nfc sync >/dev/null 2>&1 || true
fi
cp -f "${SRC_DIR}/service/u30air-webui.service" /etc/systemd/system/u30air-webui.service
systemctl daemon-reload
systemctl enable mu300-atd4.service mu300-atd5.service mu300-sim-prepare.service mu300-sim-warmup.service 2>/dev/null || true
if [[ -x /opt/mu300/bin/mu300-sim-boot-prep ]]; then
  /opt/mu300/bin/mu300-sim-boot-prep enable-live || true
fi
systemctl enable u30air-webui.service
systemctl restart u30air-webui.service

if [[ "${POWER_CONF_CHANGED}" -eq 1 ]] && systemctl is-active --quiet mu300-power.service 2>/dev/null; then
  systemctl restart mu300-power.service || true
fi

if systemctl is-active --quiet mu300-vpn.service 2>/dev/null; then
  systemctl restart mu300-vpn.service || true
fi

if systemctl is-active --quiet mu300-vowifi.service 2>/dev/null; then
  systemctl restart mu300-vowifi.service || true
fi

LAN_IP="$(ip -4 addr show br-lan 2>/dev/null | awk '/inet / {split($2,a,"/"); print a[1]; exit}')"
LAN_IP="${LAN_IP:-192.168.78.1}"

echo ""
echo "=================================================================="
echo "  U30Air Linux Web Console installed and running!"
echo "  Web Console URL: http://${LAN_IP}:8080/"
echo "=================================================================="
