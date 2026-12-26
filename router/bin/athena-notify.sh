#!/bin/sh
# Sourced from root-owned code only. Relay settings are data, not shell code.
umask 077
tg_read_config() {
    local line
    TG_RELAY_URL= TG_RELAY_SECRET=
    [ -f /etc/asterisk/.tg_env ] && [ ! -L /etc/asterisk/.tg_env ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          TG_RELAY_URL=*) [ -z "$TG_RELAY_URL" ] || return 1; TG_RELAY_URL=${line#*=} ;;
          TG_RELAY_SECRET=*) [ -z "$TG_RELAY_SECRET" ] || return 1; TG_RELAY_SECRET=${line#*=} ;;
          ''|'#'*) ;;
          *) return 1 ;;
        esac
    done < /etc/asterisk/.tg_env || return 1
    case "$TG_RELAY_URL" in
        http://<VPS_TS_IP>:18792/?*) ;;
        *) return 1 ;;
    esac
    case "${TG_RELAY_URL#http://<VPS_TS_IP>:18792/}" in *[!A-Za-z0-9._/-]*) return 1 ;; esac
    case "$TG_RELAY_SECRET" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
    return 0
}

tg_decode_sender() {
    case "$1" in
       b64:*) printf %s "${1#b64:}" | base64 -d 2>/dev/null ;;
       *) printf %s "$1" ;;
    esac
}

tg_card_topic() {
    case "$1" in
        card2|"卡2"|2) echo card2 ;;
        alert|"警报"|"报警") echo alert ;;
        *) echo card1 ;;
    esac
}

tg_send() {
    local tag="$1" msg="$2" meta="$3" topic="${4:-}" payload resp http_code ok
    tg_read_config || { logger -t "$tag" "err=invalid_relay_config"; return 1; }
    case "$topic" in
        ""|card1|card2|alert) ;;
        *) topic="" ;;
    esac
    if [ -n "$topic" ]; then
        payload=$(printf %s "$msg" | jq -Rs --arg t "$topic" '{text: ., topic: $t}') || return 1
    else
        payload=$(printf %s "$msg" | jq -Rs '{text: .}') || return 1
    fi
    resp=$(mktemp /tmp/gw-reply.XXXXXX) || return 1
    # Keep the bearer header and message off the curl command line.
    http_code=$(printf 'Authorization: Bearer %s\n' "$TG_RELAY_SECRET" |
      curl -q --noproxy '*' -sS -o "$resp" -w '%{http_code}' --max-time 12 \
        -X POST "$TG_RELAY_URL" -H @- -H 'Content-Type: application/json' \
        --data-binary @/proc/self/fd/3 3<<GW_JSON 2>/dev/null
$payload
GW_JSON
    ) || http_code=000
    ok=false
    jq -e '.ok == true' "$resp" >/dev/null 2>&1 && ok=true
    rm -f "$resp"
    unset TG_RELAY_SECRET
    logger -t "$tag" "http=${http_code:-000} ok=$ok topic=${topic:-default} $meta"
    [ "$http_code" = 200 ] && [ "$ok" = true ]
}

tg_send_audio() {
    local tag="$1" topic="$2" caption="$3" filepath="$4" audio_url resp http_code ok
    tg_read_config || { logger -t "$tag" "err=invalid_relay_config"; return 1; }
    case "$topic" in
        card1|card2) ;;
        *) logger -t "$tag" "err=invalid_topic"; return 1 ;;
    esac
    [ -f "$filepath" ] && [ ! -L "$filepath" ] || return 1
    audio_url="${TG_RELAY_URL%/send}/send-audio"
    resp=$(mktemp /tmp/gw-audio.XXXXXX) || return 1
    http_code=$(printf 'Authorization: Bearer %s\n' "$TG_RELAY_SECRET" |
      curl -q --noproxy '*' -sS -o "$resp" -w '%{http_code}' --max-time 90 \
        -X POST "$audio_url" -H @- \
        -F "topic=$topic" \
        -F "caption=$caption" \
        -F "audio=@$filepath" 2>/dev/null
    ) || http_code=000
    ok=false
    jq -e '.ok == true' "$resp" >/dev/null 2>&1 && ok=true
    rm -f "$resp"
    unset TG_RELAY_SECRET
    logger -t "$tag" "audio http=${http_code:-000} ok=$ok topic=$topic"
    [ "$http_code" = 200 ] && [ "$ok" = true ]
}
