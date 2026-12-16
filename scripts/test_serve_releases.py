#!/usr/bin/env python3
"""Scoped HTTP tests for scripts/serve_releases.py."""

import json
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

sys.path.insert(0, str(Path(__file__).resolve().parent))
import serve_releases  # noqa: E402


class _SilentHandler(serve_releases.ReleaseHandler):
    def log_message(self, format, *args):
        pass


def _start_server(dist_dir: Path, auth_token: str = ""):
    handler_cls = type(
        "TestReleaseHandler",
        (_SilentHandler,),
        {"dist_dir": dist_dir, "auth_token": auth_token},
    )
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, thread


class ServeReleasesHealthTests(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.dist_dir = Path(self.tmpdir.name)
        self.server, self.thread = _start_server(self.dist_dir)
        self.base_url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        self.tmpdir.cleanup()

    def test_health_endpoints_return_json_not_html(self):
        for path in ("/healthz", "/api/health", "/healthz?probe=1"):
            with self.subTest(path=path):
                with urlopen(f"{self.base_url}{path}") as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertEqual(
                        resp.headers.get("Content-Type"),
                        "application/json; charset=utf-8",
                    )
                    self.assertEqual(
                        resp.headers.get("Cache-Control"),
                        "no-cache, no-store, must-revalidate",
                    )
                    body = resp.read().decode("utf-8")
                    self.assertNotIn("<html", body.lower())
                    self.assertEqual(
                        json.loads(body),
                        {"status": "ok", "service": "termaxal-dist"},
                    )

    def test_head_healthz_returns_200_json_headers(self):
        req = Request(f"{self.base_url}/healthz", method="HEAD")
        with urlopen(req) as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(
                resp.headers.get("Content-Type"),
                "application/json; charset=utf-8",
            )
            self.assertEqual(resp.read(), b"")

    def test_dashboard_and_api_latest_still_work(self):
        with urlopen(f"{self.base_url}/") as resp:
            self.assertEqual(resp.status, 200)
            self.assertIn("text/html", resp.headers.get("Content-Type", ""))
            self.assertIn("Termaxal Releases", resp.read().decode("utf-8"))

        with urlopen(f"{self.base_url}/api/latest") as resp:
            self.assertEqual(resp.status, 200)
            data = json.loads(resp.read().decode("utf-8"))
            self.assertEqual(data["app"], "termaxal")
            self.assertEqual(data["artifacts"], [])


class ServeReleasesAuthHealthTests(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.dist_dir = Path(self.tmpdir.name)
        self.server, self.thread = _start_server(self.dist_dir, auth_token="secret-tok")
        self.base_url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        self.tmpdir.cleanup()

    def test_healthz_bypasses_auth_while_api_latest_requires_auth(self):
        with urlopen(f"{self.base_url}/healthz") as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(
                json.loads(resp.read().decode("utf-8")),
                {"status": "ok", "service": "termaxal-dist"},
            )

        with self.assertRaises(HTTPError) as ctx:
            urlopen(f"{self.base_url}/api/latest")
        self.assertEqual(ctx.exception.code, 401)
        ctx.exception.close()


if __name__ == "__main__":
    unittest.main()
