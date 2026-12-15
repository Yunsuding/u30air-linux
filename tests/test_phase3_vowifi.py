import collections
from datetime import date, datetime, timedelta, timezone
import hashlib
import hmac
import importlib.machinery
import importlib.util
import json
import os
import re
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

OPEN_SOURCE_ROOT = Path(__file__).resolve().parents[1]
STANDALONE_CANDIDATES = [
    OPEN_SOURCE_ROOT / "standalone",
    OPEN_SOURCE_ROOT.parent / "standalone",
]
STANDALONE_DIR = next((p for p in STANDALONE_CANDIDATES if p.is_dir()), STANDALONE_CANDIDATES[0])

VOWIFI_LIB_DIR = STANDALONE_DIR / "device-runtime" / "opt-mu300" / "lib"
if str(VOWIFI_LIB_DIR) not in sys.path:
    sys.path.insert(0, str(VOWIFI_LIB_DIR))

from vowifi import crypto, ikev2_esp, ims_sip, presets, push_extra, sim_aka, sms_pdu, sms_store, tg_bot  # noqa: E402

SPEC_SERVER = importlib.util.spec_from_file_location("u30air_oss_server_p3", OPEN_SOURCE_ROOT / "u30air-webui" / "server.py")
SERVER = importlib.util.module_from_spec(SPEC_SERVER)
SPEC_SERVER.loader.exec_module(SERVER)

VOWIFI_BIN_PATH = STANDALONE_DIR / "device-runtime" / "opt-mu300" / "bin" / "mu300-vowifi"
LOADER_VOWIFI = importlib.machinery.SourceFileLoader("mu300_oss_vowifi_p3", str(VOWIFI_BIN_PATH))
SPEC_VOWIFI = importlib.util.spec_from_loader("mu300_oss_vowifi_p3", LOADER_VOWIFI)
VOWIFI_CLI = importlib.util.module_from_spec(SPEC_VOWIFI)
LOADER_VOWIFI.exec_module(VOWIFI_CLI)


def _encode_bcd_semi(digits: str) -> bytes:
    nibs = [int(c) for c in digits]
    if len(nibs) % 2 == 1:
        nibs.append(0x0F)
    return bytes((nibs[i + 1] << 4) | nibs[i] for i in range(0, len(nibs), 2))


def _build_deliver_rp_data(rp_mr: int, sender: str, tp_ud: bytes, dcs: int, udl: int, udhi: bool = False, alpha: bool = False) -> bytes:
    if alpha:
        packed_s, s_septets = sms_pdu.pack_gsm7(sender)
        n_nibbles = ((s_septets * 7) + 3) // 4
        tp_oa = bytes([n_nibbles, 0xD0]) + packed_s
    else:
        digits = sender.lstrip("+")
        ton_npi = 0x91 if sender.startswith("+") else 0x81
        tp_oa = bytes([len(digits), ton_npi]) + _encode_bcd_semi(digits)
    fo = 0x44 if udhi else 0x04
    scts = bytes([0x62, 0x21, 0x11, 0x01, 0x50, 0x00, 0x00])
    tpdu = bytes([fo]) + tp_oa + bytes([0x00, dcs]) + scts + bytes([udl]) + tp_ud
    return bytes([0x01, rp_mr, 0x01, 0x91, 0x00, 0x41, len(tpdu)]) + tpdu


class OpenSourcePhase3VoWiFiTests(unittest.TestCase):
    def test_crypto_aes_cbc_gcm_and_xcbc_vectors(self):
        info = crypto.libcrypto_info()
        self.assertTrue(info["ok"], msg=f"libcrypto unavailable on test host: {info}")

        k16 = bytes.fromhex("000102030405060708090a0b0c0d0e0f")
        k32 = k16 * 2
        iv16 = bytes.fromhex("101112131415161718191a1b1c1d1e1f")
        plain = b"U30Air-Phase3-CBC-32bytes-Payload"[:32]
        for k in (k16, k32):
            ct = crypto.aes_cbc_encrypt(k, iv16, plain)
            self.assertEqual(crypto.aes_cbc_decrypt(k, iv16, ct), plain)

        iv12 = bytes(range(12))
        for k in (k16, k32):
            ct, tag = crypto.aes_gcm_encrypt(k, iv12, b"IKEv2-AAD", b"Hello-VoWiFi-GCM")
            self.assertEqual(crypto.aes_gcm_decrypt(k, iv12, b"IKEv2-AAD", ct, tag), b"Hello-VoWiFi-GCM")
            bad_tag = bytes([tag[0] ^ 0xFF]) + tag[1:]
            with self.assertRaises(ValueError):
                crypto.aes_gcm_decrypt(k, iv12, b"IKEv2-AAD", ct, bad_tag)

        self.assertEqual(crypto.aes_xcbc_prf_128(k16, b"").hex(), "75f0251d528ac01c4573dfd584d79f29")
        self.assertEqual(crypto.aes_xcbc_prf_128(k16, bytes(range(20))).hex(), "47f51b4564966215b8985c63055ed308")
        self.assertEqual(len(crypto.ike_prf_plus(5, k16, b"seed", 80)), 80)

    def test_crypto_dh_ecp_and_eap_aka_prf(self):
        for g in (2, 14, 19, 20):
            priv_a, pub_a = crypto.generate_dh_keypair(g)
            priv_b, pub_b = crypto.generate_dh_keypair(g)
            self.assertEqual(crypto.compute_dh_shared(g, priv_a, pub_b), crypto.compute_dh_shared(g, priv_b, pub_a))

        ident = b"0204041234567890@nai.epc.mnc004.mcc204.pub.3gppnetwork.org"
        ck = bytes(range(16))
        ik = bytes(range(16, 32))
        mk, ke, ka, msk, emsk = crypto.derive_eap_aka_keys(ident, ck, ik)
        self.assertEqual((len(mk), len(ke), len(ka), len(msk), len(emsk)), (20, 16, 16, 64, 64))
        self.assertNotEqual(ke[:16], hashlib.sha1(mk).digest()[:16])

        ckp, ikp, kep, kap, kre, mskp, emskp = crypto.derive_eap_aka_prime_keys(
            ident, ck, ik, b"WLAN", b"\x01\x02\x03\x04\x05\x06"
        )
        self.assertEqual((len(ckp), len(ikp), len(kep), len(kap), len(kre), len(mskp), len(emskp)), (16, 16, 16, 32, 32, 64, 64))

    def test_presets_and_sim_aka_parsers(self):
        self.assertEqual(presets.DEFAULT_PRESET, "vodafone_nl")
        all_p = {p["id"]: p for p in presets.list_presets()}
        self.assertIn("vodafone_nl", all_p)
        self.assertIn("voxi_uk", all_p)
        self.assertEqual(all_p["voxi_uk"]["mcc"] + all_p["voxi_uk"]["mnc"], "23415")

        d_nl = presets.derive_3gpp_fqdns("204041234567890", mnc_len=2)
        self.assertEqual(d_nl["epdg_fqdn"], "epdg.epc.mnc004.mcc204.pub.3gppnetwork.org")
        self.assertEqual(all_p["three_hk"]["epdg_host"], "wlan.three.com.hk")
        self.assertEqual(all_p["ctexcel_uk"]["epdg_host"], "epdg.epc.mnc033.mcc234.pub.3gppnetwork.org")
        self.assertEqual(presets.match_preset_by_plmn("234", "33")["id"], "ctexcel_uk")
        self.assertEqual(all_p["giffgaff_uk"]["sip_transport"], "tcp")
        self.assertEqual(all_p["voxi_uk"]["sip_transport"], "tcp")
        self.assertEqual(sim_aka.format_cla_for_channel(7), 0x43)
        self.assertEqual(sim_aka.decode_imsi_bcd(bytes([0x08, 0x29, 0x40, 0x40, 0x21, 0x43, 0x65, 0x87, 0x09])), "204041234567890")
        self.assertTrue(sim_aka.is_blank_seed_identity("89111111111111111111", ""))
        psi_rec = bytes([0x80, 12]) + b"sip:ims.test" + b"\xFF\xFF"
        self.assertEqual(sim_aka.decode_ef_psismsc(psi_rec), "sip:ims.test")
        self.assertEqual(sim_aka.decode_ef_psismsc(psi_rec + b"\x00"), "")

    def test_ikev2_esp_sms_and_sip(self):
        reasm = ikev2_esp.IkeFragmentReassembler()
        self.assertIsNone(reasm.add_fragment(1, 2, 2, 0, b"B"))
        self.assertEqual(reasm.add_fragment(1, 1, 2, ikev2_esp.PL_IDr, b"A"), (ikev2_esp.PL_IDr, b"AB"))

        k_aut = b"\x22" * 16
        eap_pkt = ikev2_esp.build_eap_aka_packet(
            ikev2_esp.EAP_REQUEST, 3, ikev2_esp.EAP_TYPE_AKA, ikev2_esp.AKA_SUB_CHALLENGE,
            [(ikev2_esp.AT_RAND, b"\x00\x00" + b"\x33" * 16)],
            k_aut=k_aut,
        )
        self.assertTrue(ikev2_esp.verify_eap_aka_mac(eap_pkt, ikev2_esp.EAP_TYPE_AKA, k_aut))

        sample_ip = b"\x45\x00\x00\x20" + os.urandom(28)
        tx = ikev2_esp.EspSa(0xCAFEBABE, ikev2_esp.ENCR_AES_GCM_16, b"\x03" * 20)
        rx = ikev2_esp.EspSa(0xCAFEBABE, ikev2_esp.ENCR_AES_GCM_16, b"\x03" * 20)
        wire = tx.encrypt(sample_ip, next_header=4)
        self.assertEqual(rx.decrypt(wire), (sample_ip, 4))
        with self.assertRaises(ValueError):
            rx.decrypt(wire)

        ud1, ud1_cnt = sms_pdu.pack_gsm7("Code: €849201")
        dec = sms_pdu.decode_rp_data(_build_deliver_rp_data(3, "VOXI", ud1, dcs=0x00, udl=ud1_cnt, alpha=True))
        self.assertEqual(dec["sender"], "VOXI")
        self.assertEqual(dec["text"], "Code: €849201")

        msg = ims_sip.parse_sip_message(b"SIP/2.0 401 Unauthorized\r\nWWW-Authenticate: Digest realm=\"ims\",nonce=\"AQIDBAUGBwgJCgsMDQ4PEA==\",algorithm=AKAv2-MD5,qop=\"auth\"\r\nContent-Length: 0\r\n\r\n")
        chal = ims_sip.parse_auth_challenge(msg["headers"]["www-authenticate"][0])
        dig = ims_sip.compute_digest_aka_response("AKAv2-MD5", "u", chal["realm"], chal["nonce"], "REGISTER", "sip:ims", b"RES", b"\x01" * 16, b"\x02" * 16, cnonce="1122")
        self.assertEqual(len(dig["response"]), 32)

        dev_id = ikev2_esp.encode_device_identity_notify("353915101234567", 1)
        self.assertEqual(dev_id, struct.pack("!HB", 9, 1) + bytes.fromhex("53935101214365f7"))
        self.assertEqual(ikev2_esp._parse_cp_reply(struct.pack("!B3xHHI", ikev2_esp.CP_CFG_REPLY, 24, 4, 90))["liveness_timeout"], 90)
        notif_rsp, _ = ikev2_esp.handle_eap_aka_request(struct.pack("!BBHB", 1, 2, 5, 2), "u@nai", None)
        self.assertEqual(notif_rsp, struct.pack("!BBHB", 2, 2, 5, 2))
        nak_rsp, _ = ikev2_esp.handle_eap_aka_request(struct.pack("!BBHB", 1, 3, 5, 18), "u@nai", None)
        self.assertEqual(nak_rsp, struct.pack("!BBHB", 2, 3, 7, 3) + b"\x32\x17")
        for code in (9000, 11011, 41101):
            self.assertIn(code, ikev2_esp.NOTIFY_NAMES)
        self.assertEqual(ikev2_esp._pack_ts_all("ipv4")[0], 2)

        child_sa = ikev2_esp.build_child_sa_payload(b"\x11\x22\x33\x44", include_gcm=True)
        last1, _, plen1, pnum1, proto1, spisz1, _ = struct.unpack("!BBHBBBB", child_sa[:8])
        self.assertEqual((last1, pnum1, proto1, spisz1), (2, 1, 3, 4))
        last2, _, plen2, pnum2, proto2, spisz2, _ = struct.unpack("!BBHBBBB", child_sa[plen1:plen1 + 8])
        self.assertEqual((last2, pnum2, proto2, spisz2), (0, 2, 3, 4))
        self.assertEqual(plen1 + plen2, len(child_sa))

        cli = ims_sip.ImsSipClient("10.1.0.2", "10.2.0.1", ims_domain="ims.test", impi="u@ims.test", impu="sip:u@ims.test", imei="353915101234567")
        _, b_hdrs, i_hdrs = cli._build_register_base_headers(3600)
        b_map = {k.lower(): v for k, v in b_hdrs}
        i_map = {k.lower(): v for k, v in i_hdrs}
        self.assertIn("+g.3gpp.smsip", b_map["contact"])
        uri_part = b_map["contact"].split(">", 1)[0]
        self.assertEqual(uri_part.count("@"), 1)
        self.assertTrue(uri_part.startswith("<sip:u@10.1.0.2:"))
        self.assertEqual(b_map["p-access-network-info"], "IEEE-802.11")
        self.assertIn("ealg=aes-cbc", b_map["security-client"])
        self.assertIn("ealg=null", b_map["security-client"])
        self.assertNotIn("authorization", b_map)
        self.assertIn('nonce=""', i_map["authorization"])

    def test_config_masking_and_server_api(self):
        with tempfile.TemporaryDirectory(prefix="u30air-oss-vowifi-") as td:
            td_p = Path(td)
            with mock.patch.object(VOWIFI_CLI, "CONF_FILE", str(td_p / "vowifi.json")), \
                 mock.patch.object(VOWIFI_CLI, "STATUS_FILE", str(td_p / "status.json")), \
                 mock.patch.object(VOWIFI_CLI, "MESSAGES_FILE", str(td_p / "messages.json")), \
                 mock.patch.object(VOWIFI_CLI, "EVENTS_FILE", str(td_p / "events.jsonl")), \
                 mock.patch.object(SERVER, "_get_vowifi_module", return_value=VOWIFI_CLI), \
                 mock.patch.object(SERVER, "_systemctl_flag", return_value=False):
                r = SERVER.handle_vowifi_api("vowifi.config_set", {"socks5_pass": "secret123", "preset": "voxi_uk"})
                self.assertEqual(r["ok"], 1)
                self.assertNotIn("socks5_pass", r["config"])
                self.assertTrue(r["config"]["socks5_pass_set"])
                self.assertEqual(SERVER.handle_vowifi_api("vowifi.send_sms", {"to": "bad", "text": "x"})["ok"], 0)
                with self.assertRaises(ValueError):
                    VOWIFI_CLI.validate_and_save_config({"apn": "bad apn!"})
                pol_cfg = VOWIFI_CLI.validate_and_save_config({"preset": "voxi_uk", "save_for_iccid": "8944101234567890123"})
                self.assertIn("894410••••••0123", VOWIFI_CLI.sanitize_config(pol_cfg)["card_policies"])
                merged, hit = VOWIFI_CLI.apply_card_policy("8944101234567890123", VOWIFI_CLI.validate_and_save_config({"preset": "vodafone_nl"}))
                self.assertTrue(hit)
                self.assertEqual(merged["preset"], "voxi_uk")

        self.assertIsNotNone(sim_aka._get_euicc_module())
        with mock.patch.object(SERVER, "_VOWIFI_MOD", None), \
             mock.patch.object(SERVER, "VOWIFI_BIN_CANDIDATES", (str(VOWIFI_BIN_PATH),)):
            self.assertIsNotNone(SERVER._get_vowifi_module())

    def test_p0_p1_p2_bidirectional_store_push_and_bot(self):
        # Bidirectional Gm SA + LV RP-DATA + OTP + SCTS TZ
        gm = ikev2_esp.GmEspSa(100, 200, b"\x11" * 16, b"\x22" * 20, local_ip="10.0.0.2", pcscf_ip="10.1.0.1", port_c=50601, port_s=50600, local_port_c=45453, local_port_s=45454)
        w1 = gm.wrap_ip_packet(b"\x45\x00\x00\x20\x00\x01\x00\x00\x40\x06\x00\x00\x0a\x00\x00\x02\x0a\x01\x00\x01" + struct.pack("!HHII", 45453, 50600, 1, 0))
        w4 = gm.wrap_ip_packet(b"\x45\x00\x00\x20\x00\x02\x00\x00\x40\x06\x00\x00\x0a\x00\x00\x02\x0a\x01\x00\x01" + struct.pack("!HHII", 45454, 50601, 2, 0))
        self.assertEqual(struct.unpack("!II", w1[20:28])[0], 200)
        self.assertEqual(struct.unpack("!II", w4[20:28])[0], 100)

        self.assertEqual(sms_store.extract_otp_code("OTP for your request is '3B1AH'. It will expire in 20 minutes."), "3B1AH")
        self.assertEqual(sms_store.extract_otp_code("It will expire in 20 minutes."), "")
        exp_utc = datetime(2026, 12, 11, 11, 5, 8, tzinfo=timezone.utc).astimezone().strftime("%Y-%m-%d %H:%M:%S")
        self.assertEqual(sms_pdu._decode_scts(bytes([0x62, 0x21, 0x11, 0x11, 0x50, 0x80, 0x00])), exp_utc)

        with tempfile.TemporaryDirectory(prefix="u30air-oss-p1p2-") as td:
            td_p = Path(td)
            msg_f = str(td_p / "messages.json")
            ka_f = str(td_p / "keepalive.json")
            retry_f = str(td_p / "retry.json")
            sms_store.append_message({
                "id": "in-1",
                "direction": "inbound",
                "kind": "sms",
                "slot": 2,
                "iccid_masked": "894410••••••9000",
                "channel": "vowifi",
                "unread": True,
                "peer": "=SUM(A1)",
                "text": "<b>Your verification code is '3B1AH'</b>",
                "otp_code": "",
                "time": "2026-12-11 19:05:08",
            }, path=msg_f)
            grouped = sms_store.merge_and_group_threads(sms_store.load_messages(path=msg_f))
            self.assertEqual(grouped["total_unread"], 1)
            self.assertEqual(grouped["items"][0]["otp_code"], "3B1AH")
            csv_p = sms_store.export_messages_payload(grouped["items"], fmt="csv")
            self.assertIn("'=SUM(A1)", csv_p["content"])
            html_p = sms_store.export_messages_payload(grouped["items"], fmt="html")
            self.assertNotIn("<b>Your", html_p["content"])

            d_soon = (date.today() - timedelta(days=175)).strftime("%Y-%m-%d")
            sms_store.set_keepalive("89441012345678909000", label="Test", cycle_days=180, last_activity=d_soon, path=ka_f)
            self.assertEqual(len(sms_store.collect_due_keepalive_alerts(path=ka_f)), 1)
            self.assertEqual(sms_store.collect_due_keepalive_alerts(path=ka_f), [])

            sig = push_extra.sign_webhook_hmac("k", b"abc")
            self.assertEqual(sig, "sha256=" + hmac.new(b"k", b"abc", hashlib.sha256).hexdigest())
            rq = push_extra.PushReliabilityQueue(path=retry_f, backoff_steps=(5,), dedup_window=30.0)
            iid = rq.enqueue("sms", "t", "b", now=10.0)
            self.assertEqual(len(rq.due_items(now=16.0)), 1)
            rq.mark_result(iid, True, now=16.0)
            self.assertEqual(rq.stats()["pending"], 0)

            bot = tg_bot.TelegramBotWorker(
                get_config_cb=lambda: {"tg_bot_enabled": False, "tg_bot_token": "x", "tg_chat_id": "1"},
                get_status_cb=lambda: {},
                list_sms_cb=lambda n=5: grouped,
                send_sms_cb=lambda to, txt: {"ok": 1, "msg": "ok"},
                control_vowifi_cb=lambda a: {"ok": 1},
                list_esim_cb=lambda: {"profiles": []},
                enable_esim_cb=lambda i, a="": {"ok": 1},
                list_keepalive_cb=lambda: [],
            )
            bot.sync_state()
            self.assertFalse(bot.get_state()["running"])

    def test_vocat_webui_and_telegram_enhancements(self):
        self.assertEqual(SERVER._normalize_tg_api_base(""), ("", None))
        self.assertEqual(SERVER._normalize_tg_api_base("https://tg-proxy.example.com/"), ("https://tg-proxy.example.com", None))
        self.assertIsNone(SERVER._normalize_tg_api_base("ftp://bad.example.com")[0])

        self.assertEqual(tg_bot.TelegramBotWorker._resolve_api_base({"tg_api_base": "https://tg.myproxy.net/"}), "https://tg.myproxy.net")
        bot_w = tg_bot.TelegramBotWorker(
            get_config_cb=lambda: {"tg_bot_enabled": True, "tg_bot_token": "999888:SECRET-XYZ", "tg_chat_id": "1001"},
            get_status_cb=lambda: {"status": {"state_label": "已在线"}},
            list_sms_cb=lambda n=5: {"items": []},
            send_sms_cb=lambda to, txt: {"ok": 1},
            control_vowifi_cb=lambda act: {"ok": 1, "status": {"state_label": f"ctl:{act}"}},
            list_esim_cb=lambda: {"profiles": []},
            enable_esim_cb=lambda i, a="": {"ok": 1},
            list_keepalive_cb=lambda: [],
            api_call_cb=lambda tok, meth, payload: (_ for _ in ()).throw(RuntimeError(f"err {tok}")),
        )
        wfc_acts = bot_w.handle_update({"message": {"chat": {"id": 1001}, "text": "/wfc status"}}, dispatch=True)
        self.assertIn("ctl:status", wfc_acts[0][1]["text"])
        self.assertNotIn("999888:SECRET-XYZ", bot_w._last_error)

        with tempfile.TemporaryDirectory(prefix="u30air-oss-tg-test-") as td:
            td_p = Path(td)
            push_f = str(td_p / "comm-push.json")
            ev_f = str(td_p / "comm-events.json")
            retry_f = str(td_p / "retry.json")
            rq = push_extra.PushReliabilityQueue(path=retry_f, backoff_steps=(60, 120), dedup_window=60.0)
            rq.enqueue("sms", "future-title", "future-body", now=1000.0)
            self.assertEqual(rq.due_items(now=1005.0, include_future=False), [])
            self.assertEqual(len(rq.due_items(now=1005.0, include_future=True)), 1)

            tg_posts = []

            def _mock_post_json(url, payload, headers=None, timeout=8):
                tg_posts.append((url, payload))
                if url.endswith("/getMe"):
                    return 200, json.dumps({"ok": True, "result": {"id": 42, "username": "u30air_oss_bot", "first_name": "OSS"}})
                return 200, json.dumps({"ok": True})

            with mock.patch.object(SERVER, "COMM_PUSH_CONF_FILE", push_f), \
                 mock.patch.object(SERVER, "COMM_EVENTS_FILE", ev_f), \
                 mock.patch.object(SERVER, "_PUSH_RETRY_QUEUE", rq), \
                 mock.patch.object(SERVER, "_post_json_url", side_effect=_mock_post_json), \
                 mock.patch.object(SERVER, "_sync_tg_bot_worker", return_value=None):
                saved = SERVER.save_comm_push_conf({
                    "enabled": True,
                    "tg_bot_token": "777666:TEST-SECRET-TOK",
                    "tg_chat_id": "111, 222",
                    "tg_api_base": "https://tg-relay.local/",
                })
                self.assertEqual(saved["ok"], 1)
                self.assertTrue(saved["config"]["tg_token_set"])

                gm = SERVER.test_telegram_bot_conn({})
                self.assertEqual(gm["ok"], 1)
                self.assertEqual(gm["bot_username"], "u30air_oss_bot")
                self.assertNotIn("777666:TEST-SECRET-TOK", json.dumps(gm))

                tg_posts.clear()
                dp = SERVER.dispatch_comm_push("标题", "内容", force=True, only_channel="telegram")
                self.assertEqual(dp["ok"], 1)
                self.assertEqual([p[1]["chat_id"] for p in tg_posts], ["111", "222"])
                self.assertEqual(SERVER._drain_push_retry_queue(force_all=True), 1)
                self.assertEqual(rq.stats()["pending"], 0)

        web_dir = OPEN_SOURCE_ROOT / "u30air-webui" / "web"
        html_txt = "\n".join(
            p.read_text(encoding="utf-8")
            for p in [web_dir / "index.html", *sorted((web_dir / "panels").glob("*.html"))]
        )
        dom_ids = re.findall(r'\bid="([^"]+)"', html_txt)
        dup_ids = [k for k, cnt in collections.Counter(dom_ids).items() if cnt > 1]
        self.assertEqual(dup_ids, [])
        for req_id in (
            "esim-subpanel-euicc",
            "esim-subpanel-inbox",
            "esim-subpanel-vowifi",
            "esim-subpanel-forward",
            "esim-subpanel-install",
            "comm-push-enabled",
            "comm-tg-api-base",
            "esim-default-smdp-input",
            "keepalive-modal",
        ):
            self.assertIn(req_id, dom_ids)
        self.assertNotIn("Phase 3", html_txt)

    def test_tg_html_cards_msisdn_propagation_and_external_presets(self):
        # 1. TelegramBotWorker HTML formatting, escaping, truncation, editMessageText & fallbacks
        sample_msgs = {
            "items": [
                {
                    "id": "m1",
                    "direction": "inbound",
                    "kind": "sms",
                    "channel": "vowifi",
                    "unread": True,
                    "peer": "+447000111222",
                    "card_label": "Demo Card",
                    "card_phone": "+447000999888",
                    "time": "2026-12-11 22:52:50",
                    "otp_code": "3B1AH",
                    "text": "You missed \n1 call(s) <script>&alert(1)</script>   \n\n\nLine 3",
                },
                {
                    "id": "m2",
                    "direction": "inbound",
                    "kind": "sms",
                    "channel": "cellular",
                    "unread": False,
                    "peer": "DemoOp",
                    "card_label": "SIM 1",
                    "card_phone": "+8613800138000",
                    "time": "2026-12-11 22:10:00",
                    "otp_code": "",
                    "text": "Normal text",
                },
            ]
        }
        bot = tg_bot.TelegramBotWorker(
            get_config_cb=lambda: {"tg_bot_enabled": True, "tg_bot_token": "555:TOK-ALPHA", "tg_chat_id": "42"},
            get_status_cb=lambda: {"status": {"state": "stopped", "state_label": "已停止", "epdg_ip": "", "epdg_port": 0, "msisdn": "+447000999888"}},
            list_sms_cb=lambda n=5: sample_msgs,
            send_sms_cb=lambda to, txt: {"ok": 1, "msg": "sent"},
            control_vowifi_cb=lambda act: {"ok": 1, "msg": "ok"},
            list_esim_cb=lambda: {
                "profiles": [
                    {"iccid": "89441000000000001234", "iccid_masked": "894410••••••1234", "nickname": "Demo Card", "phone": "+447000999888", "enabled": True},
                    {"iccid": "89441000000000005678", "iccid_masked": "894410••••••5678", "nickname": "Backup Card", "phone": "", "enabled": False},
                ]
            },
            enable_esim_cb=lambda i, a="": {"ok": 1, "msg": "switched"},
            list_keepalive_cb=lambda: [{"label": "Demo Card", "phone": "+447000999888", "days_left": 12, "due_date": "2027-06-01"}],
            api_call_cb=lambda tok, meth, payload: {"ok": True},
        )

        sms_act = bot.handle_update({"message": {"chat": {"id": 42}, "text": "/sms 5"}}, dispatch=False)
        sms_txt = sms_act[0][1]["text"]
        self.assertEqual(sms_act[0][1]["parse_mode"], "HTML")
        self.assertIn("<code>+447000111222</code>", sms_txt)
        self.assertIn("Demo Card (+447000999888) · VoWiFi · 12-11 22:52", sms_txt)
        self.assertIn("<blockquote>You missed\n1 call(s) &lt;script&gt;&amp;alert(1)&lt;/script&gt;\n\nLine 3</blockquote>", sms_txt)
        self.assertNotIn("<script>", sms_txt)

        cb_act = bot.handle_update(
            {"callback_query": {"id": "cb1", "data": "cb:cmd:sms:3", "message": {"message_id": 77, "chat": {"id": 42}}}},
            dispatch=True,
        )
        self.assertEqual(cb_act[1][0], "editMessageText")
        self.assertEqual(cb_act[1][1]["message_id"], 77)

        st_txt = bot.handle_update({"message": {"chat": {"id": 42}, "text": "/status"}}, dispatch=False)[0][1]["text"]
        self.assertNotIn("--:0", st_txt)
        self.assertIn("<code>+447000999888</code>", st_txt)

        es_act = bot.handle_update({"message": {"chat": {"id": 42}, "text": "/esim"}}, dispatch=False)
        self.assertIn("📞 <code>+447000999888</code> · <i>ICCID …1234</i>", es_act[0][1]["text"])
        self.assertIn("<i>未获取号码 · ICCID </i><code>…5678</code>", es_act[0][1]["text"])
        self.assertTrue(es_act[0][1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"].startswith("cb:esim:"))

        push_html = tg_bot.format_push_message_html(
            "收到 VoWiFi 新短信",
            "发件人: +447000111222\n通道: vowifi\n内容:\nOTP <3B1AH>  ",
            category="sms",
            otp_code="3B1AH",
            meta={"card_label": "Demo Card", "card_phone": "+447000999888"},
        )
        self.assertLess(len(push_html), 4096)
        self.assertIn("• 接收卡：Demo Card <code>+447000999888</code>", push_html)
        self.assertIn("<blockquote>OTP &lt;3B1AH&gt;</blockquote>", push_html)

        # 2. Server MSISDN sync & HTML push dispatch
        with tempfile.TemporaryDirectory(prefix="u30air-oss-msisdn-") as td:
            td_p = Path(td)
            cards_f = str(td_p / "sim_cards.json")
            push_f = str(td_p / "comm-push.json")
            ev_f = str(td_p / "comm-events.json")
            retry_f = str(td_p / "retry.json")
            ext_dir = td_p / "vowifi-profiles.d"
            ext_dir.mkdir(parents=True, exist_ok=True)
            rq = push_extra.PushReliabilityQueue(path=retry_f, backoff_steps=(60,), dedup_window=60.0)
            tg_posts = []

            def _mock_post(url, payload, headers=None, timeout=8):
                tg_posts.append((url, payload))
                return 200, json.dumps({"ok": True})

            with mock.patch.object(SERVER, "SIM_CARDS_FILE", cards_f), \
                 mock.patch.object(SERVER, "get_traffic_store_dir", return_value=str(td_p / "traffic")), \
                 mock.patch.object(SERVER, "COMM_PUSH_CONF_FILE", push_f), \
                 mock.patch.object(SERVER, "COMM_EVENTS_FILE", ev_f), \
                 mock.patch.object(SERVER, "_PUSH_RETRY_QUEUE", rq), \
                 mock.patch.object(SERVER, "_post_json_url", side_effect=_mock_post), \
                 mock.patch.object(SERVER, "_sync_tg_bot_worker", return_value=None):
                SERVER.save_sim_card_profile({"iccid": "89441000000000001234", "nickname": "Demo Card"})
                self.assertTrue(SERVER._sync_vowifi_msisdn_to_cards_db("+447000999888", iccid="89441000000000001234"))
                SERVER.save_sim_card_profile({"iccid": "89441000000000001234", "phone": "+447000555666"})
                self.assertFalse(SERVER._sync_vowifi_msisdn_to_cards_db("+447000999888", iccid="89441000000000001234"))
                enriched = SERVER._enrich_euicc_overview_phones({
                    "ok": 1,
                    "profiles": [{"iccid": "89441000000000001234", "iccid_masked": "894410••••••1234", "enabled": True}],
                })
                self.assertEqual(enriched["profiles"][0]["phone"], "+447000555666")
                SERVER.save_comm_push_conf({"enabled": True, "tg_bot_token": "888:TOK-BETA", "tg_chat_id": "321"})
                dp = SERVER.dispatch_comm_push(
                    "收到 VoWiFi 新短信",
                    "内容:\nCode 654321",
                    otp_code="654321",
                    meta={"card_label": "Demo Card", "card_phone": "+447000555666"},
                    force=True,
                    only_channel="telegram",
                )
                self.assertEqual(dp["ok"], 1)
                self.assertEqual(tg_posts[0][1].get("parse_mode"), "HTML")

            # 3. External preset loader
            self.assertEqual(sim_aka.decode_ef_spn(b"\x00DemoMVNO\xff\xff"), "DemoMVNO")
            self.assertEqual(sim_aka.decode_ef_gid1(b"\xB1\xFF\xFF"), "B1")
            (ext_dir / "10-demo.json").write_text(json.dumps({
                "id": "demo_mvno_uk",
                "name": "Demo MVNO UK",
                "mcc": "234",
                "mnc": "15",
                "epdg_host": "epdg.mvno.example.org",
                "ims_domain": "ims.mvno.example.org",
                "match_spn": ["Demo*"],
                "match_iccid_prefix": ["89441099"],
                "match_gid1": ["B1"],
            }), encoding="utf-8")
            (ext_dir / "99-bad.json").write_text("{bad", encoding="utf-8")
            with mock.patch.dict(os.environ, {"MU300_VOWIFI_PROFILES_DIR": str(ext_dir)}):
                m_mvno = presets.match_preset_by_plmn("234", "15", spn="DemoMobile", iccid="8944109900001234", gid1="B100")
                self.assertIsNotNone(m_mvno)
                self.assertEqual(m_mvno["id"], "demo_mvno_uk")

    def test_p3_2_ims_go_engine_and_api_controls(self):
        self.assertEqual(VOWIFI_CLI.default_config()["engine"], "python")

        with tempfile.TemporaryDirectory(prefix="u30air-oss-imsgo-") as td:
            td_p = Path(td)
            conf_f = str(td_p / "vowifi.json")
            st_f = str(td_p / "vowifi-status.json")
            cdir = td_p / "ims-go"
            cdir.mkdir(parents=True, exist_ok=True)
            (cdir / "wfc.json").write_text("{}", encoding="utf-8")
            fake_bin = str(td_p / "mu300-ims-go")
            Path(fake_bin).write_bytes(b"#!/bin/sh\necho ok\n")

            with mock.patch.object(VOWIFI_CLI, "CONF_FILE", conf_f), \
                 mock.patch.object(VOWIFI_CLI, "STATUS_FILE", st_f), \
                 mock.patch.dict(os.environ, {"MU300_IMS_GO_BIN": str(td_p / "missing"), "MU300_IMS_GO_CARRIER_DIR": str(cdir)}):
                with self.assertRaises(ValueError):
                    VOWIFI_CLI.validate_and_save_config({"engine": "ims-go"})
                self.assertFalse(VOWIFI_CLI.env_readiness()["ims_go"]["available"])

            fake_ver = json.dumps({"ok": 1, "engine": "ims-go", "version": "0.1.0", "license": "GPL-3.0", "features": ["ussi", "ts43"]})
            with mock.patch.object(VOWIFI_CLI, "CONF_FILE", conf_f), \
                 mock.patch.object(VOWIFI_CLI, "STATUS_FILE", st_f), \
                 mock.patch.dict(os.environ, {"MU300_IMS_GO_BIN": fake_bin, "MU300_IMS_GO_CARRIER_DIR": str(cdir)}), \
                 mock.patch.object(VOWIFI_CLI.os.path, "isfile", side_effect=lambda p: p == fake_bin or p.endswith("wfc.json")), \
                 mock.patch.object(VOWIFI_CLI.os, "access", side_effect=lambda p, m: p == fake_bin), \
                 mock.patch.object(VOWIFI_CLI.subprocess, "run", return_value=mock.MagicMock(returncode=0, stdout=fake_ver)):
                self.assertEqual(VOWIFI_CLI.validate_and_save_config({"engine": "ims-go"})["engine"], "ims-go")
                self.assertTrue(VOWIFI_CLI.env_readiness()["ims_go"]["available"])

        with mock.patch.object(SERVER, "_get_vowifi_module", return_value=VOWIFI_CLI):
            self.assertEqual(SERVER.handle_vowifi_api("vowifi.ussd", {"action": "bad"})["ok"], 0)
            self.assertEqual(SERVER.handle_vowifi_api("vowifi.call", {"action": "dial", "to": "invalid"})["ok"], 0)
            self.assertEqual(SERVER.handle_vowifi_api("vowifi.call", {"action": "dtmf", "digits": "x!"})["ok"], 0)

        web_dir = OPEN_SOURCE_ROOT / "u30air-webui" / "web"
        html_txt = "\n".join(
            p.read_text(encoding="utf-8")
            for p in [web_dir / "index.html", *sorted((web_dir / "panels").glob("*.html"))]
        )
        dom_ids = re.findall(r'\bid="([^"]+)"', html_txt)
        self.assertEqual([k for k, c in collections.Counter(dom_ids).items() if c > 1], [])
        self.assertNotIn("vowifi-engine-select", dom_ids)
        for req_id in ("vowifi-audio-toggle", "vowifi-imsgo-tools-card", "vowifi-ussd-code", "vowifi-ts43-output", "vowifi-call-state"):
            self.assertIn(req_id, dom_ids)

    def test_security_and_reliability_hardening_c1_c2_h1_m1_m2_m4(self):
        # C2: RFC 5448 Appendix C Case 1 vector
        ck_vec = bytes.fromhex("5349fbe098649f948f5d2e973a81c00f")
        ik_vec = bytes.fromhex("9744871ad32bf9bbd1dd5ce54e3e2e5a")
        sqn_ak_vec = bytes.fromhex("bb52e91c747a")
        ck_p, ik_p, k_encr, k_aut, k_re, msk, emsk = crypto.derive_eap_aka_prime_keys(
            b"0555444333222111", ck_vec, ik_vec, b"WLAN", sqn_ak_vec
        )
        self.assertEqual(ck_p.hex(), "0093962d0dd84aa5684b045c9edffa04")
        self.assertEqual(ik_p.hex(), "ccfc230ca74fcc96c0a5d61164f5a76c")
        self.assertEqual(k_encr.hex(), "766fa0a6c317174b812d52fbcd11a179")
        self.assertEqual(k_aut.hex(), "0842ea722ff6835bfa2032499fc3ec23c2f0e388b4f07543ffc677f1696d71ea")
        self.assertEqual(k_re.hex(), "cf83aa8bc7e0aced892acc98e76a9b2095b558c7795c7094715cb3393aa7d17a")
        self.assertEqual(msk[:16].hex(), "67c42d9aa56c1b79e295e3459fc3d187")
        self.assertEqual(emsk[:16].hex(), "f861703cd775590e16c7679ea3874ada")

        # H1 & M1: Bad/unencrypted IKE rejected, responder replay rejected, DPD retransmit & timeout
        ike_cli = ikev2_esp.SwuIkeClient("epdg.example.org", "0555@nai.example.org")
        ike_cli.spi_i = b"\x11" * 8
        ike_cli.spi_r = b"\x22" * 8
        ike_cli.epdg_ip = "198.51.100.10"
        ike_cli.active_port = 4500
        ike_cli.natt_active = True
        ike_cli.msg_id = 1
        ike_cli.sa_cfg = {
            "encr": ikev2_esp.ENCR_AES_CBC,
            "key_bits": 128,
            "prf": ikev2_esp.PRF_HMAC_SHA2_256,
            "integ": ikev2_esp.INTEG_HMAC_SHA2_256_128,
            "dh": 14,
        }
        ike_cli.keys = {"sk_ei": b"\xa1" * 16, "sk_er": b"\xa2" * 16, "sk_ai": b"\xb1" * 32, "sk_ar": b"\xb2" * 32}
        sent_wire = []
        ike_cli.transport = mock.MagicMock()
        ike_cli.transport.sendto.side_effect = lambda data, addr: sent_wire.append(data)

        unenc = ike_cli.spi_i + ike_cli.spi_r + struct.pack(
            "!BBBBII", ikev2_esp.PL_NONE, ikev2_esp.IKE_VERSION, ikev2_esp.EXCH_INFORMATIONAL, 0, 0, ikev2_esp.IKE_HDR_LEN
        )
        with self.assertRaises(ValueError):
            ike_cli.handle_inbound_ike(unenc)
        self.assertEqual(sent_wire, [])

        def _peer_pkt(mid, is_resp=False, with_del=False):
            fl = ikev2_esp.FLAG_RESPONSE if is_resp else 0
            fp, pl = ikev2_esp.pack_payload_chain([(ikev2_esp.PL_D, struct.pack("!BBH", 1, 0, 0))]) if with_del else (ikev2_esp.PL_NONE, b"")
            hp = ike_cli.spi_i + ike_cli.spi_r + struct.pack("!BBBBII", ikev2_esp.PL_SK, ikev2_esp.IKE_VERSION, ikev2_esp.EXCH_INFORMATIONAL, fl, mid, 0)
            return ikev2_esp._encrypt_ike_sk(ike_cli.sa_cfg, ike_cli.keys["sk_er"], ike_cli.keys["sk_ar"], hp, fp, pl)

        p0 = _peer_pkt(0)
        p1 = _peer_pkt(1, with_del=True)
        self.assertEqual(ike_cli.handle_inbound_ike(p0), "dpd_req")
        self.assertEqual(ike_cli.handle_inbound_ike(p1), "deleted")
        with self.assertRaises(ValueError):
            ike_cli.handle_inbound_ike(p0)
        with self.assertRaises(ValueError):
            ike_cli.handle_inbound_ike(p1)

        sent_wire.clear()
        ike_cli.dpd_max_misses = 2
        ike_cli.send_dpd()
        w0 = sent_wire[-1]
        ike_cli.send_dpd()
        self.assertEqual(sent_wire[-1], w0)
        ike_cli.send_dpd()
        self.assertEqual(sent_wire[-1], w0)
        with self.assertRaises(RuntimeError):
            ike_cli.send_dpd()
        self.assertEqual(ike_cli.handle_inbound_ike(_peer_pkt(2, is_resp=True)), "dpd_ack")

        # M2: GmEspSa SPI allowlist, replay window & null integrity refusal
        gm_peer = ikev2_esp.GmEspSa(300, 400, b"\x11" * 16, b"\x22" * 20, pcscf_ip="10.0.0.2", port_s=5062)
        gm_ue = ikev2_esp.GmEspSa(100, 200, b"\x11" * 16, b"\x22" * 20, pcscf_ip="10.1.0.1", port_s=5060, local_spi_c=300, local_spi_s=400)
        pkt_in = b"\x45\x00\x00\x20\x00\x01\x00\x00\x40\x11\x00\x00\x0a\x01\x00\x01\x0a\x00\x00\x02" + struct.pack("!HHHH", 5060, 5062, 12, 0) + b"ABCD"
        wrapped_in = gm_peer.wrap_ip_packet(pkt_in)
        self.assertEqual(gm_ue.unwrap_ip_packet(wrapped_in)[20:], pkt_in[20:])
        with self.assertRaises(ValueError):
            gm_ue.unwrap_ip_packet(wrapped_in)

        # C1 & M4: Off-pump ctl dispatch + group chat sender auth
        with tempfile.TemporaryDirectory(prefix="u30air-oss-c1-m4-") as td:
            td_p = Path(td)
            with mock.patch.object(VOWIFI_CLI, "CONF_FILE", str(td_p / "vowifi.json")), \
                 mock.patch.object(VOWIFI_CLI, "STATUS_FILE", str(td_p / "status.json")), \
                 mock.patch.object(VOWIFI_CLI, "MESSAGES_FILE", str(td_p / "messages.json")):
                daemon = VOWIFI_CLI.VowifiDaemon()
                gate = threading.Event()
                daemon.sip = mock.MagicMock(registered=True, last_reg_ts=time.time(), expires=3600)
                daemon.sip.send_sms.side_effect = lambda to, txt, smsc="", timeout=20.0: (gate.wait(2.0), {"parts": 1, "delivery_status": "ack"})[1]
                c_a, c_b = socket.socketpair()
                try:
                    c_a.sendall(b'{"cmd":"send_sms","to":"+447123456789","text":"ok"}\n')
                    daemon._dispatch_ctl_conn(c_b)
                    gate.set()
                    c_a.settimeout(2.0)
                    self.assertEqual(json.loads(c_a.recv(4096).decode("utf-8"))["ok"], 1)
                finally:
                    c_a.close()

            g_cfg = {"tg_bot_enabled": True, "tg_bot_token": "1:T", "tg_chat_id": "-10099"}
            g_bot = tg_bot.TelegramBotWorker(
                get_config_cb=lambda: g_cfg,
                get_status_cb=lambda: {"status": {"state_label": "ok"}},
                list_sms_cb=lambda n=5: {"items": []},
                send_sms_cb=lambda to, txt: {"ok": 1},
                control_vowifi_cb=lambda act: {"ok": 1},
                list_esim_cb=lambda: {"profiles": []},
                enable_esim_cb=lambda i, a="": {"ok": 1},
                list_keepalive_cb=lambda: [],
                offset_file=str(td_p / "offset.json"),
            )
            self.assertEqual(
                g_bot.handle_update({"message": {"chat": {"id": -10099, "type": "supergroup"}, "from": {"id": 5}, "text": "/wfc off"}}, cfg=g_cfg, dispatch=False),
                [],
            )
            g_cfg["allowed_user_ids"] = [5]
            self.assertEqual(
                len(g_bot.handle_update({"message": {"chat": {"id": -10099, "type": "supergroup"}, "from": {"id": 5}, "text": "/wfc off"}}, cfg=g_cfg, dispatch=False)),
                1,
            )


if __name__ == "__main__":
    unittest.main()
