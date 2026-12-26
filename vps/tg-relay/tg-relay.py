#!/usr/bin/env python3
"""Tailscale-only Telegram relay supporting Forum Topics and .wav call recording upload."""
import hmac
import json
import os
import re
import sys
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BOT_TOKEN = os.environ["TG_BOT_TOKEN"]
CHAT_ID = os.environ["TG_CHAT_ID"]
GROUP_CHAT_ID = os.environ.get("TG_GROUP_CHAT_ID", "").strip()
RELAY_SECRET = os.environ["TG_RELAY_SECRET"]
BIND_IP = os.environ.get("TG_RELAY_BIND", "<VPS_TS_IP>")
BIND_PORT = int(os.environ.get("TG_RELAY_PORT", "18792"))
ALLOWED_CLIENT = os.environ.get("TG_ALLOWED_CLIENT", "<ROUTER_TS_IP>")

TG_API_BASE = f"https://api.telegram.org/bot{BOT_TOKEN}"
MAX_JSON_BODY = 65536
MAX_AUDIO_BYTES = 45 * 1024 * 1024
MAX_MULTIPART_BODY = MAX_AUDIO_BYTES + 262144


def _parse_topic(val: str):
    val = (val or "").strip()
    if not val:
        return None
    if val.lower() == "general":
        return "general"
    if val.isdigit():
        return int(val)
    return None


TOPIC_MAP = {
    "card1": _parse_topic(os.environ.get("TG_TOPIC_CARD1", "")),
    "card2": _parse_topic(os.environ.get("TG_TOPIC_CARD2", "")),
    "alert": _parse_topic(os.environ.get("TG_TOPIC_ALERT", "")),
}


def resolve_target(topic: str):
    t = (topic or "").strip().lower()
    if GROUP_CHAT_ID and t in TOPIC_MAP and TOPIC_MAP[t] is not None:
        tid = None if TOPIC_MAP[t] == "general" else TOPIC_MAP[t]
        return GROUP_CHAT_ID, tid, t
    return CHAT_ID, None, "dm_fallback"


def send_telegram_text(text: str, topic: str = ""):
    target_chat, thread_id, route = resolve_target(topic)
    body_obj = {
        "chat_id": target_chat,
        "text": text,
        "disable_web_page_preview": True,
    }
    if thread_id is not None:
        body_obj["message_thread_id"] = thread_id
    payload = json.dumps(body_obj).encode("utf-8")
    req = urllib.request.Request(
        f"{TG_API_BASE}/sendMessage",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=12) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("ok"):
                return 200, {"ok": True, "route": route}, route
            return 502, {"ok": False, "error": "tg_rejected"}, route
    except urllib.error.HTTPError as e:
        return 502, {"ok": False, "error": f"tg_http_{e.code}"}, route
    except Exception:
        return 502, {"ok": False, "error": "tg_upstream_error"}, route


def _build_multipart(fields: dict, file_field: str, filename: str, file_bytes: bytes, content_type: str):
    boundary = f"----TgRelay{uuid.uuid4().hex}"
    parts = []
    for k, v in fields.items():
        if v is None:
            continue
        parts.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="{k}"\r\n\r\n'
            f"{v}\r\n".encode("utf-8")
        )
    safe_name = os.path.basename(filename).replace('"', "_").replace("\r", "").replace("\n", "")
    parts.append(
        (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="{file_field}"; filename="{safe_name}"\r\n'
            f"Content-Type: {content_type}\r\n\r\n"
        ).encode("utf-8")
        + file_bytes
        + f"\r\n--{boundary}--\r\n".encode("utf-8")
    )
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def _post_telegram_file(method: str, file_field: str, target_chat: str, thread_id, caption: str, filename: str, file_bytes: bytes):
    fields = {"chat_id": target_chat}
    if thread_id is not None:
        fields["message_thread_id"] = str(thread_id)
    if caption:
        fields["caption"] = caption[:1024]
    ctype = "audio/wav" if file_field == "audio" else "application/octet-stream"
    body, header_ctype = _build_multipart(fields, file_field, filename, file_bytes, ctype)
    req = urllib.request.Request(
        f"{TG_API_BASE}/{method}",
        data=body,
        headers={"Content-Type": header_ctype},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("ok"):
                return 200, {"ok": True, "method": method}
            return 502, {"ok": False, "error": "tg_rejected", "method": method}
    except urllib.error.HTTPError as e:
        return e.code, {"ok": False, "error": f"tg_http_{e.code}", "method": method}
    except Exception:
        return 502, {"ok": False, "error": "tg_upstream_error", "method": method}


def send_telegram_audio(topic: str, caption: str, filename: str, file_bytes: bytes):
    target_chat, thread_id, route = resolve_target(topic)
    code, resp = _post_telegram_file("sendAudio", "audio", target_chat, thread_id, caption, filename, file_bytes)
    if code == 200 and resp.get("ok"):
        resp["route"] = route
        return 200, resp, route, "sendAudio"
    # Fall back to sendDocument if Telegram rejects .wav as audio
    code2, resp2 = _post_telegram_file("sendDocument", "document", target_chat, thread_id, caption, filename, file_bytes)
    if code2 == 200 and resp2.get("ok"):
        resp2["route"] = route
        return 200, resp2, route, "sendDocument"
    return 502, {"ok": False, "error": resp2.get("error", "tg_upload_failed")}, route, "sendDocument"


def parse_multipart_form(content_type: str, body: bytes):
    m = re.search(r'boundary=(?:"([^"]+)"|([^;\s]+))', content_type, re.IGNORECASE)
    if not m:
        return None, None
    boundary = (m.group(1) or m.group(2)).encode("latin-1")
    delim = b"--" + boundary
    fields = {}
    files = {}
    segments = body.split(delim)
    for seg in segments[1:]:
        if seg.startswith(b"--"):
            break
        if seg.startswith(b"\r\n"):
            seg = seg[2:]
        elif seg.startswith(b"\n"):
            seg = seg[1:]
        if b"\r\n\r\n" in seg:
            header_raw, data = seg.split(b"\r\n\r\n", 1)
            if data.endswith(b"\r\n"):
                data = data[:-2]
        elif b"\n\n" in seg:
            header_raw, data = seg.split(b"\n\n", 1)
            if data.endswith(b"\n"):
                data = data[:-1]
        else:
            continue
        headers_text = header_raw.decode("utf-8", errors="replace")
        disp_m = re.search(r'Content-Disposition:\s*form-data;([^\r\n]+)', headers_text, re.IGNORECASE)
        if not disp_m:
            continue
        disp = disp_m.group(1)
        name_m = re.search(r'name="([^"]+)"', disp)
        if not name_m:
            continue
        name = name_m.group(1)
        fn_m = re.search(r'filename="([^"]*)"', disp)
        if fn_m is not None:
            files[name] = (os.path.basename(fn_m.group(1)), data)
        else:
            fields[name] = data.decode("utf-8", errors="replace")
    return fields, files


class RelayHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _reply(self, code: int, obj: dict):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _check_client(self) -> bool:
        return self.client_address[0] == ALLOWED_CLIENT

    def _check_auth(self) -> bool:
        auth = self.headers.get("Authorization", "")
        expected = f"Bearer {RELAY_SECRET}"
        return hmac.compare_digest(auth, expected)

    def do_GET(self):
        if self.path == "/health" and self._check_client():
            self._reply(200, {"ok": True})
            return
        self._reply(403 if not self._check_client() else 404, {"ok": False})

    def _handle_send_text(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._reply(400, {"ok": False, "error": "bad_length"})
            return
        if length <= 0 or length > MAX_JSON_BODY:
            self._reply(400, {"ok": False, "error": "invalid_length"})
            return
        try:
            raw = self.rfile.read(length)
            data = json.loads(raw.decode("utf-8"))
        except Exception:
            self._reply(400, {"ok": False, "error": "bad_json"})
            return
        text = data.get("text")
        if not isinstance(text, str) or not text.strip():
            self._reply(400, {"ok": False, "error": "empty_text"})
            return
        topic = data.get("topic", "")
        if not isinstance(topic, str):
            topic = ""
        if len(text) > 4096:
            text = text[:4093] + "..."
        code, resp, route = send_telegram_text(text, topic)
        print(f"send status={code} ok={resp.get('ok')} route={route} chars={len(text)}", flush=True)
        self._reply(code, resp)

    def _handle_send_audio(self):
        ctype = self.headers.get("Content-Type", "")
        if "multipart/form-data" not in ctype.lower():
            self._reply(400, {"ok": False, "error": "expected_multipart"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._reply(400, {"ok": False, "error": "bad_length"})
            return
        if length <= 0 or length > MAX_MULTIPART_BODY:
            self._reply(413, {"ok": False, "error": "payload_too_large"})
            return
        raw = self.rfile.read(length)
        fields, files = parse_multipart_form(ctype, raw)
        if fields is None or files is None:
            self._reply(400, {"ok": False, "error": "bad_multipart"})
            return
        topic = (fields.get("topic") or "").strip().lower()
        if topic not in ("card1", "card2"):
            self._reply(400, {"ok": False, "error": "invalid_topic"})
            return
        caption = (fields.get("caption") or "").strip()
        fentry = files.get("audio") or files.get("file")
        if not fentry:
            self._reply(400, {"ok": False, "error": "missing_audio"})
            return
        filename, file_bytes = fentry
        if not filename.lower().endswith(".wav"):
            self._reply(400, {"ok": False, "error": "invalid_extension"})
            return
        if len(file_bytes) <= 44 or len(file_bytes) > MAX_AUDIO_BYTES:
            self._reply(400, {"ok": False, "error": "invalid_file_size"})
            return
        code, resp, route, method = send_telegram_audio(topic, caption, filename, file_bytes)
        print(f"send-audio status={code} ok={resp.get('ok')} route={route} method={method} bytes={len(file_bytes)}", flush=True)
        self._reply(code, resp)

    def do_POST(self):
        if not self._check_client():
            self._reply(403, {"ok": False, "error": "forbidden"})
            return
        if self.path not in ("/send", "/send-audio"):
            self._reply(404, {"ok": False, "error": "not_found"})
            return
        if not self._check_auth():
            self._reply(401, {"ok": False, "error": "unauthorized"})
            return
        if self.path == "/send":
            self._handle_send_text()
        else:
            self._handle_send_audio()


if __name__ == "__main__":
    server = ThreadingHTTPServer((BIND_IP, BIND_PORT), RelayHandler)
    print(f"tg-relay listening on {BIND_IP}:{BIND_PORT} (allowed={ALLOWED_CLIENT} group_set={bool(GROUP_CHAT_ID)})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    sys.exit(0)
