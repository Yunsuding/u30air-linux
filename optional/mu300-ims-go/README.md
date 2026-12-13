# U30 Air Wi-Fi Calling

The bundled Linux ARM64 service runs `/opt/mu300/bin/mu300-ims-go run` under
`mu300-vowifi.service`. The source directory retains its original name for
compatibility. One service owns the control socket. The default is one IMS session for
the configured SIM. Experimental multi-line mode runs one client per profile. The
service does not invoke a Python launcher or download code at runtime.

## Operation

- Start Wi-Fi Calling from the panel after selecting the standby SIM and its
  carrier or auto profile. Existing `/etc/mu300/vowifi.json` settings and card
  profiles remain usable. Restart the service after changing settings. Never
  start a second instance. The previous `engine` value is ignored by the unit.
- The default mode uses the selected standby slot. Saving several carrier
  policies does not enable multi-line operation. See the opt-in procedure below.
- The live number comes from the current IMS registration. It stays blank if
  the network provides no unique global number. A TS.43 entitlement result or
  saved card label alone cannot verify the number for a self-test.
- The diagnostics download contains only service state, registration counts,
  timestamps and a failure category. The counters reset on service restart.
  Browser audio shows negotiated codec, packet counts, arrival jitter and gaps
  in decoded audio sequence numbers. A gap can also reflect a change of RTP
  payload type. It does not measure end-to-end packet loss.
- SMS submit, SMSC acceptance and confirmed delivery are separate outcomes.
  Requests with an operation ID can be queried for ten minutes in memory.
  A restart loses this cache. Check history before retrying an uncertain send.
- The initial incoming-call policy is rejection. Choose manual pickup to talk
  in the browser. Timed pickup or automatic recording is separate and
  exclusive. The configured whitelist applies before automatic pickup.
  The recorder writes mono WAV under `/run/mu300/voicemail` in RAM, keeping
  up to 10 files or 8 MiB. Reboot clears audio. Transcription sends the
  recording to the configured Gemini endpoint only when enabled with a key.
- Connect the microphone explicitly after the call is established. Use an
  authenticated, trusted HTTPS origin or a loopback port forwarded over SSH.
  For example, forward a local port with
  `ssh -N -L 127.0.0.1:18080:127.0.0.1:8080 user@device` and open
  `http://127.0.0.1:18080`. Plain HTTP on a LAN address cannot access the mic.
  The audio worklet and the authenticated same-origin API exchange bounded
  PCM batches. Only one browser stream may attach to a confirmed manual call.
  Disconnecting audio does not hang up the call. Use the hangup button.
- Media supports 20 ms AMR, AMR-WB and PCMU. This is a local PCM bridge,
  not WebRTC. Use a low-latency connection. Carrier and browser support vary.
  The panel still handles authentication, settings, inbox, push and Telegram.
- The installer compares the binary and unit, checks for a live call or timed
  pickup before replacing them, and checks recovery after restarting an active
  service. Keep the previous complete release for rollback. Never restore
  individual executables or start two daemons to diagnose a registration issue.

## Experimental multi-line standby

1. Keep mobile data on SIM 1. Under **eSIM / VoWiFi → 通话 → 多号码待机**,
   read the eSIM list from SIM 2. Select 2–8 installed operational profiles,
   including the active one. Each must allow switching and Wi-Fi Calling.
   Configure any carrier-specific settings as per-card policies in advance.
   Other profiles use automatic carrier detection. The service ignores global
   single-line carrier and SMSC overrides in this mode.
2. Save the settings. Start the service in an idle test window. Saving alone
   has no effect on an existing session. When enabled, this service can select
   a different profile on startup, after a reconnect or during authentication.
   These operations may trigger a SIM 2 refresh. The last selected profile
   remains selected at shutdown. eUICC notifications are not sent automatically.
3. Check each line separately. The registration count is a status summary.
   Confirm actual incoming SMS on each line, then check again after a refresh
   and a new authentication challenge. A carrier can revoke a session when
   its profile is deselected. The software limit is not a hardware capacity
   claim. The 96 MiB service budget also limits practical concurrency.
4. Choose a sender explicitly for SMS, USSD or dialing. Pending SMS queries
   remain tied to the original line and operation. A retry must never submit
   from another number. A shared inbox keeps up to 500 events across all lines.
   Legacy masked records stay separate when a precise owner cannot be proven.
5. Select manual pickup for interactive calls. The optional busy policy
   `record` answers other lines only after an interactive call connects.
   The default is `reject`. The normal policy applies again when the foreground
   call ends. The busy whitelist matches whole numbers (comma or semicolon
   separated). An empty whitelist permits all callers. Obtain any necessary
   consent first. No automatic announcement is played. Each busy recording
   uses its own audio stream, without browser audio, DTMF, transcription or
   recording push. The RAM file and duration limits above apply globally.
6. Calls block profile changes, including during recording. A line needing a
   new challenge may become unavailable. The selector checks the physical
   card, inventory, profile policy and active identity under exclusive locks.
   It limits switches to twice the line count per five minutes. An unconfirmed
   switch leaves `/etc/mu300/ims-profile-pending.json` across restarts.
   Stop the service and use the panel to read and confirm the actual active
   line before unlocking. The panel independently verifies EF_ICCID. It does
   not retry the switch. Stop multi-line service before card edits or deployment.

This is time-shared authentication with separate SWu and IMS sessions. It does
not enable hardware MEP. Tests use simulated cards, inbound events and media.
Real simultaneous carrier delivery and concurrent voice require field testing.

## Distribution

This component uses the [GNU GPL v3.0](LICENSE). The Web UI runs as a
separate service and uses the private `/run/mu300/vowifi-ctl.sock` and JSON
state. Keep this source tree, build script, license and
[offline source archives and notices](../../standalone/offline-deps/go/README.md)
with the executable in `standalone/device-runtime/opt-mu300/bin/`.

## Offline tests and cross-compilation (`linux/arm64`)

Install Python 3 and Go 1.26.3 or newer on the build host. Keep the repository's
`standalone/offline-deps/go/` directory alongside `optional/`. Run these commands
from `optional/mu300-ims-go/`.

```bash
python build.py --test
python build.py
```

The first command runs host tests. The second writes `dist/mu300-ims-go-linux-arm64`
and checks the ELF architecture. Both use only the local toolchain and bundled
`file://` module proxy, with the checksums in `go.sum`. Go may print
`downloading` while copying files into its module cache. A missing dependency
stops the script. Restore the matching `standalone/offline-deps/go/` tree from the
same release and retry. Its `README.md` lists upstream sources and licenses.

## Carrier Profiles & TS.43 Config (Optional)

If your operator requires custom `ims-go` or TS.43 provisioning rules, place `ims.json` and/or `wfc.json` inside `/etc/mu300/ims-go/` on the device. When `ims.json` is omitted, `mu300-ims-go` starts using resolved U30 Air preset endpoints and standard 3GPP IPsec algorithm defaults (`hmac-sha-1-96`, `hmac-md5-96`, `aes-cbc`, `null`, `trans`).
