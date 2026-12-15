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
