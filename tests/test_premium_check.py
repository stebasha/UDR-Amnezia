import unittest
from unittest.mock import patch
from awg.web.awgweb import premium as p

from awg.web.awgweb.premium import premium_check as check, premium_clean


class PremiumTest(unittest.TestCase):
    def setUp(self):
        self.row = dict(source_type="country_config", server_country_code="ee",
                        worker_last_updated="2026-01-01T10:00:00Z",
                        last_downloaded="2026-01-01T11:00:00+01:00")

    def test_equal_and_device(self):
        self.assertEqual(check([self.row, dict(source_type="gateway_account")], []), {"EE": False})

    def test_selected(self):
        newer = dict(self.row, server_country_code="fi", worker_last_updated="2026-01-01T10:00:01Z")
        self.assertEqual(check([self.row, newer], ["fi"]), {"FI": True})

    def test_unknown(self):
        with self.assertRaises(KeyError):
            check([self.row], ["DE"])

    def test_duplicate(self):
        with self.assertRaises(ValueError):
            check([self.row, self.row], [])

    def test_keepalive(self):
        text = ("# vpn://hidden\n[Interface]\nPrivateKey = " + "A"*43 + "=\nAddress = 10.1.1.1/32\n"
                "[Peer]\nPublicKey = " + "B"*42 + "A=\nEndpoint = 1.1.1.1:1234\nAllowedIPs = 0.0.0.0/0\n"
                "PersistentKeepalive = 25-35\n")
        self.assertIn("PersistentKeepalive = 25\n", premium_clean(text, ""))
        self.assertIn("PersistentKeepalive = 19\n", premium_clean(text, "PersistentKeepalive = 19"))
        self.assertNotIn("hidden", premium_clean(text, ""))
        for bad in ("35-25", "0-65536", "25\nPostUp = bad", "25\nPersistentKeepalive = 12"):
            with self.assertRaises(ValueError):
                premium_clean(text.replace("25-35", bad), "")

    def test_session_limit(self):
        db = {"accounts": {"one": "test1", "two": "test2"}}
        with patch.object(p, "premium_save"), patch.object(p, "PREMIUM_SESSIONS", {}), \
                patch.object(p, "premium_login") as login, patch.object(p, "now", return_value=100000) as clock:
            p.premium_session(db, "one")
            p.premium_session(db, "one")
            p.premium_session(db, "two")
            self.assertEqual(login.call_count, 2)
            clock.return_value += 3601
            login.side_effect = OSError
            with self.assertRaises(OSError):
                p.premium_session(db, "one")
            clock.return_value += 3601
            with self.assertRaises(ValueError):
                p.premium_session(db, "one")
            self.assertEqual(login.call_count, 3)

    def test_wan_only(self):
        with patch.object(p, "wan_if", return_value="awgmain") as wan, patch.object(p, "env"), \
                patch.object(p, "tunnels", return_value=[]), patch.object(p.socket, "socket") as create, \
                patch.object(p.socket, "SO_BINDTODEVICE", 25, create=True), \
                patch.object(p.socket, "getaddrinfo", return_value=[(2, 1, 6, "", ("1.1.1.1", 443))]):
            address = ("cp.amnezia.org", 443)
            with self.assertRaises(OSError):
                p.premium_socket(address)
            create.assert_not_called()
            wan.return_value = "eth4"
            create.return_value.setsockopt.side_effect = OSError
            with self.assertRaises(OSError):
                p.premium_socket(address)
            create.return_value.connect.assert_not_called()
            create.return_value.setsockopt.side_effect = None
            p.premium_socket(address)
            create.return_value.setsockopt.assert_called_with(p.socket.SOL_SOCKET, 25, b"eth4\0")

    def test_update_gate(self):
        link = dict(account="one", country="EE", auto=True, digest=p.premium_digest("old"))
        db = {"links": {"awg1": link}}
        with patch.object(p, "get_tunnel"), patch.object(p, "wg_only"), patch.object(p, "conf_path"), \
                patch.object(p, "read_file", return_value="old"), patch.object(p, "xui_map", return_value={}), \
                patch.object(p, "premium_session", return_value=(None, [self.row])), patch.object(p, "premium_save"), \
                patch.object(p, "premium_safe", return_value=False) as safe, patch.object(p, "premium_download") as download:
            p.premium_process(db, "awg1", "auto", None)
            safe.assert_not_called()
            self.row["worker_last_updated"] = "2026-02-01T10:00:00Z"
            p.premium_process(db, "awg1", "auto", None)
            download.assert_not_called()
            safe.return_value = True
            download.side_effect = TimeoutError
            with self.assertRaises(TimeoutError):
                p.premium_process(db, "awg1", "auto", None)
            self.assertTrue(link["blocked"])
            p.premium_process(db, "awg1", "refresh", None)
            download.assert_called_once()

    def test_rollback(self):
        from awg.web.awgweb import configs as c
        from unittest.mock import Mock, call
        with patch.object(c, "wg_only"), patch.object(c, "conf_path", return_value="cfg"), \
                patch.object(c, "read_file", return_value="old"), patch.object(c, "conf_validate", return_value=[]), \
                patch.object(c, "tunnel_lock"), patch.object(c, "rev_save"), patch.object(c, "write_secure") as write, \
                patch.object(c, "up_tunnel", return_value=(0, "")) as up:
            result = c.apply_conf_text(Mock(), "awg1", "new", "test", verify=lambda t: False, expected="old")
            self.assertFalse(result["ok"])
            self.assertEqual(up.call_count, 2)
            self.assertEqual(write.call_args_list, [call("cfg.prev", "old"), call("cfg", "new"), call("cfg", "old")])

    def test_no_secret_in_view(self):
        from json import dumps
        db = {"accounts": {"one": "vpn://secret"}, "links": {"awg1": {"digest": "hidden"}}}
        with patch.object(p, "premium_db", return_value=db), patch.object(p, "tunnels", return_value=[]):
            view = dumps(p.premium_view(None, None))
            self.assertNotIn("secret", view)
            self.assertNotIn("hidden", view)

    def test_vpn_fallback_prohibited(self):
        with patch.object(p, "state", return_value={"ACTIVE": "awg2", "WAN_FALLBACK": "1"}) as state, \
                patch.object(p, "tunnels", return_value=["awg1", "awg2"]), \
                patch.object(p, "active_tunnels", return_value={"awg2"}), patch.object(p, "premium_online", return_value=True):
            self.assertFalse(p.premium_safe("awg1"))
            state.return_value["WAN_FALLBACK"] = "0"
            self.assertTrue(p.premium_safe("awg1"))
            self.assertFalse(p.premium_safe("awg2"))

    def test_import_range(self):
        from awg.web.awgweb import importer
        from unittest.mock import Mock
        text = "# vpn://hidden\n[Interface]\n[Peer]\nPersistentKeepalive = 25-35\n"
        with patch.object(importer, "tunnels", return_value=[]):
            preview = importer.api_import_parse(Mock(), {"data": text})
        self.assertIn("PersistentKeepalive = 25\n", preview["text"])
        self.assertNotIn("hidden", preview["text"])

    def test_success_and_telegram(self):
        db = {"links": {"awg1": dict(account="one", country="EE", origin="RU", auto=True,
                                     digest=p.premium_digest("old"))}}
        self.row["worker_last_updated"] = "2026-03-01T10:00:00Z"
        from unittest.mock import MagicMock
        client = MagicMock()
        client.premium_base = "https://cp.amnezia.org/api/"
        response = client.open.return_value.__enter__.return_value
        response.status = 200
        response.read.return_value = b"new"
        with patch.object(p, "get_tunnel"), patch.object(p, "wg_only"), patch.object(p, "conf_path"), \
                patch.object(p, "read_file", return_value="old"), patch.object(p, "xui_map", return_value={}), \
                patch.object(p, "premium_session", return_value=(client, [self.row])), patch.object(p, "premium_save"), \
                patch.object(p, "premium_safe", return_value=True), patch.object(p, "run") as notify, \
                patch.object(p, "premium_clean", return_value="new"), \
                patch.object(p, "apply_conf_text", return_value={"ok": True}) as apply:
            p.premium_run(db, "awg1", "auto", None)
            self.assertEqual(p.json.loads(client.open.call_args[0][0].data),
                             {"countryCode": "ee", "declaredCountryCode": "ru"})
            self.assertIs(apply.call_args[1]["verify"], p.premium_online)
            self.assertEqual(db["links"]["awg1"]["digest"], p.premium_digest("new"))
            self.assertIn("telegram", notify.call_args[0][0])

    def test_wan_mirror(self):
        from unittest.mock import MagicMock
        client = MagicMock()
        page = client.open.return_value.__enter__.return_value
        page.read.return_value = ('<meta name="mirror-to" data-link="https://%s">' % p.PREMIUM_MIRROR).encode()
        with patch.object(p, "PremiumHTTPS") as probe:
            self.assertEqual(p.premium_base(client), "https://cp.amnezia.org/api/")
            client.open.assert_not_called()
            probe.return_value.connect.side_effect = TimeoutError
            self.assertEqual(p.premium_base(client), "https://" + p.PREMIUM_MIRROR + "/api/")
            client.open.assert_called_once_with(p.PREMIUM_DIRECTORY, timeout=12)
            page.read.return_value = b'<meta name="mirror-to" data-link="https://other.a.run.app">'
            with self.assertRaises(ValueError):
                p.premium_base(client)

    def test_invalid_certificate_no_fallback(self):
        from unittest.mock import MagicMock
        client = MagicMock()
        with patch.object(p, "PremiumHTTPS") as probe:
            probe.return_value.connect.side_effect = p.ssl.SSLCertVerificationError
            with self.assertRaises(p.ssl.SSLCertVerificationError):
                p.premium_base(client)
            client.open.assert_not_called()
