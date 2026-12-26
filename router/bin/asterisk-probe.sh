#!/bin/sh
# Independent of modem repair. Probe service and registration even when both modems are busy.
. /usr/local/bin/athena-notify.sh
CARDS="card1 card2"
RUN=/var/run/gw-voice
mkdir -p "$RUN" || exit 1
exec 8>"$RUN/probe.lock" || exit 1
flock -n 8 || exit 0
STATE_FILE="$RUN/state"
FAIL_FILE="$RUN/fails"
REASON_FILE="$RUN/reason"
GCOM_SCRIPT="$RUN/probe.gcom"
THRESHOLD=2

pbx() { timeout -k 1 5 /srv/asterisk24/sbin/asterisk -C /srv/asterisk24/etc/asterisk/asterisk.conf -rx "$1" 2>/dev/null; }
send_tg() {
    tg_send asterisk-probe "$(printf '%s\n%s' "$1" "$2")" 'kind=health' alert
}
FAILS=""
add_fail() {
  if [ -z "$FAILS" ]; then FAILS="$1"; else FAILS="${FAILS}, $1"; fi
}

SUMMARY=""
add_summary() {
  if [ -z "$SUMMARY" ]; then SUMMARY="$1"; else SUMMARY="${SUMMARY} | $1"; fi
}

C1001="N/A"
if ! pidof asterisk >/dev/null 2>&1; then
  add_fail "asterisk_down"
  SUMMARY="asterisk=DOWN"
elif ! pbx "core show uptime seconds" | grep -q '^System uptime:'; then
  add_fail "asterisk_cli_unresponsive"
  SUMMARY="asterisk=CLI_ERROR"
else
  if ! CONTACTS=$(pbx "pjsip show contacts"); then
    C1001="Unknown"
    add_fail "1001_query_failed"
  elif printf '%s\n' "$CONTACTS" | awk '$1=="Contact:" && $2~/^1001\// && $(NF-1)=="Avail" {ok=1} END {exit !ok}'; then
    C1001="Avail"
  else
    C1001="Offline"
    add_fail "1001_offline"
  fi
  unset CONTACTS
  DEVICES_OUT=$(pbx "quectel show devices") || DEVICES_OUT=""
  exec 9>"$RUN/modem.lock" || exit 1
  if ! flock -n 9; then
    # The independent SIP check still counts, even while recovery is in progress.
    SUMMARY="modem_check=deferred"
    if [ -z "$FAILS" ]; then
      logger -t asterisk-probe "SKIP modem_lock c1001=$C1001"
      exit 0
    fi
  else
  cat > "$GCOM_SCRIPT" << "GCOMEOF"
opengt
 set com 115200n81
 set comecho off
 set senddelay 0.02
 waitquiet 0.1 0.1
 send "AT+QCFG=\"ims\"^m"
 get 1 "" $s
 print $s
 send "AT+CSQ^m"
 get 1 "" $s
 print $s
 send "AT+QURCCFG=\"urcport\"^m"
 get 1 "" $s
 print $s
 send "AT+CPMS?^m"
 get 1 "" $s
 print $s
 send "AT+CRC?^m"
 get 1 "" $s
 print $s
 send "AT+QINDCFG=\"ccinfo\"^m"
 get 1 "" $s
 print $s
 send "AT^^DSCI?^m"
 get 1 "" $s
 print $s
 exit 0
GCOMEOF

  for DEV in $CARDS; do
    MODEM_PORT="/dev/ec20-${DEV}-modem"
    STATUS=$(echo "$DEVICES_OUT" | awk -v d="$DEV" "\$1==d {print \$3}")
    [ -z "$STATUS" ] && STATUS="Missing"
    case "$STATUS" in
      Free) ;;
      Active|Dialing|Ring|SMS|Outgoing|Incoming|Held|Waiting|Busy)
        add_summary "$DEV=$STATUS,at=deferred"
        continue ;;
      *) add_fail "${DEV}=${STATUS}"; add_summary "$DEV=$STATUS"; continue ;;
    esac

    IMS="unknown"; CSQ="unknown"; URC="unknown"; CPMS="unknown"; CRC="unknown"; CCINFO="unknown"; DSCI="unknown"
    CH_OUT=$(pbx 'core show channels concise') || { add_fail "channels_query_failed"; break; }
    if printf '%s\n' "$CH_OUT" | grep -q "^Quectel/${DEV}-"; then
      add_summary "$DEV=InCall,at=deferred"
      continue
    fi
    unset CH_OUT
    if [ -e "$MODEM_PORT" ]; then
      AT_OUT=$(timeout -k 1 13 gcom -d "$MODEM_PORT" -s "$GCOM_SCRIPT" 2>/dev/null | tr -d "\r")
      echo "$AT_OUT" | grep -q "QCFG: \"ims\",1,1" && IMS="1,1" || { IMS="bad"; add_fail "${DEV}:ims!=1,1"; }
      CSQ=$(echo "$AT_OUT" | awk -F"[: ,]+" "/\+CSQ:/ {print \$2; exit}")
      if [ -z "$CSQ" ] || [ "$CSQ" = "99" ] || [ "$CSQ" -le 0 ] 2>/dev/null; then
        add_fail "${DEV}:csq=${CSQ:-none}"
      fi
      echo "$AT_OUT" | grep -q "QURCCFG: \"urcport\",\"usbat\"" && URC="usbat" || { URC="bad"; add_fail "${DEV}:urcport!=usbat"; }
      # A driver reconnect can reset CPMS even if the PBX PID did not change.
      if echo "$AT_OUT" | grep -qE '^\+CPMS: *"ME"'; then
        CPMS=ME
        rm -f "$RUN/cpms_retry_$DEV"
      else
        CPMS=bad
        add_fail "${DEV}:cpms!=ME"
        if echo "$AT_OUT" | grep -qE '^\+CPMS: *"SM"' && [ ! -e "$RUN/cpms_retry_$DEV" ]; then
          touch "$RUN/cpms_retry_$DEV"
          rm -f "$RUN/quectel_init_$DEV"
          logger -t asterisk-probe "$DEV CPMS=SM; scheduled one idle reinitialization"
        fi
      fi
      echo "$AT_OUT" | grep -qE "CRC:[[:space:]]*0" && CRC="0" || { CRC="bad"; add_fail "${DEV}:crc!=0"; }
      echo "$AT_OUT" | grep -q "QINDCFG: \"ccinfo\",1" && CCINFO="1" || { CCINFO="bad"; add_fail "${DEV}:ccinfo!=1"; }
      echo "$AT_OUT" | grep -qE "\^DSCI:[[:space:]]*1" && DSCI="1" || { DSCI="bad"; add_fail "${DEV}:dsci!=1"; }
    else
      add_fail "${DEV}:modem_port_missing"
    fi
    add_summary "${DEV}=${STATUS},ims=${IMS},csq=${CSQ},urc=${URC},cpms=${CPMS},crc=${CRC},ccinfo=${CCINFO},dsci=${DSCI}"
  done
  rm -f "$GCOM_SCRIPT"

  fi
  exec 9>&-
fi
NOW_CST=$(TZ=CST-8 date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || date "+%Y-%m-%d %H:%M:%S")
PREV_STATE=$(cat "$STATE_FILE" 2>/dev/null || echo "OK")
PREV_FAILS=$(cat "$FAIL_FILE" 2>/dev/null || echo 0)

if [ -z "$FAILS" ]; then
  echo 0 > "$FAIL_FILE"
  echo "OK" > "$STATE_FILE"
  rm -f "$REASON_FILE"
  if [ "$PREV_STATE" = DOWN ] || [ -f "$RUN/recover_pending" ]; then
    logger -t asterisk-probe "RECOVERED ${SUMMARY} c1001=$C1001"
    if send_tg "✅ 网关恢复" "语音网关恢复正常（${SUMMARY}，1001=${C1001}，${NOW_CST}）"; then
      rm -f "$RUN/recover_pending"
    else
      touch "$RUN/recover_pending"
    fi
  else
    logger -t asterisk-probe "OK ${SUMMARY} c1001=$C1001"
  fi
  rm -f "$RUN/down_sent"
else
  COUNT=$((PREV_FAILS + 1))
  echo "$COUNT" > "$FAIL_FILE"
  echo "$FAILS" > "$REASON_FILE"
  if [ "$COUNT" -ge "$THRESHOLD" ]; then
    echo DOWN > "$STATE_FILE"
    rm -f "$RUN/recover_pending"
    if [ ! -f "$RUN/down_sent" ]; then
      logger -t asterisk-probe "ALERT_DOWN fails=$COUNT reason=$FAILS c1001=$C1001"
      if send_tg "🚨 网关告警" "连续 ${COUNT} 次探测失败：${FAILS}（${NOW_CST}）"; then
        touch "$RUN/down_sent"
      fi
    else
      logger -t asterisk-probe "DOWN fails=$COUNT reason=$FAILS c1001=$C1001"
    fi
  else
    echo WARN > "$STATE_FILE"
    logger -t asterisk-probe "WARN fails=$COUNT reason=$FAILS c1001=$C1001"
  fi
fi
