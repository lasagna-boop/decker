#!/usr/bin/env bash
# stop: if Decker control files changed this session, force a verify checklist.
set -euo pipefail
input=$(cat || true)
mkdir -p logs
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s stop %s\n' "$ts" "$input" >> logs/hook-stop.jsonl

changed=$(git -C "$(pwd)" status --porcelain -- agent/index.js agent/pointer.swift mac/DeckerMac.swift mac/run.sh 2>/dev/null || true)
if [[ -z "$changed" ]]; then
  echo '{}'
  exit 0
fi

health=$(curl -fsS -m 1 http://127.0.0.1:4242/health 2>/dev/null || echo '{"status":"down"}')
bridge=$(printf 'ping\n' | nc -w 1 127.0.0.1 4243 2>/dev/null | tr -d '\r' || echo down)
key_probe=$(printf 'key 63\n' | nc -w 1 127.0.0.1 4243 2>/dev/null | tr -d '\r' || echo fail)

python3 - <<PY
import json
msg = """Decker files dirty after agent stop.
Changed:
$changed
Live checks: health=$health bridge_ping=$bridge key_probe=$key_probe
Verify before done: ./mac/run.sh, then phone Play/Seek/Click (volume alone is not enough)."""
print(json.dumps({"followup_message": msg}))
PY
