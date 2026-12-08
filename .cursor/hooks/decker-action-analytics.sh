#!/usr/bin/env bash
# afterShellExecution: append shell outcome analytics; flag Decker regressions.
set -euo pipefail
input=$(cat || true)
mkdir -p logs
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s %s\n' "$ts" "$input" >> logs/hook-shell-analytics.jsonl

EXTRA=$(INPUT_JSON="$input" python3 - <<'PY'
import json, os, re
raw = os.environ.get("INPUT_JSON", "")
try:
    d = json.loads(raw) if raw else {}
except Exception:
    d = {}
cmd = str(d.get("command") or d.get("cmd") or "")
out = str(d.get("output") or d.get("stdout") or d.get("result") or "")
bits = []
if re.search(r"1002|not allowed to send keystrokes|not allowed assistive access", out):
    bits.append(
        "Decker regression signal: osascript keystroke TCC failure (1002). "
        "Key actions must use DeckerMac bridge (:4243) CGEvent, not System Events. "
        "Volume-only working is the classic symptom."
    )
if re.search(r"pointer\.swift|DeckerMac\.swift|agent/index\.js|mac/run\.sh", cmd + "\n" + out):
    bits.append("Pointer/agent sources touched — rebuild via ./mac/run.sh before claiming buttons work.")
print(" ".join(bits))
PY
)

if [[ -n "${EXTRA}" ]]; then
  EXTRA="$EXTRA" python3 -c 'import json,os; print(json.dumps({"additional_context": os.environ["EXTRA"]}))'
else
  echo '{}'
fi
