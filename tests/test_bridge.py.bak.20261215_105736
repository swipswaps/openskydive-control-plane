#!/usr/bin/env python3
"""Tests for SQLite WAL/FTS5 audit log, gate policy, and subprocess.Popen probe."""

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

    def test_gate_policy(self):
        safe = server.evaluate_dry_run_gate("inspect", "Window #1", db_path=self.db_path)
        self.assertFalse(safe["blocked"])
        self.assertEqual(safe["verdict"], "ALLOW_DRY_RUN")

        danger = server.evaluate_dry_run_gate("delete", "Target", db_path=self.db_path)
        self.assertTrue(danger["blocked"])
        self.assertEqual(danger["verdict"], "REQUIRE_CONFIRMATION")

    def test_fts5_search(self):
        server.record_event("gate", "click:Submit:Button", "ALLOW_DRY_RUN", db_path=self.db_path)
        hits = server.query_audit_events(q="Submit", db_path=self.db_path)
        self.assertEqual(len(hits), 1)
        self.assertIn("Submit", hits[0]["detail"])

    def test_popen_probe(self):
        rc, out, _err = server.popen_probe([sys.executable, "--version"], timeout_s=3.0)
        self.assertEqual(rc, 0)
        self.assertIn("Python", out)


if __name__ == "__main__":
    unittest.main()
