# mu300-ims-go (Optional External VoWiFi Engine)

`mu300-ims-go` is an optional, standalone **GNU GPL v3.0** companion binary for U30Air Linux (`u30air-linux`).  
It integrates [`github.com/damonto/ims-go`](https://github.com/damonto/ims-go) (GPL-3.0) with a zero-CGO (`CGO_ENABLED=0`) `linux/arm64` build, providing:

- Userspace **SWu/IKEv2 + gVisor Netstack** VoWiFi tunnel (compatible with `default`, `direct` via `SO_MARK=0x2d0`, and pure-Go RFC 1928 `socks5` TCP/UDP Relay).
- Short-lived per-command lock bridge over U30 Air's secondary AT FIFO (`/run/mu300-at4` for SIM 2, `/run/mu300-at` for SIM 1) so SIM 1 WAN traffic stays uninterrupted.
- **SMS-over-IP**, multi-turn **USSI (USSD over IMS)**, **GSMA TS.43 / WFC Entitlement** checks (via optional `/etc/mu300/ims-go/{ims.json,wfc.json}`), and **IMS voice call signaling + DTMF**.

## Licensing & Process Isolation

- This directory (`optional/mu300-ims-go/`) is licensed under the **GNU General Public License v3.0** (see [`LICENSE`](LICENSE)) due to linking [`github.com/damonto/ims-go`](https://github.com/damonto/ims-go).
- The core `u30air-linux` WebUI and system utilities remain **MIT licensed** and interact with `mu300-ims-go` **solely as an external OS child process** via `/run/mu300/vowifi-ctl.sock` and JSON state files.
- Modular separation between SIM reader, underlay transport, lifecycle manager, and USSI/TS.43/call control follows clean-room engineering design inspired by standard open modem controllers.

## Cross-Compilation (`linux/arm64`)

```bash
python build.py
# Or manually:
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o dist/mu300-ims-go-linux-arm64 .
```

## Carrier Profiles & TS.43 Config (Optional)

If your operator requires custom `ims-go` or TS.43 provisioning rules, place `ims.json` and/or `wfc.json` inside `/etc/mu300/ims-go/` on the device. When `ims.json` is omitted, `mu300-ims-go` starts using resolved U30 Air preset endpoints and standard 3GPP IPsec algorithm defaults (`hmac-sha-1-96`, `hmac-md5-96`, `aes-cbc`, `null`, `trans`).
