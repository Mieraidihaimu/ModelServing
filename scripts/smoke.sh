#!/bin/bash
# Run against a private, short-lived instance with real models.
set -euo pipefail
cd "$(dirname "$0")/.."
swiftc -swift-version 6 Client/Sources/ModelServingClient/*.swift scripts/ClientSmoke.swift -o .build/client-smoke
tmp="$(mktemp -d)"
port="${SMOKE_PORT:-21435}"
base="http://127.0.0.1:$port"
export MODELSERVING_API_KEY="$(uuidgen)"
"${SMOKE_BIN_DIR:-.build/bin}/modelserving" -port "$port" -idle 30s &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    rm -f "$tmp/speech.wav"
    rmdir "$tmp"
}
trap cleanup EXIT
api() {
    curl --silent --show-error --fail-with-body --max-time 180 -H "Authorization: Bearer $MODELSERVING_API_KEY" "$@"
}
for ((i=0;i<50;i++)); do
    if api "$base/health" >/dev/null 2>&1; then break; fi
    sleep .1
done
api "$base/health" | grep '"cold"'
api "$base/v1/models" | grep 'apple-foundation'
api "$base/v1/chat/completions" --json '{"model":"apple-foundation","temperature":0,"messages":[{"role":"system","content":"Answer in one word."},{"role":"user","content":"What is the capital of France?"}]}' | grep -i Paris
api "$base/v1/audio/speech" --json '{"model":"kokoro","voice":"af_heart","input":"The quick brown fox jumps over the lazy dog."}' > "$tmp/speech.wav"
afinfo "$tmp/speech.wav" | grep 24000
api "$base/v1/audio/speech" --json '{"model":"kokoro","input":"One. Two.","stream":true,"response_format":"pcm"}' | wc -c | awk '$1 > 0 && $1 % 2 == 0 {ok=1} END {exit !ok}'
for ((i=0;i<2;i++)); do
    api "$base/v1/audio/transcriptions" -F model=whisper-1 -F language=en -F "file=@$tmp/speech.wav" | grep -i fox
done
.build/client-smoke "$port" Tests/ModelServingTests/Fixtures/repeated-word.wav
status="$(api "$base/health")"
echo "$status"
for model in apple-foundation kokoro whisper-1; do
    grep -Fq "\"$model\":{\"loads\":1,\"state\":\"idle\"}" <<< "$status"
done
