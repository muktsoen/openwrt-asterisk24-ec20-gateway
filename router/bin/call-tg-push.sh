#!/bin/sh
. /usr/local/bin/athena-notify.sh
CALLER=$(tg_decode_sender "${1:-}") || exit 1
CARD_LABEL="${2:-}"
[ -z "$CALLER" ] && CALLER="未知号码"
[ -z "$CARD_LABEL" ] && CARD_LABEL="卡1"
TOPIC=$(tg_card_topic "$CARD_LABEL")
SENDER_BYTES=$(printf %s "$CALLER" | wc -c | tr -d " ")

NOW_CST=$(TZ=CST-8 date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || date "+%Y-%m-%d %H:%M:%S")
MSG=$(printf "📞 来电 · %s\n号码: %s\n时间: %s" "$CARD_LABEL" "$CALLER" "$NOW_CST")
tg_send call-tg "$MSG" "card=$CARD_LABEL sender_bytes=$SENDER_BYTES" "$TOPIC"
