#!/bin/bash
# ==============================================================================
# APRIL EYEWEAR - DISCORD NOTIFICATION HELPER (JSON-safe, dipakai script DR)
#
# Cara pakai (di-source):
#   . /home/ubuntu/bin/notify-discord.sh
#   discord_notify "pesan"
#
# Atau langsung:
#   ./notify-discord.sh "pesan"
#
# Webhook dibaca dari DISCORD_WEBHOOK_URL (env) atau
# /home/ubuntu/.config/april/notify.env.
# ==============================================================================

discord_notify() {
  local message="${1:-}"
  local webhook="${DISCORD_WEBHOOK_URL:-}"

  if [ -z "$webhook" ] && [ -f "${NOTIFY_ENV:-/home/ubuntu/.config/april/notify.env}" ]; then
    # shellcheck disable=SC1090
    . "${NOTIFY_ENV:-/home/ubuntu/.config/april/notify.env}"
    webhook="${DISCORD_WEBHOOK_URL:-}"
  fi

  if [ -z "$webhook" ]; then
    echo "[notify-discord] DISCORD_WEBHOOK_URL belum diset; pesan tidak terkirim: $message" >&2
    return 1
  fi

  local payload
  payload="$(MSG="$message" python3 -c '
import json, os
msg = os.environ.get("MSG", "")
if len(msg) > 1900:
    msg = msg[:1890] + "\n…(terpotong)"
print(json.dumps({"content": msg}))
')" || return 1

  local resp code attempt
  resp="$(mktemp)"
  for attempt in 1 2 3; do
    code="$(curl -sS -m 15 -o "$resp" -w '%{http_code}' \
      -H 'Content-Type: application/json' -X POST -d "$payload" "$webhook" 2>/dev/null || echo "000")"
    case "$code" in
      200|204)
        rm -f "$resp"
        return 0
        ;;
      429|5*|000)
        sleep "$attempt"
        ;;
      *)
        echo "[notify-discord] gagal kirim (HTTP $code): $(head -c 200 "$resp" 2>/dev/null)" >&2
        rm -f "$resp"
        return 1
        ;;
    esac
  done

  echo "[notify-discord] gagal kirim setelah retry (HTTP $code): $(head -c 200 "$resp" 2>/dev/null)" >&2
  rm -f "$resp"
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  discord_notify "$*"
fi
