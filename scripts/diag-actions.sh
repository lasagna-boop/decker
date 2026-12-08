#!/usr/bin/env bash
# Offline analytics for Decker button failures.
set -euo pipefail
LOG="${HOME}/Library/Logs/decker-mac-agent.log"
echo "== Decker action diagnostics =="
echo "time: $(date)"
echo
echo "-- ports --"
lsof -nP -iTCP:4242,4243,8081 -sTCP:LISTEN || true
echo
echo "-- health --"
curl -fsS -m 2 http://127.0.0.1:4242/health || echo 'agent health: DOWN'
echo
echo "-- bridge ping / key probe --"
printf 'ping\n' | nc -w 1 127.0.0.1 4243 || echo 'bridge: DOWN'
printf 'key 63\n' | nc -w 1 127.0.0.1 4243 || echo 'key probe: FAIL'
echo
if [[ -f "$LOG" ]]; then
  echo "-- last 30 agent lines --"
  tail -n 30 "$LOG"
  echo
  echo "-- failure counts --"
  echo -n "TCC keystroke 1002: "; rg -c "1002|not allowed to send keystrokes" "$LOG" || echo 0
  echo -n "assistive access: "; rg -c "not allowed assistive access|-25211" "$LOG" || echo 0
  echo -n "volume-up/down OK: "; rg -c "action .*volume-(up|down)" "$LOG" || echo 0
  echo -n "video-* failures: "; rg -c "action video-.* failed" "$LOG" || echo 0
  echo -n "pointer-click OK logs: "; rg -c "action .*pointer-click" "$LOG" || echo 0
else
  echo "no agent log at $LOG"
fi
