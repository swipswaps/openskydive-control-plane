OpenSkydive Dual-Plane Control Plane
====================================

Plane A (Static Frontend):
- Vite + React frontend configured for GitHub Pages subpath '/openskydive-control-plane/'.
- Connects to local bridge on http://127.0.0.1:18787 when available.

Plane B (Local Bridge & Audit Store):
- Python stdlib HTTP bridge bound to 127.0.0.1:18787 (container internal 8787).
- SQLite database with WAL mode, FTS5 full-text index, and PRAGMA busy_timeout=15000.
- Process execution strictly uses subprocess.Popen with timeout kill and pipe reaping.
