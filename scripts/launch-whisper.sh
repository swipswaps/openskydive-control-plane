#!/usr/bin/env bash
# whisper.cpp server accepts WAV files over HTTP, not a raw mic stream.
WHISPER_BIN="${WHISPER_BIN:-${HOME}/whisper.cpp/build/bin/whisper-server}"
MODEL_FILE="${MODEL_FILE:-${HOME}/whisper.cpp/models/ggml-base.en.bin}"
BIND_HOST="${BIND_HOST:-0.0.0.0}"
BIND_PORT="${BIND_PORT:-8081}"
if [ ! -x "${WHISPER_BIN}" ]; then
  if command -v whisper-server >/dev/null; then
    WHISPER_BIN="$(command -v whisper-server)"
  else
    printf '[ERROR] whisper-server executable not found at %s\n' "${WHISPER_BIN}" >&2
    printf '[HINT] Build whisper.cpp from https://github.com/ggml-org/whisper.cpp\n' >&2
    exit 0
  fi
fi
if [ ! -f "${MODEL_FILE}" ]; then
  printf '[ERROR] whisper model missing: %s\n' "${MODEL_FILE}" >&2
  printf '[HINT] Download: ./models/download-ggml-model.sh base ./models\n' >&2
  exit 0
fi
exec "${WHISPER_BIN}" -m "${MODEL_FILE}" \
  --host "${BIND_HOST}" --port "${BIND_PORT}"
