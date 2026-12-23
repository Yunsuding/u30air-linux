#!/usr/bin/env python3
"""Unit tests for pure-Python RFC 8032 Ed25519 helper."""

from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest

TOOL_DIR = pathlib.Path(__file__).resolve().parent
if str(TOOL_DIR) not in sys.path:
    sys.path.insert(0, str(TOOL_DIR))

import ed25519_util as ed  # noqa: E402


class Ed25519UtilTest(unittest.TestCase):
    # Official RFC 8032 Section 7.1 test vectors
    def test_rfc8032_section_7_1_vectors(self) -> None:
        vectors = [
            (
                "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
                "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
                "",
                "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155"
                "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
            ),
            (
                "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
                "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
                "72",
                "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
                "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00",
            ),
            (
                "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
                "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
                "af82",
                "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac"
                "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a",
            ),
            (
                "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42",
                "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf",
                "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
                "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f",
                "dc2a4459e7369633a52b1bf277839a00201009a3efbf3ecb69bea2186c26b589"
                "09351fc9ac90b3ecfdfbc7c66431e0303dca179c138ac17ad9bef1177331a704",
            ),
        ]
        for seed_hex, pub_hex, msg_hex, sig_hex in vectors:
            seed = bytes.fromhex(seed_hex)
            pub = bytes.fromhex(pub_hex)
            msg = bytes.fromhex(msg_hex)
            sig = bytes.fromhex(sig_hex)
            self.assertEqual(ed.derive_public_key(seed), pub)
            self.assertEqual(ed.sign(seed, msg), sig)
            self.assertTrue(ed.verify(pub, msg, sig))
            bad_sig = bytearray(sig)
            bad_sig[0] ^= 0x01
            self.assertFalse(ed.verify(pub, msg, bytes(bad_sig)))

    def test_manifest_sign_verify_and_tamper(self) -> None:
        seed = ed.generate_seed()
        pub = ed.derive_public_key(seed)
        manifest = {
            "schemaVersion": 1,
            "version": "1.2.8",
            "buildNumber": 11,
            "releaseNotes": "中文更新日志\n修复已知问题",
            "platforms": {"android": {"apks": {"arm64-v8a": {"size": 123, "sha256": "a" * 64}}}},
        }
        signed = ed.sign_manifest(manifest, seed)
        self.assertEqual(signed["signature"]["alg"], "ed25519")
        sig = bytes.fromhex(signed["signature"]["sig"])
        self.assertTrue(ed.verify(pub, ed.canonical_manifest_bytes(signed), sig))

        tampered = dict(signed)
        tampered["buildNumber"] = 12
        self.assertFalse(ed.verify(pub, ed.canonical_manifest_bytes(tampered), sig))

    def test_load_or_create_seed_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = pathlib.Path(td) / "keys" / "update.key"
            seed1, created1 = ed.load_or_create_seed_file(p)
            self.assertTrue(created1)
            self.assertEqual(len(seed1), 32)
            seed2, created2 = ed.load_or_create_seed_file(p)
            self.assertFalse(created2)
            self.assertEqual(seed1, seed2)


if __name__ == "__main__":
    unittest.main()
