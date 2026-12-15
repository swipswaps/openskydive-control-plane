#!/usr/bin/env bash
# Launches llama-server after verifying binary + GGUF + mmproj exist.
# Binds 0.0.0.0 so the container bridge can reach it via host-gateway.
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
    printf '[HINT] Build llama.cpp or extract a release archive: %s\n' \
      "https://github.com/ggml-org/llama.cpp/releases" >&2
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
