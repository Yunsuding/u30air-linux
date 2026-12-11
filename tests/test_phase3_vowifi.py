from datetime import date, datetime, timedelta, timezone
import hashlib
import hmac
import importlib.machinery
import importlib.util
import json
import os
import struct
import sys
import tempfile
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


if __name__ == "__main__":
    unittest.main()
