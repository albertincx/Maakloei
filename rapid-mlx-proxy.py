#!/usr/bin/env python3
"""Lightweight streaming proxy in front of `rapid-mlx serve`.

Automatically truncates oversized tool outputs (OpenAI Chat, OpenAI Responses,
and Anthropic Messages formats) before forwarding requests to rapid-mlx so
huge grep/bash outputs never trigger HTTP 413 or context_length_exceeded.

Zero external dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


HOP_BY_HOP_HEADERS = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def truncate_text(text: str, limit: int, label: str = "output") -> tuple[str, bool]:
    if limit <= 0 or len(text) <= limit:
        return text, False
    head_len = int(limit * 0.75)
    tail_len = max(0, limit - head_len)
    omitted = len(text) - head_len - tail_len
    marker = (
        f"\n\n... [truncated {omitted} chars of {label} by rapid-mlx-proxy; "
        f"original {len(text)} chars, limit {limit}] ...\n\n"
    )
    if tail_len > 0:
        return text[:head_len] + marker + text[-tail_len:], True
    return text[:head_len] + marker, True


def sanitize_content(content: Any, limit: int, label: str, stats: list[tuple[str, int, int]]) -> Any:
    if isinstance(content, str):
        new_text, changed = truncate_text(content, limit, label)
        if changed:
            stats.append((label, len(content), len(new_text)))
        return new_text

    if isinstance(content, list):
        out = []
        for part in content:
            if isinstance(part, dict):
                part_type = part.get("type")
                if part_type == "tool_result":
                    part = dict(part)
                    if "content" in part:
                        part["content"] = sanitize_content(part["content"], limit, "tool_result", stats)
                    out.append(part)
                    continue
                if part_type in ("text", "output_text", "input_text") and isinstance(part.get("text"), str):
                    new_text, changed = truncate_text(part["text"], limit, label)
                    if changed:
                        stats.append((label, len(part["text"]), len(new_text)))
                        part = dict(part)
                        part["text"] = new_text
                    out.append(part)
                    continue
            out.append(part)
        return out

    return content


def sanitize_payload(payload: dict[str, Any], max_tool_chars: int, max_msg_chars: int) -> tuple[dict[str, Any], list[tuple[str, int, int]]]:
    stats: list[tuple[str, int, int]] = []

    # OpenAI Chat Completions & Anthropic Messages
    messages = payload.get("messages")
    if isinstance(messages, list):
        for msg in messages:
            if not isinstance(msg, dict) or "content" not in msg:
                continue
            role = msg.get("role", "")
            if role == "tool":
                msg["content"] = sanitize_content(msg["content"], max_tool_chars, "tool", stats)
            elif isinstance(msg["content"], list):
                # Anthropic tool_result blocks live inside role="user" messages
                new_parts = []
                for part in msg["content"]:
                    if isinstance(part, dict) and part.get("type") == "tool_result":
                        part = dict(part)
                        if "content" in part:
                            part["content"] = sanitize_content(part["content"], max_tool_chars, "tool_result", stats)
                        new_parts.append(part)
                    else:
                        new_parts.append(part)
                msg["content"] = sanitize_content(new_parts, max_msg_chars, role or "message", stats)
            else:
                msg["content"] = sanitize_content(msg["content"], max_msg_chars, role or "message", stats)

    # OpenAI Responses API
    inp = payload.get("input")
    if isinstance(inp, list):
        for item in inp:
            if not isinstance(item, dict):
                continue
            if item.get("type") == "function_call_output" and "output" in item:
                item["output"] = sanitize_content(item["output"], max_tool_chars, "function_call_output", stats)
            elif "content" in item:
                item["content"] = sanitize_content(item["content"], max_msg_chars, item.get("role", "input"), stats)

    return payload, stats


def make_handler(upstream_url: str, max_tool_chars: int, max_msg_chars: int, timeout: float):
    parsed = urllib.parse.urlsplit(upstream_url)
    upstream_scheme = parsed.scheme or "http"
    upstream_host = parsed.hostname or "127.0.0.1"
    upstream_port = parsed.port or (443 if upstream_scheme == "https" else 80)
    upstream_base_path = parsed.path.rstrip("/")

    class ProxyHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            sys.stderr.write(f"[proxy] {self.address_string()} {fmt % args}\n")

        def _read_body(self) -> bytes | None:
            transfer_enc = self.headers.get("Transfer-Encoding", "").lower()
            if "chunked" in transfer_enc:
                chunks: list[bytes] = []
                while True:
                    line = self.rfile.readline(65536)
                    if not line:
                        break
                    size_str = line.split(b";", 1)[0].strip()
                    if not size_str:
                        continue
                    chunk_len = int(size_str, 16)
                    if chunk_len == 0:
                        # Consume trailing CRLF / trailers
                        while True:
                            trailer = self.rfile.readline(65536)
                            if not trailer or trailer in (b"\r\n", b"\n"):
                                break
                        break
                    chunks.append(self.rfile.read(chunk_len))
                    self.rfile.read(2)  # trailing CRLF
                return b"".join(chunks)

            raw_len = self.headers.get("Content-Length")
            if raw_len:
                length = int(raw_len.strip())
                if length > 0:
                    return self.rfile.read(length)
                return b""
            return None

        def _forward(self) -> None:
            try:
                body = self._read_body()
            except ValueError as exc:
                err = json.dumps({"error": {"message": f"Invalid request framing: {exc}"}}).encode("utf-8")
                self.send_response(400)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(err)))
                self.end_headers()
                self.wfile.write(err)
                return

            content_type = self.headers.get("Content-Type", "").lower()
            if body and "application/json" in content_type:
                try:
                    payload = json.loads(body)
                    if isinstance(payload, dict):
                        payload, stats = sanitize_payload(payload, max_tool_chars, max_msg_chars)
                        if stats:
                            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                            summary = ", ".join(f"{lbl} {orig}->{new}" for lbl, orig, new in stats)
                            sys.stderr.write(f"[proxy] truncated ({summary})\n")
                except Exception as exc:
                    sys.stderr.write(f"[proxy] json sanitize skipped: {exc}\n")

            headers = {
                k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP_HEADERS
            }
            headers["Host"] = f"{upstream_host}:{upstream_port}"
            if body is not None:
                headers["Content-Length"] = str(len(body))

            target_path = upstream_base_path + self.path
            conn_cls = (
                http.client.HTTPSConnection
                if upstream_scheme == "https"
                else http.client.HTTPConnection
            )
            conn = conn_cls(upstream_host, upstream_port, timeout=timeout)
            headers_sent = False
            try:
                conn.request(self.command, target_path, body=body, headers=headers)
                resp = conn.getresponse()

                self.close_connection = True
                self.send_response(resp.status, resp.reason)
                resp_content_length = resp.getheader("Content-Length")
                is_chunked = resp_content_length is None
                for k, v in resp.getheaders():
                    kl = k.lower()
                    if kl in HOP_BY_HOP_HEADERS:
                        continue
                    self.send_header(k, v)

                if resp_content_length is not None:
                    self.send_header("Content-Length", resp_content_length)
                else:
                    self.send_header("Transfer-Encoding", "chunked")
                self.send_header("Connection", "close")
                headers_sent = True
                self.end_headers()

                while True:
                    chunk = resp.read1(16384) if hasattr(resp, "read1") else resp.read(16384)
                    if not chunk:
                        break
                    if is_chunked:
                        self.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
                        self.wfile.write(chunk)
                        self.wfile.write(b"\r\n")
                    else:
                        self.wfile.write(chunk)
                    self.wfile.flush()

                if is_chunked:
                    self.wfile.write(b"0\r\n\r\n")
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception as exc:
                if not headers_sent:
                    err = json.dumps({"error": {"message": f"Proxy upstream error: {exc}"}}).encode("utf-8")
                    self.send_response(502)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(err)))
                    self.end_headers()
                    self.wfile.write(err)
                else:
                    sys.stderr.write(f"[proxy] stream interrupted after headers: {exc}\n")
            finally:
                conn.close()

        do_GET = _forward
        do_POST = _forward
        do_PUT = _forward
        do_DELETE = _forward
        do_PATCH = _forward
        do_OPTIONS = _forward
        do_HEAD = _forward

    return ProxyHandler


def main() -> None:
    parser = argparse.ArgumentParser(description="Lightweight truncating proxy for rapid-mlx serve")
    parser.add_argument("--host", default=os.getenv("PROXY_HOST", "127.0.0.1"))
    parser.add_argument("--port", type=int, default=int(os.getenv("PROXY_PORT", "8081")))
    parser.add_argument("--upstream", default=os.getenv("UPSTREAM_URL", "http://127.0.0.1:8080"))
    parser.add_argument("--max-tool-chars", type=int, default=int(os.getenv("MAX_TOOL_CHARS", "24000")))
    parser.add_argument("--max-msg-chars", type=int, default=int(os.getenv("MAX_MSG_CHARS", "120000")))
    parser.add_argument("--timeout", type=float, default=float(os.getenv("PROXY_TIMEOUT", "600")))
    args = parser.parse_args()

    handler = make_handler(args.upstream, args.max_tool_chars, args.max_msg_chars, args.timeout)
    server = ThreadingHTTPServer((args.host, args.port), handler)
    sys.stderr.write(
        f"[proxy] listening on http://{args.host}:{args.port} -> {args.upstream} "
        f"(max_tool_chars={args.max_tool_chars}, max_msg_chars={args.max_msg_chars})\n"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
