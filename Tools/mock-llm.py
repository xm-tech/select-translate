#!/usr/bin/env python3
"""本地假 LLM（OpenAI 兼容），只给 Tools/e2e-llm.swift 端到端测试用。

用法：
    python3 Tools/mock-llm.py                 # 监听 127.0.0.1:18080
    MOCK_LLM_PORT=18081 python3 Tools/mock-llm.py

只实现 POST /v1/chat/completions：把 <source>…</source> 里的原文加上 "[mock] " 前缀原样返回，
让 App 能完整走通「读钥匙串 Key → Bearer 请求 → 解析 choices[0].message.content」。
仅监听本机回环，不访问网络、不落盘。
"""
import json
import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "127.0.0.1"
PORT = int(os.environ.get("MOCK_LLM_PORT", "18080"))


def mock_translation(body):
    messages = body.get("messages") or []
    raw = ""
    for message in messages:
        if isinstance(message, dict) and message.get("role") == "user":
            raw = str(message.get("content", ""))
    match = re.search(r"<source>\s*(.*?)\s*</source>", raw, re.S)
    text = match.group(1) if match else raw
    text = " ".join(text.split())
    if not text:
        text = "hello"
    return "[mock] " + text


class Handler(BaseHTTPRequestHandler):
    server_version = "MockLLM/1.0"

    def _send_json(self, status, payload):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):  # noqa: N802 (http.server 约定)
        if not self.path.rstrip("/").endswith("/chat/completions"):
            self._send_json(404, {"error": {"message": "not found"}})
            return
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
        except (ValueError, UnicodeDecodeError):
            self._send_json(400, {"error": {"message": "invalid json"}})
            return
        reply = mock_translation(body)
        self._send_json(200, {
            "id": "chatcmpl-mock",
            "object": "chat.completion",
            "model": body.get("model", "mock-model"),
            "choices": [{
                "index": 0,
                "message": {"role": "assistant", "content": reply},
                "finish_reason": "stop",
            }],
        })

    def log_message(self, fmt, *args):
        print("[mock-llm] " + (fmt % args), flush=True)


def main():
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print("[mock-llm] listening on http://%s:%d/v1" % (HOST, PORT), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
