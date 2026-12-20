import ipaddress
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ScaffoldTests(unittest.TestCase):
    def test_modules(self):
        for name in ("install", "doctor", "backup", "upgrade", "rollback"):
            self.assertIn("未实现", (ROOT / "modules" / name / "README.md").read_text())

    def test_network(self):
        compose = (ROOT / "config/templates/compose.yaml").read_text()
        for value in ("127.0.0.1:2095:2095/tcp", "0.0.0.0:8443:8443/tcp",
                      "ip_range: 172.29.84.128/25", "./cert:/app/cert:ro"):
            self.assertIn(value, compose)
        self.assertNotIn("2096:2096", compose)
        pool = ipaddress.ip_network("172.29.84.128/25")
        self.assertTrue(pool.subnet_of(ipaddress.ip_network("172.29.84.0/24")))
        for addr in ("172.29.84.1", "172.29.84.2", "172.29.84.3"):
            self.assertNotIn(ipaddress.ip_address(addr), pool)
            self.assertIn(addr, compose)

    def test_certificate_and_auth_templates(self):
        setup = (ROOT / "config/templates/Caddyfile.setup").read_text()
        prod = (ROOT / "config/templates/Caddyfile.production").read_text()
        self.assertEqual(setup.count('respond "Setup incomplete" 503'), 2)
        self.assertIn("REPLACE_WITH_CADDY_PASSWORD_HASH", prod)
        self.assertIn("header_up -Authorization", prod)
        self.assertEqual(prod.count("basic_auth"), 1)
        self.assertNotIn("reverse_proxy", setup)

    def test_no_real_credentials(self):
        env = (ROOT / "config/.env.example").read_text()
        self.assertIn("SUI_IMAGE=\n", env)
        self.assertIn("CADDY_IMAGE=\n", env)
        profile = (ROOT / "config/deployment.example.yaml").read_text()
        self.assertIn("zone_id: null", profile)
        self.assertIn("token_env: CF_Token", profile)
        self.assertIn("zone: example.com", profile)


if __name__ == "__main__":
    unittest.main()
