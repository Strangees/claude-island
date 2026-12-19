#!/bin/bash
# Adds Claude Code hooks that send each event to Claude Island on 127.0.0.1:47823.
# Idempotent; backs up settings.json first. Remove with: ./install-hooks.sh --uninstall
# If Claude Island isn't running, curl fails at once and Claude carries on as normal.
set -euo pipefail
SETTINGS="$HOME/.claude/settings.json"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
cp "$SETTINGS" "$SETTINGS.island-backup"

CMD="curl -s -m 1 -X POST -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:47823/event >/dev/null 2>&1 || true"
EVENTS='["SessionStart","UserPromptSubmit","PreToolUse","PostToolUse","Notification","Stop","SessionEnd"]'
MODE="${1:-install}"

jq --arg cmd "$CMD" --argjson events "$EVENTS" --arg mode "$MODE" '
  def strip: map(.hooks |= map(select((.command // "") | contains("127.0.0.1:47823") | not)))
             | map(select(.hooks | length > 0));
  .hooks = (.hooks // {})
  | .hooks |= with_entries(.value |= strip)
  | if $mode == "--uninstall" then .
    else reduce $events[] as $e (.;
      .hooks[$e] = ((.hooks[$e] // []) + [{matcher: "*", hooks: [{type: "command", command: $cmd, timeout: 2}]}]))
    end
  | .hooks |= with_entries(select(.value | length > 0))
  | if .hooks == {} then del(.hooks) else . end
' "$SETTINGS.island-backup" > "$SETTINGS.tmp" && mv "$SETTINGS.tmp" "$SETTINGS"

if [ "$MODE" = "--uninstall" ]; then echo "Removed Claude Island hooks from $SETTINGS"; else echo "Installed Claude Island hooks in $SETTINGS (backup: $SETTINGS.island-backup)"; fi
