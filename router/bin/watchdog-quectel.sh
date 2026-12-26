#!/bin/sh
# watchdog-quectel.sh - Auto-heal stuck chan_quectel devices + enforce EC20 AT init via gcom

CARDS="card1 card2"
. /usr/local/bin/athena-notify.sh
umask 077
RUN=/var/run/gw-voice
mkdir -p "$RUN" || exit 1
exec 9>"$RUN/modem.lock" || exit 1
flock -n 9 || exit 0
THRESHOLD=2
# The independently scheduled probe handles PBX loss. Never reset a modem on CLI failure.
pbx() { timeout -k 1 5 /srv/asterisk24/sbin/asterisk -C /srv/asterisk24/etc/asterisk/asterisk.conf -rx "$1"; }
pbx "core show uptime seconds" 2>/dev/null | grep -q '^System uptime:' || exit 0
chmod 1777 /var/lock 2>/dev/null || true
PBX_PID=$(ubus call service list '{"name":"asterisk"}' 2>/dev/null | jq -r '.asterisk.instances.instance1 | select(.running==true) | .pid')
case "$PBX_PID" in ''|*[!0-9]*) exit 0 ;; esac

get_status() {
  local dev="$1"
  local s devices
  devices=$(pbx "quectel show devices" 2>/dev/null) || { echo Unknown; return; }
  case "$devices" in *RSSI*) ;; *) echo Unknown; return ;; esac
  s=$(printf "%s\n" "$devices" | awk -v d="$dev" '$1==d {print $3}')
  if [ -z "$s" ]; then echo "Missing"; else echo "$s"; fi
}

get_card_channels() {
  local dev="$1"
  local out c
  out=$(pbx "core show channels concise" 2>/dev/null) || { echo "-1"; return; }
  c=$(printf "%s\n" "$out" | grep -c "^Quectel/${dev}-" || true)
  case "$c" in
    ""|*[!0-9]*) echo "-1" ;;
    *) echo "$c" ;;
  esac
}

has_voice_call_clcc() {
  # Returns 0 if modem reports a VOICE call (mode=0 in +CLCC: idx,dir,stat,mode,mpty,...)
  # Returns 1 ONLY if modem answered OK and has NO voice call (empty or only IMS/data bearer mode=1)
  # Returns 2 if modem port unavailable, timed out, or response incomplete (no OK)
  local dev="$1"
  local port="/dev/ec20-${dev}-modem"
  [ -e "$port" ] || return 2
  local gf="$RUN/wd_clcc_${dev}.gcom"
  cat > "$gf" << 'GCEOF'
opengt
 set com 115200n81
 set comecho off
 set senddelay 0.02
 waitquiet 0.1 0.1
 send "AT+CLCC^m"
 get 1 "" $s
 print $s
 exit 0
GCEOF
  local out
  out=$(timeout -k 1 12 gcom -d "$port" -s "$gf" 2>/dev/null | tr -d '\r')
  rm -f "$gf"
  if echo "$out" | grep -qE '^\+CLCC: [0-9]+,[0-9]+,[0-5],0,'; then
    return 0
  fi
  if echo "$out" | grep -qE '^OK$'; then
    return 1
  fi
  return 2
}

apply_ec20_init() {
  local dev="$1"
  local port="/dev/ec20-${dev}-modem"
  [ -e "$port" ] || return 1
  local gf="$RUN/wd_init_${dev}.gcom"
  cat > "$gf" << 'GCEOF'
opengt
 set com 115200n81
 set comecho off
 set senddelay 0.02
 waitquiet 0.1 0.1
 send "AT+QURCCFG=\"urcport\",\"usbat\"^m"
 get 1 "" $s
 send "AT+CPMS=\"ME\",\"ME\",\"ME\"^m"
 get 1 "" $s
 send "AT+CRC=0^m"
 get 1 "" $s
 send "AT+QINDCFG=\"ccinfo\",1,1^m"
 get 1 "" $s
 send "AT^^DSCI=1^m"
 get 1 "" $s
 exit 0
GCEOF
  local rc=0
  timeout -k 1 12 gcom -d "$port" -s "$gf" >/dev/null 2>&1 || rc=$?
  rm -f "$gf"
  return "$rc"
}

restart_card() {
  local dev="$1"
  local reason="$2"
  local state_file="$RUN/quectel_wd_${dev}"
  [ "$(get_card_channels "$dev")" = 0 ] || return 1
  pbx "core show uptime seconds" 2>/dev/null | grep -q '^System uptime:' || return 1
  [ "$(get_status "$dev")" = "$STATUS" ] || return 1
  logger -t watchdog-quectel "Restarting $dev due to $reason"
  NOW_CST=$(TZ=CST-8 date "+%Y-%m-%d %H:%M:%S" 2>/dev/null || date "+%Y-%m-%d %H:%M:%S")
  WD_MSG=$(printf "⚠️ Watchdog 重启 · %s\n原因: %s\n时间: %s" "$dev" "$reason" "$NOW_CST")
  tg_send watchdog-quectel "$WD_MSG" "dev=$dev kind=watchdog" alert || true
  pbx "quectel restart now $dev" >/dev/null 2>&1
  # Wait for chan_quectel to finish re-init before enforcing urcport=usbat / CPMS=ME
  local i=0
  while [ "$i" -lt 15 ]; do
    sleep 1
    [ "$(get_status "$dev")" = "Free" ] && break
    i=$((i + 1))
  done
  sleep 2
  [ "$(get_status "$dev")" = Free ] || return 1
  if apply_ec20_init "$dev"; then
    echo "$PBX_PID" > "$RUN/quectel_init_$dev"
  else
    rm -f "$RUN/quectel_init_$dev"
  fi
  echo 0 > "$state_file"
}

for DEV in $CARDS; do
  STATE_FILE="$RUN/quectel_wd_${DEV}"
  INIT_FLAG="$RUN/quectel_init_${DEV}"
  STATUS=$(get_status "$DEV")

  if [ "$(cat "$INIT_FLAG" 2>/dev/null)" != "$PBX_PID" ] && [ "$STATUS" = Free ]; then
    [ "$(get_card_channels "$DEV")" = 0 ] || continue
    [ "$(get_status "$DEV")" = Free ] || continue
    apply_ec20_init "$DEV" || { logger -t watchdog-quectel "$DEV init failed"; continue; }
    echo "$PBX_PID" > "$INIT_FLAG"
    logger -t watchdog-quectel "Applied boot init (urcport=usbat, CPMS=ME, CRC=0, ccinfo=1,1, DSCI=1) on $DEV"
  fi

  case "$STATUS" in
    Ring|Dialing)
      CH=$(get_card_channels "$DEV")
      [ "$CH" = 0 ] || { echo 0 > "$STATE_FILE"; continue; }
      has_voice_call_clcc "$DEV"
      CLCC_RC=$?
      if [ "$CH" = "0" ] && [ "$CLCC_RC" -eq 1 ]; then
        logger -t watchdog-quectel "$DEV ghost candidate state=$STATUS card_channels=$CH clcc_voice=$CLCC_RC; rechecking in 10s"
        sleep 10
        STATUS2=$(get_status "$DEV")
        CH2=$(get_card_channels "$DEV")
        [ "$CH2" = 0 ] || continue
        has_voice_call_clcc "$DEV"
        CLCC_RC2=$?
        case "$STATUS2" in
          Ring|Dialing)
            if [ "$CH2" = "0" ] && [ "$CLCC_RC2" -eq 1 ]; then
              restart_card "$DEV" "confirmed ghost state=$STATUS2 (card_channels=$CH2 clcc_voice=$CLCC_RC2 after 10s)"
            else
              logger -t watchdog-quectel "$DEV state=$STATUS2 active or CLCC unknown (card_channels=$CH2 clcc_voice=$CLCC_RC2); skipping restart"
              echo 0 > "$STATE_FILE"
            fi
            ;;
          *)
            logger -t watchdog-quectel "$DEV cleared after 10s state=$STATUS2"
            echo 0 > "$STATE_FILE"
            ;;
        esac
      else
        logger -t watchdog-quectel "$DEV state=$STATUS card_channels=$CH clcc_voice=$CLCC_RC; leaving untouched"
        echo 0 > "$STATE_FILE"
      fi
      ;;
    Invalid|Not|Missing|Discon*)
      PREV=$(cat "$STATE_FILE" 2>/dev/null || echo 0)
      COUNT=$((PREV + 1))
      echo "$COUNT" > "$STATE_FILE"
      logger -t watchdog-quectel "$DEV state=$STATUS count=$COUNT/$THRESHOLD"
      if [ "$COUNT" -ge "$THRESHOLD" ]; then
        restart_card "$DEV" "persistent state=$STATUS"
      fi
      ;;
    *)
      if [ -f "$STATE_FILE" ] && [ "$(cat "$STATE_FILE" 2>/dev/null)" != "0" ]; then
        logger -t watchdog-quectel "$DEV recovered state=$STATUS"
      fi
      echo 0 > "$STATE_FILE"
      ;;
  esac
done
