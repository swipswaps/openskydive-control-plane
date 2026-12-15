#!/usr/bin/env python3
"""
OpenSkydive local control bridge.

- subprocess.Popen only; timeout kills and reaps the child.
- SQLite WAL + busy_timeout; FTS5 external-content triggers.
- Host X11/AT-SPI capability read from host_probe.json.
- CORS allows Pages origin + Private Network Access preflight.
- Distinguishes llama.cpp /health 503 loading vs 200 ready vs 404 not-llama.
"""

import datetime
import http.server
import json
import os
import re
import shutil
import sqlite3
import subprocess
import urllib.error
import urllib.parse
import urllib.request

HOST = "127.0.0.1"
PORT = int(os.environ.get("OPENSKYDIVE_PORT", "8787"))
DB_PATH = os.environ.get("OPENSKYDIVE_DB", "/data/openskydive_audit.db")
LLAMA_HEALTH_URL = os.environ.get(
    "LLAMA_HEALTH_URL", "http://host.docker.internal:8080/health"
)
WHISPER_HEALTH_URL = os.environ.get(
    "WHISPER_HEALTH_URL", "http://host.docker.internal:8081/"
)
HOST_PROBE_PATH = os.environ.get("HOST_PROBE_PATH", "/data/host_probe.json")
ALLOWED_ORIGINS = [
    o.strip()
    for o in os.environ.get(
        "OPENSKYDIVE_ALLOWED_ORIGINS",
        "https://swipswaps.github.io,http://localhost:5173,http://127.0.0.1:5173",
    ).split(",")
    if o.strip()
]

DESTRUCTIVE_VERBS = {
    "rm", "delete", "erase", "format", "send", "submit",
    "pay", "transfer", "drop",
}


def open_db(db_path=None):
    target_db = db_path or DB_PATH
    parent = os.path.dirname(target_db)
    if parent:
        os.makedirs(parent, exist_ok=True)
    conn = sqlite3.connect(target_db, timeout=15.0)
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA busy_timeout=15000;")
    conn.execute("PRAGMA synchronous=NORMAL;")
    conn.execute("""
        CREATE TABLE IF NOT EXISTS audit_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts TEXT NOT NULL,
            category TEXT NOT NULL,
            detail TEXT NOT NULL,
            verdict TEXT NOT NULL
        );
    """)
    conn.execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS audit_fts
        USING fts5(category, detail, verdict, content='audit_log', content_rowid='id');
    """)
    conn.execute("""
        CREATE TRIGGER IF NOT EXISTS audit_log_ai AFTER INSERT ON audit_log BEGIN
            INSERT INTO audit_fts(rowid, category, detail, verdict)
            VALUES (new.id, new.category, new.detail, new.verdict);
        END;
    """)
    conn.execute("""
        CREATE TRIGGER IF NOT EXISTS audit_log_ad AFTER DELETE ON audit_log BEGIN
            INSERT INTO audit_fts(audit_fts, rowid, category, detail, verdict)
            VALUES ('delete', old.id, old.category, old.detail, old.verdict);
        END;
    """)
    conn.execute("""
        CREATE TRIGGER IF NOT EXISTS audit_log_au AFTER UPDATE ON audit_log BEGIN
            INSERT INTO audit_fts(audit_fts, rowid, category, detail, verdict)
            VALUES ('delete', old.id, old.category, old.detail, old.verdict);
            INSERT INTO audit_fts(rowid, category, detail, verdict)
            VALUES (new.id, new.category, new.detail, new.verdict);
        END;
    """)
    conn.commit()
    return conn


def record_event(category, detail, verdict, db_path=None):
    conn = open_db(db_path)
    try:
        ts = datetime.datetime.now(datetime.timezone.utc).isoformat()
        cur = conn.execute(
            "INSERT INTO audit_log (ts, category, detail, verdict) VALUES (?, ?, ?, ?)",
            (ts, category, detail, verdict),
        )
        conn.commit()
        return cur.lastrowid
    finally:
        conn.close()


def format_fts_query(raw_q):
    tokens = re.findall(r"[A-Za-z0-9_]+", raw_q or "")
    if not tokens:
        return ""
    return " AND ".join(f'"{tok}"' for tok in tokens[:8])


def query_audit_events(q="", limit=25, db_path=None):
    q_clean = (q or "").strip()
    conn = open_db(db_path)
    try:
        if q_clean:
            fts_expr = format_fts_query(q_clean)
            if fts_expr:
                try:
                    rows = conn.execute(
                        """
                        SELECT l.id, l.ts, l.category, l.detail, l.verdict
                        FROM audit_fts f
                        JOIN audit_log l ON l.id = f.rowid
                        WHERE audit_fts MATCH ?
                        ORDER BY l.id DESC LIMIT ?
                        """,
                        (fts_expr, limit),
                    ).fetchall()
                except sqlite3.OperationalError:
                    pat = f"%{q_clean}%"
                    rows = conn.execute(
                        """
                        SELECT id, ts, category, detail, verdict
                        FROM audit_log
                        WHERE category LIKE ? OR detail LIKE ? OR verdict LIKE ?
                        ORDER BY id DESC LIMIT ?
                        """,
                        (pat, pat, pat, limit),
                    ).fetchall()
            else:
                pat = f"%{q_clean}%"
                rows = conn.execute(
                    """
                    SELECT id, ts, category, detail, verdict
                    FROM audit_log
                    WHERE category LIKE ? OR detail LIKE ? OR verdict LIKE ?
                    ORDER BY id DESC LIMIT ?
                    """,
                    (pat, pat, pat, limit),
                ).fetchall()
        else:
            rows = conn.execute(
                "SELECT id, ts, category, detail, verdict "
                "FROM audit_log ORDER BY id DESC LIMIT ?",
                (limit,),
            ).fetchall()
    finally:
        conn.close()

    return [
        {"id": r[0], "ts": r[1], "category": r[2], "detail": r[3], "verdict": r[4]}
        for r in rows
    ]


def evaluate_dry_run_gate(verb, target, db_path=None):
    v = str(verb or "").strip().lower()
    t = str(target or "").strip()
    blocked = v in DESTRUCTIVE_VERBS
    verdict = "REQUIRE_CONFIRMATION" if blocked else "ALLOW_DRY_RUN"
    event_id = record_event("gate", f"{v}:{t}", verdict, db_path=db_path)
    return {
        "id": event_id,
        "verb": v,
        "target": t,
        "blocked": blocked,
        "verdict": verdict,
    }


def popen_probe(args, timeout_s=2.5):
    proc = None
    try:
        proc = subprocess.Popen(
            args,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        out, err = proc.communicate(timeout=timeout_s)
        return proc.returncode, out.strip(), err.strip()
    except subprocess.TimeoutExpired:
        if proc is not None:
            proc.kill()
            proc.communicate()
        return -1, "", f"timed out after {timeout_s}s"
    except Exception as exc:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.communicate()
        return -1, "", str(exc)


def http_probe(url):
    try:
        req = urllib.request.Request(url, method="GET")
        with urllib.request.urlopen(req, timeout=1.5) as resp:
            return True, f"HTTP {resp.status}"
    except urllib.error.HTTPError as exc:
        return True, f"HTTP {exc.code}"
    except Exception as exc:
        return False, str(exc)


def describe_llama(reach, detail):
    """Interpret llama.cpp /health per official contract: 503 loading, 200 ready."""
    if not reach:
        return False, f"unreachable ({detail})"
    if detail == "HTTP 404":
        return False, "HTTP 404 — NOT llama.cpp (FastAPI/Starlette or another app)"
    if detail == "HTTP 503":
        return False, "HTTP 503 — llama.cpp still loading model"
    if detail == "HTTP 200":
        return True, "HTTP 200 — llama.cpp ready"
    if detail.startswith("HTTP 2"):
        return True, detail
    return False, detail


def load_host_probe():
    try:
        with open(HOST_PROBE_PATH, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except Exception:
        return {}


def collect_health():
    llama_reach, llama_detail = http_probe(LLAMA_HEALTH_URL)
    llama_ok, llama_display = describe_llama(llama_reach, llama_detail)

    whisper_reach, whisper_detail = http_probe(WHISPER_HEALTH_URL)
    if not whisper_reach:
        whisper_display = f"unreachable ({whisper_detail})"
    elif whisper_detail.startswith("HTTP 2"):
        whisper_display = f"HTTP {whisper_detail.split()[-1]} — whisper.cpp ready"
    else:
        whisper_display = whisper_detail

    host_probe = load_host_probe()
    xdotool_path = host_probe.get("xdotool_path") or shutil.which("xdotool")
    wmctrl_path = host_probe.get("wmctrl_path") or shutil.which("wmctrl")
    atspi_ok = bool(host_probe.get("atspi_ok"))
    display = host_probe.get("display") or os.environ.get("DISPLAY", "")

    return {
        "service": "openskydive-bridge",
        "ok": True,
        "ts": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "subsystems": [
            {"id": "llama_server", "scope": "host_or_network", "active": llama_ok,
             "detail": llama_display, "endpoint": LLAMA_HEALTH_URL},
            {"id": "whisper_server", "scope": "host_or_network", "active": whisper_reach,
             "detail": whisper_display, "endpoint": WHISPER_HEALTH_URL},
            {"id": "xdotool", "scope": "host_probe", "active": bool(xdotool_path),
             "detail": xdotool_path or "xdotool not found on host probe"},
            {"id": "wmctrl", "scope": "host_probe", "active": bool(wmctrl_path),
             "detail": wmctrl_path or "wmctrl not found on host probe"},
            {"id": "atspi2", "scope": "host_probe", "active": atspi_ok,
             "detail": f"DISPLAY={display}; pyatspi import {'ok' if atspi_ok else 'failed'}"},
            {"id": "python_runtime", "scope": "local_namespace", "active": True,
             "detail": "stdlib bridge runtime"},
        ],
    }


class BridgeHandler(http.server.BaseHTTPRequestHandler):
    def _cors_origin(self):
        origin = self.headers.get("Origin", "")
        if origin in ALLOWED_ORIGINS:
            return origin
        return None

    def _send(self, code, payload):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        origin = self._cors_origin()
        if origin:
            self.send_header("Access-Control-Allow-Origin", origin)
            self.send_header("Vary", "Origin")
        if self.headers.get("Access-Control-Request-Private-Network") == "true":
            self.send_header("Access-Control-Allow-Private-Network", "true")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.end_headers()
        if code != 204:
            self.wfile.write(json.dumps(payload).encode("utf-8"))

    def do_OPTIONS(self):
        self._send(204, {})

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/api/health":
            self._send(200, collect_health())
            return
        if parsed.path == "/api/audit":
            qs = urllib.parse.parse_qs(parsed.query)
            q = (qs.get("q", [""])[0] or "").strip()
            events = query_audit_events(q=q, limit=25)
            self._send(200, {"query": q, "events": events})
            return
        self._send(404, {"error": "not_found"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        nbytes = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(nbytes).decode("utf-8") if nbytes > 0 else "{}"
        try:
            data = json.loads(raw)
        except Exception:
            data = {}
        if parsed.path == "/api/dry-run-gate":
            result = evaluate_dry_run_gate(data.get("verb", ""), data.get("target", ""))
            self._send(200, result)
            return
        self._send(404, {"error": "not_found"})

    def log_message(self, fmt, *args):
        return


if __name__ == "__main__":
    init_conn = open_db()
    init_conn.close()
    record_event("bridge", f"{HOST}:{PORT}", "started")
    http.server.ThreadingHTTPServer.allow_reuse_address = True
    with http.server.ThreadingHTTPServer((HOST, PORT), BridgeHandler) as srv:
        srv.serve_forever()
