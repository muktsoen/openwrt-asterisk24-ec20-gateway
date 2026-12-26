#!/bin/sh
# Idempotent call recording uploader for OpenWrt router -> VPS tg-relay /send-audio
set -u
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
. /usr/local/bin/athena-notify.sh

REC_DIR="/srv/recordings"
STATE_FILE="$REC_DIR/.uploaded.list"
RUN_DIR="/var/run/gw-voice"
LOCK_FILE="$RUN_DIR/upload-rec.lock"
MIN_AGE_SEC=15
MIN_BYTES=45
MAX_BYTES=47185920
EMPTY_MAX_AGE_SEC=3600

[ -d "$REC_DIR" ] && [ ! -L "$REC_DIR" ] || exit 1
mkdir -p "$RUN_DIR" || exit 1
exec 9>"$LOCK_FILE" || exit 1
flock -n 9 || exit 0

[ -f "$STATE_FILE" ] || : > "$STATE_FILE"
chmod 600 "$STATE_FILE" 2>/dev/null || true

NOW_EPOCH=$(date +%s)
UPLOADED=0
FAILED=0
SKIPPED=0

for f in "$REC_DIR"/*.wav; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    base=$(basename "$f")
    done_file="${f}.done"
    meta_file="${f}.meta"
    if grep -Fxq "$base" "$STATE_FILE" 2>/dev/null; then
        [ -f "$done_file" ] && rm -f "$done_file"
        [ -f "$meta_file" ] && rm -f "$meta_file"
        continue
    fi
    size=$(wc -c < "$f" 2>/dev/null | tr -d " ")
    case "$size" in ""|*[!0-9]*) continue ;; esac
    mtime=$(date -r "$f" +%s 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "$NOW_EPOCH")
    case "$mtime" in ""|*[!0-9]*) mtime="$NOW_EPOCH" ;; esac
    age=$((NOW_EPOCH - mtime))

    # Retire empty (<45 byte) WAVs older than 1 hour so cron stops scanning them
    if [ "$size" -lt "$MIN_BYTES" ]; then
        if [ "$age" -ge "$EMPTY_MAX_AGE_SEC" ]; then
            printf "%s\n" "$base" >> "$STATE_FILE"
            rm -f "$done_file" "$meta_file"
        fi
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    # Only upload completed recordings with a .done marker
    if [ ! -f "$done_file" ]; then
        SKIPPED=$((SKIPPED + 1))
        continue
    fi
    if [ "$age" -lt "$MIN_AGE_SEC" ]; then
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    # Determine card topic & direction from filename (no phone numbers logged/sent)
    case "$base" in
        *-card1-*) TOPIC=card1; CARD_LABEL="卡1" ;;
        *-card2-*) TOPIC=card2; CARD_LABEL="卡2" ;;
        *) SKIPPED=$((SKIPPED + 1)); continue ;;
    esac
    case "$base" in
        *-in-*) DIR_LABEL="来电"; tail_raw="${base#*-in-}" ;;
        *-out-*) DIR_LABEL="去电"; tail_raw="${base#*-out-}" ;;
        *) DIR_LABEL="通话"; tail_raw="" ;;
    esac

    # Prefer sanitized .meta sidecar (first line, [0-9+*#] only, max 32 chars)
    peer_num=""
    if [ -f "$meta_file" ] && [ ! -L "$meta_file" ]; then
        raw_meta=$(head -n 1 "$meta_file" 2>/dev/null | tr -d "\r\n ")
        clean_meta=$(printf "%s" "$raw_meta" | tr -cd "0-9+*#" | cut -c1-32)
        if [ -n "$clean_meta" ]; then
            peer_num="$clean_meta"
        fi
    fi
    if [ -z "$peer_num" ]; then
        # Fallback to filename trailing segment; reject UNIQUEID (contains ".") or invalid chars
        tail_raw="${tail_raw%.wav}"
        case "$tail_raw" in
            ""|*[!0-9+*#]*) peer_num="未知" ;;
            *) peer_num=$(printf "%s" "$tail_raw" | cut -c1-32) ;;
        esac
    fi

    if [ "$size" -ge 1048576 ]; then
        mb_whole=$((size / 1048576))
        mb_dec=$(((size % 1048576) * 10 / 1048576))
        size_str="${mb_whole}.${mb_dec} MB"
    else
        kb=$((size / 1024))
        [ "$kb" -lt 1 ] && kb=1
        size_str="${kb} KB"
    fi

    TS_CST=$(TZ=CST-8 date -d "@$mtime" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || TZ=CST-8 date "+%Y-%m-%d %H:%M:%S")

    # 45 MB guard: alert once to alert topic and mark skipped to avoid HTTP 413 retry loops
    if [ "$size" -gt "$MAX_BYTES" ]; then
        ALERT_MSG=$(printf "⚠️ 通话录音超过 45 MB 上限，已跳过自动上传\n卡槽: %s（%s）\n时间: %s\n大小: %s" "$CARD_LABEL" "$DIR_LABEL" "$TS_CST" "$size_str")
        tg_send gw-upload-rec "$ALERT_MSG" "kind=alert" alert || true
        printf "%s\n" "$base" >> "$STATE_FILE"
        rm -f "$done_file" "$meta_file"
        SKIPPED=$((SKIPPED + 1))
        continue
    fi

    # Estimate duration for 8kHz 16-bit mono PCM WAV (16000 bytes/sec)
    data_bytes=$((size - 44))
    dur_sec=$((data_bytes / 16000))
    if [ "$dur_sec" -ge 60 ]; then
        dur_str="$((dur_sec / 60))分$((dur_sec % 60))秒"
    else
        dur_str="${dur_sec}秒"
    fi

    CAPTION=$(printf "🎙 通话录音 · %s（%s）\n号码: %s\n时间: %s\n时长: 约 %s" "$CARD_LABEL" "$DIR_LABEL" "$peer_num" "$TS_CST" "$dur_str")

    if tg_send_audio gw-upload-rec "$TOPIC" "$CAPTION" "$f"; then
        printf "%s\n" "$base" >> "$STATE_FILE"
        rm -f "$done_file" "$meta_file"
        UPLOADED=$((UPLOADED + 1))
    else
        FAILED=$((FAILED + 1))
    fi
done

if [ "$UPLOADED" -gt 0 ] || [ "$FAILED" -gt 0 ]; then
    logger -t gw-upload-rec "done uploaded=$UPLOADED failed=$FAILED skipped=$SKIPPED"
fi
[ "$FAILED" -eq 0 ]
