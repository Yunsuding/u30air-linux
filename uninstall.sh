#!/usr/bin/env bash
# ==============================================================================
# U30Air Linux — Lightweight WebUI Uninstaller
# ==============================================================================
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "[!] Please run as root: sudo bash uninstall.sh"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$SCRIPT_DIR/standalone/legacy-panel.sh"
if [[ ! -f "$GUARD" && "${SCRIPT_DIR##*/}" == open-source ]]; then
  GUARD="$SCRIPT_DIR/../standalone/legacy-panel.sh"
fi
source "$GUARD"
legacy_panel_lock

echo "[1/3] Stopping and disabling u30air-webui.service ..."
systemctl stop u30air-webui.service 2>/dev/null || true
systemctl disable u30air-webui.service 2>/dev/null || true
rm -f /etc/systemd/system/u30air-webui.service
systemctl daemon-reload

echo "[2/3] Restoring original mu300-mihomo helper if backup exists ..."
if [[ -f /opt/mu300/bin/mu300-mihomo.orig ]]; then
  mv -f /opt/mu300/bin/mu300-mihomo.orig /opt/mu300/bin/mu300-mihomo
fi
rm -f /etc/systemd/system/mu300-vpn.service.d/affinity.conf
rm -f /etc/systemd/system/mu300-vpn-mihomo.service.d/affinity.conf
rmdir /etc/systemd/system/mu300-vpn-mihomo.service.d 2>/dev/null || true
systemctl daemon-reload

echo "[3/3] Removing program files, keeping user policies and the device blocklist ..."
# Keep the list for the existing rules and for a subsequent reinstall. Do not
# remove system rules that could also have been created outside this panel.
cd /opt/u30air-webui || exit 0
rm -rf -- modules web bin service __pycache__
rm -f -- server.py .sessions.json
echo "Settings, blocklist and notification destinations are retained. Review them before reinstalling."

echo "[✓] Legacy WebUI uninstall complete."
