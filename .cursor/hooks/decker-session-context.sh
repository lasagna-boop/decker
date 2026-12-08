#!/usr/bin/env bash
# sessionStart: inject Decker control-plane health so agents don't guess.
set -euo pipefail
input=$(cat || true)

health="down"
bridge="down"
ax_hint=""
if curl -fsS -m 1 http://127.0.0.1:4242/health >/dev/null 2>&1; then
  health="up"
fi
if printf 'ping\n' | nc -w 1 127.0.0.1 4243 2>/dev/null | grep -q OK; then
  bridge="up"
else
  bridge="down"
fi

log_tail=""
if [[ -f "$HOME/Library/Logs/decker-mac-agent.log" ]]; then
  log_tail=$(tail -n 40 "$HOME/Library/Logs/decker-mac-agent.log" | tr '\r' ' ' | sed 's/"/\\"/g' | tail -c 1800 || true)
fi

# Count recent keystroke TCC failures (the classic "only volume works" symptom).
tcc_hits=0
if [[ -f "$HOME/Library/Logs/decker-mac-agent.log" ]]; then
  tcc_hits=$(rg -c "1002|not allowed to send keystrokes|not allowed assistive access" "$HOME/Library/Logs/decker-mac-agent.log" 2>/dev/null || echo 0)
fi

cat <<EOF
{
  "additional_context": "Decker session diagnostics\\n- agent :4242 health=${health}\\n- pointer/key bridge :4243=${bridge}\\n- recent TCC/keystroke failures in agent log: ${tcc_hits}\\n- Volume uses AppleScript volume API (no Accessibility). Play/seek/type/click keys must go through DeckerMac bridge CGEvent (not osascript). If buttons fail with only volume working, restart ./mac/run.sh and ensure Accessibility is enabled for Decker.\\n- Recent agent log (tail): ${log_tail}"
}
EOF
