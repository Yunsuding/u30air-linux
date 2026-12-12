"""Common runtime targets for host deployment, offline provisioning and local installs."""
from pathlib import Path

# The executable and systemd unit are installed as a pair, including on
# panel deployments. Never run the executable through LF normalization.
IMS_BINARY = "/opt/mu300/bin/mu300-ims-go"
IMS_UNIT = "/etc/systemd/system/mu300-vowifi.service"
IMS_TARGETS = (IMS_BINARY, IMS_UNIT)


def runtime_files(runtime_base):
    files = [
        (runtime_base / "opt-mu300/bin/mu300-sqc-charge", "/opt/mu300/bin/mu300-sqc-charge", "755"),
        (runtime_base / "opt-mu300/bin/mu300-nfc", "/opt/mu300/bin/mu300-nfc", "755"),
        (runtime_base / "opt-mu300/bin/mu300-power", "/opt/mu300/bin/mu300-power", "755"),
        (runtime_base / "opt-mu300/bin/mu300-api", "/opt/mu300/bin/mu300-api", "755"),
        (runtime_base / "opt-mu300/bin/lan-start", "/opt/mu300/bin/lan-start", "755"),
        *((runtime_base / "opt-mu300/bin" / name, "/opt/mu300/bin/" + name, "755")
          for name in ("wifi-client", "mu300-toolkit", "mu300-traffic", "mu300-backup", "modem-log-drain", "mu300-modem-coldboot")),
        *((runtime_base / "systemd" / name, "/etc/systemd/system/" + name, "644")
          for name in ("mu300-vpn-subscriptions.timer.d/interval.conf",
                       "mu300-vpn-subscriptions.service.d/u30air-merge.conf")),
        (runtime_base / "opt-mu300/bin/hotspot-start", "/opt/mu300/bin/hotspot-start", "755"),
        (runtime_base / "opt-mu300/bin/u30air-wait-uplink", "/opt/mu300/bin/u30air-wait-uplink", "755"),
        (runtime_base / "opt-mu300/bin/mu300-update", "/opt/mu300/bin/mu300-update", "755"),
        (runtime_base / "opt-mu300/bin/mu300-extra", "/opt/mu300/bin/mu300-extra", "755"),
        (runtime_base / "opt-mu300/bin/mu300-at", "/opt/mu300/bin/mu300-at", "755"),
        (runtime_base / "opt-mu300/lib/sim-config.sh", "/opt/mu300/lib/sim-config.sh", "644"),
        (runtime_base / "opt-mu300/bin/mu300-sim", "/opt/mu300/bin/mu300-sim", "755"),
        (runtime_base / "opt-mu300/bin/mu300-sim-u30", "/opt/mu300/bin/mu300-sim-u30", "755"),
        (runtime_base / "opt-mu300/bin/mu300-sim2-start", "/opt/mu300/bin/mu300-sim2-start", "755"),
        (runtime_base / "opt-mu300/bin/mu300-sim2-warmup", "/opt/mu300/bin/mu300-sim2-warmup", "755"),
        (runtime_base / "opt-mu300/bin/mu300-sim-boot-prep", "/opt/mu300/bin/mu300-sim-boot-prep", "755"),
        (runtime_base / "opt-mu300/bin/mobile-data", "/opt/mu300/bin/mobile-data", "755"),
        (runtime_base / "opt-mu300/bin/sms", "/opt/mu300/bin/sms", "755"),
        (runtime_base / "opt-mu300/bin/mu300-sms-forward", "/opt/mu300/bin/mu300-sms-forward", "755"),
        (runtime_base / "opt-mu300/bin/mu300-ussd", "/opt/mu300/bin/mu300-ussd", "755"),
        (runtime_base / "opt-mu300/bin/mu300-vowifi", "/opt/mu300/bin/mu300-vowifi", "755"),
        (runtime_base / "opt-mu300/bin/mu300-ims-go", IMS_BINARY, "755"),
        (runtime_base / "systemd/mu300-atd4.service", "/etc/systemd/system/mu300-atd4.service", "644"),
        (runtime_base / "systemd/mu300-atd5.service", "/etc/systemd/system/mu300-atd5.service", "644"),
        (runtime_base / "systemd/mu300-sim-prepare.service", "/etc/systemd/system/mu300-sim-prepare.service", "644"),
        (runtime_base / "systemd/mu300-sim-warmup.service", "/etc/systemd/system/mu300-sim-warmup.service", "644"),
        (runtime_base / "systemd/mu300-vowifi.service", IMS_UNIT, "644"),
        (runtime_base / "systemd/mu300-atd.service.d/u30air-slot0.conf", "/etc/systemd/system/mu300-atd.service.d/u30air-slot0.conf", "644"),
        (runtime_base / "systemd/mu300-atd2.service.d/u30air-slot0.conf", "/etc/systemd/system/mu300-atd2.service.d/u30air-slot0.conf", "644"),
        (runtime_base / "systemd/mu300-mobile-data.service.d/fast-redial.conf", "/etc/systemd/system/mu300-mobile-data.service.d/fast-redial.conf", "644"),
        (runtime_base / "system-tuning/sysctl.d/90-u30air-emmc.conf", "/etc/sysctl.d/90-u30air-emmc.conf", "644"),
        (runtime_base / "extra-vpn/manifest", "/mnt/mu300-disk/extra/vpn/manifest", "644"),
        (runtime_base / "extra-vpn/bin/mu300-vpn", "/mnt/mu300-disk/extra/vpn/bin/mu300-vpn", "755"),
        (runtime_base / "extra-vpn/lib/vpn/mihomo.sh", "/mnt/mu300-disk/extra/vpn/lib/vpn/mihomo.sh", "755"),
    ]
    for source, _, _ in files:
        if not source.is_file():
            raise FileNotFoundError(source)
    return files


if __name__ == "__main__":
    base = Path(__file__).resolve().parent / "device-runtime"
    for source, dest, mode in runtime_files(base):
        print(source.relative_to(base).as_posix(), dest, mode)
