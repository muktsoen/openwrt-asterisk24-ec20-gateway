#!/bin/sh
. /usr/local/bin/athena-notify.sh
SENDER=$(tg_decode_sender "${1:-}") || exit 1
[ -n "$SENDER" ] || SENDER=Unknown
B64="${2:-}"
CARD_LABEL="${3:-}"
[ -z "$CARD_LABEL" ] && CARD_LABEL="卡1"
TOPIC=$(tg_card_topic "$CARD_LABEL")
SENDER_BYTES=$(printf %s "$SENDER" | wc -c | tr -d " ")
B64_BYTES=$(printf %s "$B64" | wc -c | tr -d " ")

BODY=$(printf %s "$B64" | base64 -d 2>/dev/null)
if [ -z "$BODY" ] && [ "$B64_BYTES" -gt 0 ]; then
  logger -t sms-tg "err=b64_decode_failed card=${CARD_LABEL} sender_bytes=${SENDER_BYTES} b64_bytes=${B64_BYTES}"
  exit 1
fi

MSG=$(printf "📩[%s] %s\n%s" "$CARD_LABEL" "$SENDER" "$BODY")
tg_send sms-tg "$MSG" "card=$CARD_LABEL sender_bytes=$SENDER_BYTES b64_bytes=$B64_BYTES" "$TOPIC"
