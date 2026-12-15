#!/usr/bin/env bash
# ==============================================================================
# OPENSKYDIVE DUAL-PLANE CONTROL PLANE — v1.9 IDEMPOTENT PROVISIONER
# ==============================================================================
# Changes vs v1.8:
#   - whats_on_port(): classifies FastAPI/Starlette {"detail":"Not Found"} and
#     prints the owning PID/user/command via `ps -fp` (ss -p hides other users'
#     PIDs unless root: man ss(8): "only processes owned by the same user are
#     shown unless the user has root privileges").
#   - Git: reattach detached HEAD to main before commit and after rebase
#     (git checkout -B main HEAD), so `gh run list --commit HEAD` resolves.
#   - Workflow: if no run appears for HEAD within 60s, dispatch
#     `gh workflow run deploy.yml --ref main` (workflow_dispatch is already in
#     the trigger list). Rationale: rapid force-pushes can drop the push event
#     (github.com/theshadow27/mcp-cli#1506).
#   - docker-compose.yml now interpolates ${LLAMA_PORT} and ${WHISPER_PORT}
#     instead of hard-coding 8080/8081 — allows LLAMA_PORT=8090 when 8080 is
#     owned by another app.
#   - describe_llama(): labels HTTP 404 as "NOT llama.cpp / likely FastAPI".
#   - All other behaviour identical to v1.8.
#
# Verified citations:
# [FastAPI/Starlette 404] "A path that matches no route is a 404 raised by
#   Starlette's router ... So it arrived as a bare {"detail": "Not Found"}"
#   https://github.com/caura-ai/caura/commit/69e032d2e15c2c0efe1550342f4549943376a357
# [llama.cpp /health] HTTP 503 loading, 200 {"status":"ok"} ready — never 404.
#   https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
# [whisper.cpp server] ./build/bin/whisper-server --host 0.0.0.0 --port 8081
#   --model models/ggml-base.en.bin
#   model: sh ./models/download-ggml-model.sh base.en
#   https://github.com/ggml-org/whisper.cpp
# [detached HEAD after rebase] "Problem: Ended up in detached HEAD state.
#   Solution: git checkout -b recovered-branch ... Or return to original branch
#   git checkout feature-branch ... git reflog"
#   https://github.com/aiskillstore/marketplace/blob/main/skills/autumnsgrove/git-advanced/references/troubleshooting.md
# [workflow on force-push] "Across 3 rapid force-pushes ... GitHub Actions fired
#   the pull_request -> CI workflow on the first two but not on the third ...
#   Workaround: gh workflow run ci.yml --ref <branch> (workflow_dispatch)."
#   https://github.com/theshadow27/mcp-cli/issues/1506
# [ss -p] "only processes owned by the same user are shown unless the user has
#   root privileges" — https://man7.org/linux/man-pages/man8/ss.8.html
# [Docker port] "failed to bind host port ... address already in use means the
#   Linux socket bind failed." https://netdata-website.netlify.app/guides/
#   docker/docker-port-binding-address-already-in-use/
# ==============================================================================

REPO_NAME="${REPO_NAME:-openskydive-control-plane}"
GITHUB_USER="${GITHUB_USER:-swipswaps}"
TARGET_DIR="${TARGET_DIR:-$(pwd)}"
BACKEND_PORT="${BACKEND_PORT:-8787}"
LLAMA_PORT="${LLAMA_PORT:-8080}"
WHISPER_PORT="${WHISPER_PORT:-8081}"
STAMP="$(date +%Y%m%d_%H%M%S)"
ERR_COUNT=0

log_step() { printf '[STEP] %s\n' "$1"; }
log_warn() { printf '[WARN] %s\n' "$1"; }
log_fail() { printf '[FAIL] %s\n' "$1" >&2; }

backup_file_idempotent() {
  local dst="$1"
  if [ -e "${dst}" ]; then
    cp -a "${dst}" "${dst}.bak.${STAMP}"
    log_step "Backed up ${dst} -> ${dst}.bak.${STAMP}"
  fi
}

whats_on_port() {
  local port="$1" label="${2:-service}"
  printf '=== what is on :%s (%s) ===\n' "${port}" "${label}"
  local ss_line pid
  ss_line="$(ss -ltnp "sport = :${port}" 2>/dev/null || true)"
  printf '%s\n' "${ss_line}"
  pid="$(printf '%s\n' "${ss_line}" | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
  if [ -z "${pid}" ] && command -v sudo >/dev/null; then
    pid="$(sudo -n ss -ltnp "sport = :${port}" 2>/dev/null | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
  fi
  if [ -n "${pid}" ]; then
    printf '  PID %s -> %s\n' "${pid}" "$(ps -p "${pid}" -o user=,cmd= 2>/dev/null | head -1 || printf '?')"
  fi
  local health models root
  health="$(curl -sS --max-time 2 "http://127.0.0.1:${port}/health" 2>&1 | head -c 160)"
  models="$(curl -sS --max-time 2 "http://127.0.0.1:${port}/v1/models" 2>&1 | head -c 160)"
  root="$(curl -sS --max-time 2 "http://127.0.0.1:${port}/" 2>&1 | head -c 80)"
  printf '  GET /health    -> %s\n' "${health}"
  printf '  GET /v1/models -> %s\n' "${models}"
  printf '  GET /          -> %s\n' "${root}"
  case "${health}" in
    *'"detail":"Not Found"'*|*'"detail": "Not Found"'*)
      printf '  CLASSIFY: FastAPI/Starlette default 404 — this is NOT llama.cpp.\n'
      printf '  ACTION:   sudo ss -ltnp "sport = :%s"; sudo ps -fp <PID>\n' "${port}"
      printf '            then either stop it (sudo fuser -k %s/tcp) or re-run with LLAMA_PORT=8090.\n' "${port}"
      ;;
  esac
}

port_is_listening() {
  local port="$1"
  if command -v ss >/dev/null; then
    ss -ltn "sport = :${port}" 2>/dev/null | grep -q LISTEN
    return $?
  fi
  return 1
}

listener_pids() {
  local port="$1" pids=""
  if command -v ss >/dev/null; then
    pids="$(ss -ltnp "sport = :${port}" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)"
  fi
  if [ -z "${pids}" ] && command -v sudo >/dev/null; then
    pids="$(sudo -n ss -ltnp "sport = :${port}" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)"
  fi
  if [ -z "${pids}" ] && command -v lsof >/dev/null; then
    pids="$(lsof -t -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null || true)"
  fi
  if [ -z "${pids}" ] && command -v sudo >/dev/null && command -v lsof >/dev/null; then
    pids="$(sudo -n lsof -t -iTCP:"${port}" -sTCP:LISTEN 2>/dev/null || true)"
  fi
  printf '%s\n' "${pids}" | grep -E '^[0-9]+$' | sort -u
}

docker_names_on_port() {
  local port="$1"
  if ! docker ps -a --format '{{.Names}}' >/dev/null 2>&1; then
    return 0
  fi
  docker ps -a --format '{{.Names}}|{{.Ports}}' 2>/dev/null \
    | awk -F'|' -v p=":${port}->" 'index($2,p){print $1}' \
    | sort -u
}

free_port() {
  local port="$1" names name pids pid had_docker=0

  names="$(docker_names_on_port "${port}")"
  for name in ${names}; do
    log_warn "Removing Docker container '${name}' publishing port ${port}."
    docker rm -f "${name}" || true
    had_docker=1
  done
  if [ "${had_docker}" -eq 1 ]; then sleep 2; fi

  pids="$(listener_pids "${port}")"
  if [ -n "${pids}" ]; then
    log_warn "Port ${port} held by PID(s): ${pids}. Sending TERM."
    for pid in ${pids}; do
      kill -TERM "${pid}" 2>/dev/null || sudo -n kill -TERM "${pid}" 2>/dev/null || true
    done
    sleep 1
    pids="$(listener_pids "${port}")"
    if [ -n "${pids}" ]; then
      log_warn "Port ${port} still held by PID(s): ${pids}. Sending KILL."
      for pid in ${pids}; do
        kill -KILL "${pid}" 2>/dev/null || sudo -n kill -KILL "${pid}" 2>/dev/null || true
      done
      sleep 1
    fi
  fi

  if port_is_listening "${port}" && command -v fuser >/dev/null; then
    log_warn "fuser -k ${port}/tcp escalation."
    fuser -k "${port}/tcp" 2>/dev/null || sudo -n fuser -k "${port}/tcp" 2>/dev/null || true
    sleep 1
  fi

  if port_is_listening "${port}"; then
    log_warn "Port ${port} STILL LISTENING after escalation attempts."
    whats_on_port "${port}" "still-held"
    return 1
  fi
  return 0
}

bridge_is_ours() {
  local code
  code="$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' \
    "http://127.0.0.1:${BACKEND_PORT}/api/health" 2>/dev/null || printf '000')"
  [ "${code}" = "200" ]
}

run_provision() {
  for cmd in git gh docker python3 npm curl; do
    if ! command -v "${cmd}" >/dev/null; then
      log_fail "Missing required tool in PATH: ${cmd}"
      ERR_COUNT=$((ERR_COUNT + 1))
    fi
  done
  if [ "${ERR_COUNT}" -gt 0 ]; then
    log_fail "Aborting provision due to ${ERR_COUNT} missing prerequisite(s)."
    return 0
  fi
  if ! gh auth status >/dev/null; then
    log_fail "GitHub CLI is not authenticated; run 'gh auth login' and re-run."
    return 0
  fi

  log_step "TARGET_DIR=${TARGET_DIR}"
  log_step "Diagnostic: probing :${LLAMA_PORT} (llama.cpp) and :${WHISPER_PORT} (whisper.cpp)"
  whats_on_port "${LLAMA_PORT}" "llama.cpp expected"
  whats_on_port "${WHISPER_PORT}" "whisper.cpp expected"

  mkdir -p \
    "${TARGET_DIR}/.github/workflows" \
    "${TARGET_DIR}/backend" \
    "${TARGET_DIR}/data" \
    "${TARGET_DIR}/public" \
    "${TARGET_DIR}/scripts" \
    "${TARGET_DIR}/src" \
    "${TARGET_DIR}/tests"

  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'openskydive-bridge'; then
    docker rm -f openskydive-bridge || true
    log_step "Removed pre-existing openskydive-bridge container."
    sleep 1
  fi

  backup_file_idempotent "${TARGET_DIR}/.gitignore"
  cat <<'EOF' > "${TARGET_DIR}/.gitignore"
node_modules/
dist/
data/
*.bak.*
__pycache__/
*.pyc
.env
nohup.out
*.log
EOF

  backup_file_idempotent "${TARGET_DIR}/README.txt"
  cat <<'EOF' > "${TARGET_DIR}/README.txt"
OpenSkydive Dual-Plane Control Plane
====================================

Plane A: Vite + React static frontend on GitHub Pages.
  base '/openskydive-control-plane/' per Vite official GitHub Pages docs.

Plane B: Python stdlib bridge on 127.0.0.1:8787.
  SQLite WAL + FTS5 audit store with busy_timeout.
  Host X11/AT-SPI capability comes from scripts/host-probe.sh via
  data/host_probe.json mounted into the container.

Networking:
  host.docker.internal:host-gateway resolves to the host bridge IP, not
  host loopback. Host inference must bind 0.0.0.0 for container health probes.

llama.cpp /health contract:
  HTTP 503 while loading, HTTP 200 {"status":"ok"} once ready — never 404.
  A 404 with {"detail":"Not Found"} is FastAPI/Starlette, not llama.cpp.

whisper.cpp:
  /health returns {"status":"ok"} when running.
  Server accepts WAV files over HTTP, not a raw microphone stream.
EOF

  backup_file_idempotent "${TARGET_DIR}/requirements.txt"
  cat <<'EOF' > "${TARGET_DIR}/requirements.txt"
# Runtime: Python 3 standard library only.
# Optional: pytest>=8.0.0
EOF

  backup_file_idempotent "${TARGET_DIR}/backend/__init__.py"
  cat <<'EOF' > "${TARGET_DIR}/backend/__init__.py"
# Package marker for tests.
EOF

  backup_file_idempotent "${TARGET_DIR}/backend/server.py"
  cat <<'EOF' > "${TARGET_DIR}/backend/server.py"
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
EOF
  chmod +x "${TARGET_DIR}/backend/server.py"

  backup_file_idempotent "${TARGET_DIR}/tests/test_bridge.py"
  cat <<'EOF' > "${TARGET_DIR}/tests/test_bridge.py"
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
        ok, msg = server.describe_llama(True, "HTTP 503")
        self.assertFalse(ok); self.assertIn("loading", msg)
        ok, msg = server.describe_llama(True, "HTTP 200")
        self.assertTrue(ok);  self.assertIn("ready", msg)
        ok, msg = server.describe_llama(True, "HTTP 404")
        self.assertFalse(ok); self.assertIn("NOT llama.cpp", msg)


if __name__ == "__main__":
    unittest.main()
EOF
  chmod +x "${TARGET_DIR}/tests/test_bridge.py"

  backup_file_idempotent "${TARGET_DIR}/scripts/host-probe.sh"
  cat <<'EOF' > "${TARGET_DIR}/scripts/host-probe.sh"
#!/usr/bin/env bash
XDOTOOL_PATH="$(command -v xdotool || true)"
WMCTRL_PATH="$(command -v wmctrl || true)"
ATSPI_OK=0
if python3 -c 'import gi; gi.require_version("Atspi", "2.0"); from gi.repository import Atspi'; then
  ATSPI_OK=1
fi
python3 - "${XDOTOOL_PATH}" "${WMCTRL_PATH}" "${ATSPI_OK}" "${DISPLAY:-}" <<'PY'
import json, sys
print(json.dumps({
    "xdotool_path": sys.argv[1],
    "wmctrl_path": sys.argv[2],
    "atspi_ok": sys.argv[3] == "1",
    "display": sys.argv[4],
}))
PY
EOF
  chmod +x "${TARGET_DIR}/scripts/host-probe.sh"

  backup_file_idempotent "${TARGET_DIR}/scripts/launch-llama.sh"
  cat <<'EOF' > "${TARGET_DIR}/scripts/launch-llama.sh"
#!/usr/bin/env bash
LLAMA_BIN="${LLAMA_BIN:-${HOME}/llama.cpp/build/bin/llama-server}"
MODEL_FILE="${MODEL_FILE:-${HOME}/models/Qwen3-VL-4B-Instruct-Q4_K_M.gguf}"
MMPROJ_FILE="${MMPROJ_FILE:-${HOME}/models/mmproj-Qwen3-VL-4B-F16.gguf}"
BIND_HOST="${BIND_HOST:-0.0.0.0}"
BIND_PORT="${BIND_PORT:-8080}"
if [ ! -x "${LLAMA_BIN}" ]; then
  if command -v llama-server >/dev/null; then
    LLAMA_BIN="$(command -v llama-server)"
  else
    printf '[ERROR] llama-server executable not found at %s\n' "${LLAMA_BIN}" >&2
    printf '[HINT] Run scripts/setup-inference.sh (builds llama.cpp + whisper.cpp).\n' >&2
    exit 0
  fi
fi
if [ ! -f "${MODEL_FILE}" ]; then
  printf '[ERROR] Model GGUF missing: %s\n' "${MODEL_FILE}" >&2
  exit 0
fi
if [ ! -f "${MMPROJ_FILE}" ]; then
  printf '[ERROR] Vision mmproj GGUF missing: %s\n' "${MMPROJ_FILE}" >&2
  exit 0
fi
exec "${LLAMA_BIN}" -m "${MODEL_FILE}" --mmproj "${MMPROJ_FILE}" \
  --host "${BIND_HOST}" --port "${BIND_PORT}"
EOF
  chmod +x "${TARGET_DIR}/scripts/launch-llama.sh"

  backup_file_idempotent "${TARGET_DIR}/scripts/launch-whisper.sh"
  cat <<'EOF' > "${TARGET_DIR}/scripts/launch-whisper.sh"
#!/usr/bin/env bash
WHISPER_BIN="${WHISPER_BIN:-${HOME}/whisper.cpp/build/bin/whisper-server}"
MODEL_FILE="${MODEL_FILE:-${HOME}/whisper.cpp/models/ggml-base.en.bin}"
BIND_HOST="${BIND_HOST:-0.0.0.0}"
BIND_PORT="${BIND_PORT:-8081}"
if [ ! -x "${WHISPER_BIN}" ]; then
  if command -v whisper-server >/dev/null; then
    WHISPER_BIN="$(command -v whisper-server)"
  else
    printf '[ERROR] whisper-server executable not found at %s\n' "${WHISPER_BIN}" >&2
    printf '[HINT] Run scripts/setup-inference.sh (builds llama.cpp + whisper.cpp).\n' >&2
    exit 0
  fi
fi
if [ ! -f "${MODEL_FILE}" ]; then
  printf '[ERROR] whisper model missing: %s\n' "${MODEL_FILE}" >&2
  printf '[HINT] sh ./models/download-ggml-model.sh base.en\n' >&2
  exit 0
fi
exec "${WHISPER_BIN}" -m "${MODEL_FILE}" \
  --host "${BIND_HOST}" --port "${BIND_PORT}"
EOF
  chmod +x "${TARGET_DIR}/scripts/launch-whisper.sh"

  backup_file_idempotent "${TARGET_DIR}/scripts/setup-inference.sh"
  cat <<'EOF' > "${TARGET_DIR}/scripts/setup-inference.sh"
#!/usr/bin/env bash
# setup-inference.sh — build llama.cpp + whisper.cpp, download whisper model,
# launch both on 0.0.0.0. Respects LLAMA_PORT / WHISPER_PORT / LLAMA_GGUF.
#
# Citations:
# llama.cpp build: cmake -S <src> -B <build> -DCMAKE_BUILD_TYPE=Release
#   cmake --build <build> -j --target llama-server
#   https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md
# whisper.cpp build: git clone https://github.com/ggml-org/whisper.cpp
#   cmake -B build && cmake --build build -j --config Release
#   binary ./build/bin/whisper-server
# whisper model: sh ./models/download-ggml-model.sh base.en
#   → models/ggml-base.en.bin
# https://github.com/ggml-org/whisper.cpp
set -u

SOURCES="${SOURCES:-$HOME/sources}"
MODELS="${MODELS:-$HOME/models}"
LLAMA_PORT="${LLAMA_PORT:-8080}"
WHISPER_PORT="${WHISPER_PORT:-8081}"
LLAMA_GGUF="${LLAMA_GGUF:-$MODELS/Qwen3-VL-4B-Instruct-Q4_K_M.gguf}"
LLAMA_MMPROJ="${LLAMA_MMPROJ:-$MODELS/mmproj-Qwen3-VL-4B-F16.gguf}"

mkdir -p "$SOURCES" "$MODELS"

echo "[1/5] Building llama.cpp ..."
if [ ! -x "$SOURCES/llama.cpp/build/bin/llama-server" ]; then
  if [ ! -d "$SOURCES/llama.cpp/.git" ]; then
    git clone --depth 1 https://github.com/ggml-org/llama.cpp.git "$SOURCES/llama.cpp"
  fi
  cmake -S "$SOURCES/llama.cpp" -B "$SOURCES/llama.cpp/build" -DCMAKE_BUILD_TYPE=Release
  cmake --build "$SOURCES/llama.cpp/build" -j --target llama-server
fi
ls -l "$SOURCES/llama.cpp/build/bin/llama-server" || { echo "llama-server build failed"; exit 0; }

echo "[2/5] Building whisper.cpp ..."
if [ ! -x "$SOURCES/whisper.cpp/build/bin/whisper-server" ]; then
  if [ ! -d "$SOURCES/whisper.cpp/.git" ]; then
    git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git "$SOURCES/whisper.cpp"
  fi
  cmake -S "$SOURCES/whisper.cpp" -B "$SOURCES/whisper.cpp/build" -DCMAKE_BUILD_TYPE=Release
  cmake --build "$SOURCES/whisper.cpp/build" -j --config Release
fi
ls -l "$SOURCES/whisper.cpp/build/bin/whisper-server" || { echo "whisper-server build failed"; exit 0; }

echo "[3/5] Downloading whisper base.en model (142 MiB) ..."
if [ ! -f "$SOURCES/whisper.cpp/models/ggml-base.en.bin" ]; then
  ( cd "$SOURCES/whisper.cpp" && sh ./models/download-ggml-model.sh base.en )
fi
ls -lh "$SOURCES/whisper.cpp/models/ggml-base.en.bin" || true

echo "[4/5] Checking llama model files ..."
if [ ! -f "$LLAMA_GGUF" ] || [ ! -f "$LLAMA_MMPROJ" ]; then
  cat <<HINT
[!] llama model files missing:
      $LLAMA_GGUF
      $LLAMA_MMPROJ
    Fetch a GGUF (e.g. search https://huggingface.co/models?search=Qwen3-VL-4B-Instruct-GGUF)
    and save as the paths above, then re-run this script.
    Example:
      curl -fL -o "$LLAMA_GGUF"   "https://huggingface.co/<repo>/resolve/main/<model>.gguf"
      curl -fL -o "$LLAMA_MMPROJ" "https://huggingface.co/<repo>/resolve/main/<mmproj>.gguf"
HINT
fi

echo "[5/5] Launching servers on 0.0.0.0 ..."
if command -v fuser >/dev/null; then
  fuser -k "${LLAMA_PORT}/tcp" 2>/dev/null || sudo -n fuser -k "${LLAMA_PORT}/tcp" 2>/dev/null || true
  fuser -k "${WHISPER_PORT}/tcp" 2>/dev/null || sudo -n fuser -k "${WHISPER_PORT}/tcp" 2>/dev/null || true
fi
sleep 1

if [ -f "$LLAMA_GGUF" ] && [ -f "$LLAMA_MMPROJ" ]; then
  nohup "$SOURCES/llama.cpp/build/bin/llama-server" \
    -m "$LLAMA_GGUF" --mmproj "$LLAMA_MMPROJ" \
    --host 0.0.0.0 --port "$LLAMA_PORT" \
    > "$MODELS/llama.log" 2>&1 &
  echo "llama-server PID $! → $MODELS/llama.log"
else
  echo "Skipping llama-server (model files missing)."
fi

nohup "$SOURCES/whisper.cpp/build/bin/whisper-server" \
  -m "$SOURCES/whisper.cpp/models/ggml-base.en.bin" \
  --host 0.0.0.0 --port "$WHISPER_PORT" \
  > "$MODELS/whisper.log" 2>&1 &
echo "whisper-server PID $! → $MODELS/whisper.log"

sleep 3
printf 'llama  : '; curl -sS -o - -w ' [%{http_code}]\n' "http://127.0.0.1:${LLAMA_PORT}/health" || true
printf 'whisper: '; curl -sS -o - -w ' [%{http_code}]\n' "http://127.0.0.1:${WHISPER_PORT}/health" || true
EOF
  chmod +x "${TARGET_DIR}/scripts/setup-inference.sh"

  backup_file_idempotent "${TARGET_DIR}/Dockerfile"
  cat <<'EOF' > "${TARGET_DIR}/Dockerfile"
FROM python:3.12-slim
WORKDIR /app
COPY backend/server.py /app/server.py
RUN mkdir -p /data
EXPOSE 8787
CMD ["python3", "/app/server.py"]
EOF

  backup_file_idempotent "${TARGET_DIR}/docker-compose.yml"
  cat <<EOF > "${TARGET_DIR}/docker-compose.yml"
services:
  openskydive-bridge:
    build: .
    container_name: openskydive-bridge
    ports:
      - "127.0.0.1:${BACKEND_PORT}:8787"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - ./data:/data
    environment:
      - OPENSKYDIVE_PORT=8787
      - OPENSKYDIVE_DB=/data/openskydive_audit.db
      - OPENSKYDIVE_ALLOWED_ORIGINS=https://${GITHUB_USER}.github.io,http://localhost:5173,http://127.0.0.1:5173
      - LLAMA_HEALTH_URL=http://host.docker.internal:${LLAMA_PORT}/health
      - WHISPER_HEALTH_URL=http://host.docker.internal:${WHISPER_PORT}/
      - HOST_PROBE_PATH=/data/host_probe.json
    restart: unless-stopped
EOF

  backup_file_idempotent "${TARGET_DIR}/package.json"
  cat <<'EOF' > "${TARGET_DIR}/package.json"
{
  "name": "openskydive-control-plane",
  "private": true,
  "version": "1.9.0",
  "type": "module",
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "preview": "vite preview"
  },
  "dependencies": {
    "react": "^19.0.0",
    "react-dom": "^19.0.0"
  },
  "devDependencies": {
    "@vitejs/plugin-react": "^4.3.4",
    "vite": "^6.0.7"
  }
}
EOF

  backup_file_idempotent "${TARGET_DIR}/vite.config.js"
  cat <<'EOF' > "${TARGET_DIR}/vite.config.js"
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  base: '/openskydive-control-plane/',
});
EOF

  backup_file_idempotent "${TARGET_DIR}/index.html"
  cat <<'EOF' > "${TARGET_DIR}/index.html"
<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>OpenSkydive Dual-Plane Control Plane</title>
  </head>
  <body style="margin:0;background:#0b0f17;color:#e2e8f0;font-family:system-ui,sans-serif;">
    <div id="root"></div>
    <script type="module" src="/src/main.jsx"></script>
  </body>
</html>
EOF

  backup_file_idempotent "${TARGET_DIR}/src/main.jsx"
  cat <<'EOF' > "${TARGET_DIR}/src/main.jsx"
import React from 'react';
import { createRoot } from 'react-dom/client';
import App from './App.jsx';

createRoot(document.getElementById('root')).render(
  <React.StrictMode>
    <App />
  </React.StrictMode>
);
EOF

  backup_file_idempotent "${TARGET_DIR}/src/App.jsx"
  cat <<'EOF' > "${TARGET_DIR}/src/App.jsx"
import React, { useCallback, useEffect, useState } from 'react';

const BRIDGE_BASE = 'http://127.0.0.1:8787';

async function bridgeFetch(path, options = {}) {
  const request = { mode: 'cors', targetAddressSpace: 'loopback', ...options };
  try {
    return await fetch(`${BRIDGE_BASE}${path}`, request);
  } catch (firstError) {
    return fetch(`${BRIDGE_BASE}${path}`, { mode: 'cors', ...options });
  }
}

export default function App() {
  const [online, setOnline] = useState(false);
  const [subsystems, setSubsystems] = useState([]);
  const [events, setEvents] = useState([]);
  const [query, setQuery] = useState('');
  const [verb, setVerb] = useState('inspect');
  const [target, setTarget] = useState('Active Window');
  const [gateOut, setGateOut] = useState(null);

  const refresh = useCallback(async (qStr) => {
    try {
      const hRes = await bridgeFetch('/api/health');
      if (!hRes.ok) { setOnline(false); return; }
      const hData = await hRes.json();
      setOnline(true);
      setSubsystems(Array.isArray(hData.subsystems) ? hData.subsystems : []);
      const enc = encodeURIComponent((qStr || '').trim());
      const aUrl = enc ? `/api/audit?q=${enc}` : '/api/audit';
      const aRes = await bridgeFetch(aUrl);
      if (aRes.ok) {
        const aData = await aRes.json();
        setEvents(Array.isArray(aData.events) ? aData.events : []);
      }
    } catch (_err) { setOnline(false); }
  }, []);

  useEffect(() => {
    refresh(query);
    const id = setInterval(() => { if (!document.hidden) refresh(query); }, 8000);
    return () => clearInterval(id);
  }, [refresh, query]);

  const checkGate = async (e) => {
    e.preventDefault();
    try {
      const res = await bridgeFetch('/api/dry-run-gate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ verb, target }),
      });
      if (res.ok) { setGateOut(await res.json()); await refresh(query); }
    } catch (_err) { setOnline(false); }
  };

  return (
    <main style={{ maxWidth: 980, margin: '24px auto', padding: '0 16px', fontFamily: 'system-ui,sans-serif' }}>
      <h1>OpenSkydive Control Plane</h1>
      <p>Bridge: <strong>{online ? 'ONLINE (127.0.0.1:8787)' : 'OFFLINE / STATIC MODE'}</strong></p>
      <section>
        <h2>Host / Inference Subsystems</h2>
        <ul>{subsystems.map((s) => (
          <li key={s.id}><strong>{s.id}</strong> [{s.scope}]: {s.active ? 'active' : 'standby'} — {s.detail}</li>
        ))}</ul>
      </section>
      <section>
        <h2>Dry-Run Safety Gate</h2>
        <form onSubmit={checkGate}>
          <input value={verb} onChange={(e) => setVerb(e.target.value)} aria-label="Verb" />
          <input value={target} onChange={(e) => setTarget(e.target.value)} aria-label="Target" />
          <button type="submit">Evaluate</button>
        </form>
        {gateOut && <pre>{JSON.stringify(gateOut, null, 2)}</pre>}
      </section>
      <section>
        <h2>SQLite WAL + FTS5 Audit Log</h2>
        <input value={query} onChange={(e) => setQuery(e.target.value)}
          placeholder="Search audit events..." aria-label="Search audit events" />
        <ul>{events.map((ev) => (
          <li key={ev.id}>[{ev.ts}] {ev.category} — {ev.detail} ({ev.verdict})</li>
        ))}</ul>
      </section>
    </main>
  );
}
EOF

  printf '' > "${TARGET_DIR}/public/.nojekyll"

  backup_file_idempotent "${TARGET_DIR}/.github/workflows/deploy.yml"
  cat <<'EOF' > "${TARGET_DIR}/.github/workflows/deploy.yml"
name: Deploy OpenSkydive to GitHub Pages

on:
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read
  pages: write
  id-token: write

concurrency:
  group: pages
  cancel-in-progress: true

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-node@v4
        with:
          node-version: "22"
      - run: npm install
      - run: npm run build
      - uses: actions/configure-pages@v6
      - uses: actions/upload-pages-artifact@v5
        with:
          path: ./dist
          include-hidden-files: true

  deploy:
    environment:
      name: github-pages
      url: ${{ steps.deployment.outputs.page_url }}
    runs-on: ubuntu-latest
    needs: build
    steps:
      - id: deployment
        uses: actions/deploy-pages@v5
EOF

  cd "${TARGET_DIR}" || return 0

  TMP_PROBE="$(mktemp)"
  if bash "${TARGET_DIR}/scripts/host-probe.sh" > "${TMP_PROBE}"; then
    mv "${TMP_PROBE}" "${TARGET_DIR}/data/host_probe.json"
    log_step "Host X11/AT-SPI probe written."
  else
    printf '{}\n' > "${TARGET_DIR}/data/host_probe.json"
    log_warn "Host probe failed."
  fi

  if [ -f "${TARGET_DIR}/package-lock.json" ]; then
    npm ci || log_warn "npm ci failed."
  else
    npm install || log_warn "npm install failed."
  fi
  npm run build || log_warn "Vite build failed."
  python3 -m unittest discover -s tests -v || log_warn "Unit tests failed."

  COMPOSE_CMD=""
  if docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD="docker compose"
  elif command -v docker-compose >/dev/null; then
    COMPOSE_CMD="docker-compose"
  fi

  BRIDGE_UP=0
  if bridge_is_ours; then
    BRIDGE_UP=1
    log_step "Existing openskydive bridge already healthy on ${BACKEND_PORT}."
  elif [ -n "${COMPOSE_CMD}" ]; then
    free_port "${BACKEND_PORT}" || log_warn "free_port returned non-zero; proceeding anyway."
    ${COMPOSE_CMD} down --remove-orphans 2>&1 | tee -a "${TARGET_DIR}/data/compose.log" || true
    if ! ${COMPOSE_CMD} up -d --build --force-recreate 2>&1 | tee -a "${TARGET_DIR}/data/compose.log"; then
      if grep -q "address already in use" "${TARGET_DIR}/data/compose.log" 2>/dev/null; then
        log_warn "Port conflict on compose up; freeing port and retrying once."
        free_port "${BACKEND_PORT}" || true
        ${COMPOSE_CMD} up -d --build --force-recreate 2>&1 | tee -a "${TARGET_DIR}/data/compose.log" \
          || log_warn "compose up failed after retry."
      else
        log_warn "compose up failed."
      fi
    fi
    for i in $(seq 1 15); do
      if bridge_is_ours; then
        BRIDGE_UP=1
        log_step "Docker bridge healthy on attempt ${i}."
        break
      fi
      sleep 1
    done
  fi

  if [ "${BRIDGE_UP}" -ne 1 ]; then
    if free_port "${BACKEND_PORT}"; then
      log_warn "Starting host fallback backend/server.py on ${BACKEND_PORT}."
      OPENSKYDIVE_DB="${TARGET_DIR}/data/openskydive_audit.db" \
      LLAMA_HEALTH_URL="http://127.0.0.1:${LLAMA_PORT}/health" \
      WHISPER_HEALTH_URL="http://127.0.0.1:${WHISPER_PORT}/" \
      HOST_PROBE_PATH="${TARGET_DIR}/data/host_probe.json" \
      nohup python3 "${TARGET_DIR}/backend/server.py" \
        > "${TARGET_DIR}/data/host_bridge.log" 2>&1 &
      HOST_BRIDGE_PID=$!
      log_step "Host fallback PID ${HOST_BRIDGE_PID}; log data/host_bridge.log."
      for i in $(seq 1 10); do
        if bridge_is_ours; then
          BRIDGE_UP=1
          log_step "Host fallback bridge healthy on attempt ${i}."
          break
        fi
        sleep 1
      done
    else
      log_warn "Port ${BACKEND_PORT} still busy; skipping host fallback."
    fi
  fi

  if [ "${BRIDGE_UP}" -ne 1 ]; then
    log_warn "Bridge still unreachable; UI remains in static explainer mode."
  fi

  # --- Git: init + identity + detach guard --------------------------------
  if [ ! -d "${TARGET_DIR}/.git" ]; then
    git init -b main
  fi

  git -C "${TARGET_DIR}" config user.name "${GIT_AUTHOR_NAME:-${GITHUB_USER}}"
  git -C "${TARGET_DIR}" config user.email "${GIT_AUTHOR_EMAIL:-${GITHUB_USER}@users.noreply.github.com}"
  log_step "Configured repo-local git identity."

  # Reattach detached HEAD (left behind by a failed `git rebase --abort`):
  #   "Problem: Ended up in detached HEAD state. Solution: git checkout -b
  #    recovered-branch ... git checkout feature-branch ... git reflog"
  if ! git -C "${TARGET_DIR}" symbolic-ref -q HEAD >/dev/null 2>&1; then
    log_warn "Detached HEAD detected; reattaching to main at $(git -C "${TARGET_DIR}" rev-parse --short HEAD 2>/dev/null || printf 'none')."
    git -C "${TARGET_DIR}" checkout -B main HEAD 2>&1 | tee -a "${TARGET_DIR}/data/git.log" || true
  fi

  if git -C "${TARGET_DIR}" ls-files --error-unmatch nohup.out >/dev/null 2>&1; then
    git -C "${TARGET_DIR}" rm --cached nohup.out || true
    log_step "Removed nohup.out from git index."
  fi

  git -C "${TARGET_DIR}" add .
  if ! git -C "${TARGET_DIR}" diff --cached --quiet; then
    git -C "${TARGET_DIR}" commit -m "Provision hardened OpenSkydive dual-plane control plane (v1.9)" \
      || log_warn "git commit failed; check git identity."
  else
    log_step "No staged changes to commit."
  fi

  if ! git -C "${TARGET_DIR}" rev-parse --verify HEAD >/dev/null 2>&1; then
    log_fail "No commit exists (HEAD missing); cannot push."
    return 0
  fi

  REPO_URL="https://github.com/${GITHUB_USER}/${REPO_NAME}.git"
  if ! gh repo view "${GITHUB_USER}/${REPO_NAME}" >/dev/null; then
    gh repo create "${GITHUB_USER}/${REPO_NAME}" --public --source=. --remote=origin \
      || log_warn "gh repo create failed."
  fi

  if git -C "${TARGET_DIR}" remote get-url origin >/dev/null 2>&1; then
    git -C "${TARGET_DIR}" remote set-url origin "${REPO_URL}"
  else
    git -C "${TARGET_DIR}" remote add origin "${REPO_URL}"
  fi

  git -C "${TARGET_DIR}" fetch origin || log_warn "git fetch failed."

  PUSHED=0
  if git -C "${TARGET_DIR}" rev-parse --verify origin/main >/dev/null 2>&1; then
    if ! git -C "${TARGET_DIR}" merge-base --is-ancestor origin/main HEAD; then
      log_warn "Remote main diverged; rebasing local main onto origin/main."
      if git -C "${TARGET_DIR}" pull --rebase origin main; then
        log_step "Rebased local main onto origin/main."
      else
        git -C "${TARGET_DIR}" rebase --abort || true
        # rebase --abort can leave HEAD detached; reattach before pushing.
        if ! git -C "${TARGET_DIR}" symbolic-ref -q HEAD >/dev/null 2>&1; then
          git -C "${TARGET_DIR}" checkout -B main HEAD 2>&1 | tee -a "${TARGET_DIR}/data/git.log" || true
        fi
        log_warn "Rebase conflict; using force-with-lease to replace remote main."
        if git -C "${TARGET_DIR}" push --force-with-lease -u origin main; then
          PUSHED=1
          log_step "Force-with-lease push succeeded."
        else
          log_warn "Force-with-lease push failed."
        fi
      fi
    fi
  fi

  if [ "${PUSHED}" -eq 0 ]; then
    if git -C "${TARGET_DIR}" push -u origin main; then
      PUSHED=1
      log_step "git push succeeded."
    else
      log_warn "git push failed; inspect remote state."
    fi
  fi

  if [ "${PUSHED}" -eq 0 ]; then
    log_fail "No push succeeded; Pages will not update."
    return 0
  fi

  # Ensure local main tracks the pushed commit (guards against push-from-detached)
  if ! git -C "${TARGET_DIR}" symbolic-ref -q HEAD >/dev/null 2>&1; then
    git -C "${TARGET_DIR}" checkout -B main HEAD 2>&1 | tee -a "${TARGET_DIR}/data/git.log" || true
  fi

  if ! gh api \
    --method POST \
    -H "Accept: application/vnd.github+json" \
    "/repos/${GITHUB_USER}/${REPO_NAME}/pages" \
    -f build_type="workflow" >/dev/null 2>&1; then
    gh api \
      --method PUT \
      -H "Accept: application/vnd.github+json" \
      "/repos/${GITHUB_USER}/${REPO_NAME}/pages" \
      -f build_type="workflow" >/dev/null || log_warn "Could not set Pages build_type=workflow."
  fi

  HEAD_SHA="$(git -C "${TARGET_DIR}" rev-parse HEAD)"
  RUN_ID=""
  for i in $(seq 1 12); do
    if RUN_ID="$(gh run list \
      --repo "${GITHUB_USER}/${REPO_NAME}" \
      --commit "${HEAD_SHA}" \
      --limit 1 \
      --json databaseId \
      --jq '.[0].databaseId' 2>/dev/null)"; then
      if [ -n "${RUN_ID}" ] && [ "${RUN_ID}" != "null" ]; then
        log_step "Found workflow run ${RUN_ID} for ${HEAD_SHA}."
        break
      fi
    fi
    sleep 5
  done

  # Force-push can drop the push event. Workaround: workflow_dispatch.
  if [ -z "${RUN_ID}" ] || [ "${RUN_ID}" = "null" ]; then
    log_warn "No workflow run for ${HEAD_SHA}; dispatching workflow_dispatch."
    gh workflow run deploy.yml --repo "${GITHUB_USER}/${REPO_NAME}" --ref main \
      2>&1 | tee -a "${TARGET_DIR}/data/gh.log" || true
    sleep 6
    RUN_ID="$(gh run list --repo "${GITHUB_USER}/${REPO_NAME}" \
      --workflow deploy.yml --limit 1 \
      --json databaseId --jq '.[0].databaseId' 2>/dev/null || true)"
  fi

  if [ -n "${RUN_ID}" ] && [ "${RUN_ID}" != "null" ]; then
    gh run watch "${RUN_ID}" --repo "${GITHUB_USER}/${REPO_NAME}" \
      || log_warn "Workflow run completed with non-zero status."
  else
    log_warn "No workflow run found for HEAD even after workflow_dispatch."
  fi

  PAGES_URL="https://${GITHUB_USER}.github.io/${REPO_NAME}/"
  LIVE_OK=0
  for attempt in $(seq 1 24); do
    CODE="$(curl -s -o /dev/null -w '%{http_code}' "${PAGES_URL}")"
    if [ "${CODE}" = "200" ]; then
      LIVE_OK=1
      log_step "GitHub Pages live (HTTP 200): ${PAGES_URL}"
      break
    fi
    sleep 5
  done

  if [ "${LIVE_OK}" -eq 1 ] && command -v xdg-open >/dev/null; then
    if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
      xdg-open "${PAGES_URL}" || log_warn "xdg-open failed."
    else
      log_warn "No graphical session; open ${PAGES_URL} manually."
    fi
  fi

  return 0
}

run_provision
