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
