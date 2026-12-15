#!/usr/bin/env python3
import os
import sys
import tempfile
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

from backend import server  # noqa: E402


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = os.path.join(self.tmp.name, "audit_test.db")
        conn = server.open_db(self.db_path)
        conn.close()

    def tearDown(self):
        self.tmp.cleanup()

    def test_gate_allows_safe_and_blocks_destructive(self):
        safe = server.evaluate_dry_run_gate("inspect", "Window #1", db_path=self.db_path)
        self.assertFalse(safe["blocked"])
        self.assertEqual(safe["verdict"], "ALLOW_DRY_RUN")
        danger = server.evaluate_dry_run_gate("delete", "Production DB", db_path=self.db_path)
        self.assertTrue(danger["blocked"])
        self.assertEqual(danger["verdict"], "REQUIRE_CONFIRMATION")

    def test_fts5_search_and_punctuation(self):
        server.record_event("gate", "click:Submit:Button", "ALLOW_DRY_RUN", db_path=self.db_path)
        server.record_event("bridge", "127.0.0.1:8787", "started", db_path=self.db_path)
        hits = server.query_audit_events(q="Submit", db_path=self.db_path)
        self.assertEqual(len(hits), 1)
        self.assertIn("Submit", hits[0]["detail"])
        punct_hits = server.query_audit_events(q="click:Submit:Button", db_path=self.db_path)
        self.assertEqual(len(punct_hits), 1)

    def test_popen_probe_version(self):
        rc, out, _err = server.popen_probe([sys.executable, "--version"], timeout_s=3.0)
        self.assertEqual(rc, 0)
        self.assertIn("Python", out)

    def test_llama_health_contract(self):
        # 503 = loading, 200 = ready, 404 = not llama.cpp
        ok, msg = server.describe_llama(True, "HTTP 503")
        self.assertFalse(ok)
        self.assertIn("loading", msg)
        ok, msg = server.describe_llama(True, "HTTP 200")
        self.assertTrue(ok)
        self.assertIn("ready", msg)
        ok, msg = server.describe_llama(True, "HTTP 404")
        self.assertFalse(ok)
        self.assertIn("NOT llama.cpp", msg)


if __name__ == "__main__":
    unittest.main()
