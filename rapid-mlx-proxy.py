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
    marker_template = "\n... [truncated {omitted} chars of {label}; orig {orig}] ...\n"
    # Estimate marker size so total output stays within `limit`
    est_marker_len = len(marker_template.format(omitted=len(text), label=label, orig=len(text)))
    budget = max(0, limit - est_marker_len)
    head_len = int(budget * 0.75)
    tail_len = max(0, budget - head_len)
    omitted = len(text) - head_len - tail_len
    marker = marker_template.format(omitted=omitted, label=label, orig=len(text))
    result = (text[:head_len] + marker + text[-tail_len:]) if tail_len > 0 else (text[:head_len] + marker)
    if len(result) >= len(text):
        return text, False
    return result, True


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


def compute_compact_cutoff(total_tools: int, keep_recent: int, batch_size: int) -> int:
    """Return how many oldest tool outputs to compact, advancing in fixed batches
    so the prompt prefix stays byte-identical between batches (preserving KV cache)."""
    if keep_recent < 0 or total_tools <= keep_recent:
        return 0
    excess = total_tools - keep_recent
    if batch_size <= 1:
        return excess
    return (excess // batch_size) * batch_size


def sanitize_payload(
    payload: dict[str, Any],
    max_tool_chars: int,
    max_msg_chars: int,
    keep_recent_tools: int = 10,
    old_tool_chars: int = 400,
    compact_batch: int = 10,
) -> tuple[dict[str, Any], list[tuple[str, int, int]]]:
    stats: list[tuple[str, int, int]] = []

    # OpenAI Chat Completions & Anthropic Messages
    messages = payload.get("messages")
    if isinstance(messages, list):
        total_tools = 0
        for msg in messages:
            if not isinstance(msg, dict) or "content" not in msg:
                continue
            if msg.get("role") == "tool" or (
                msg.get("role") == "user"
                and isinstance(msg["content"], str)
                and "<tool_response" in msg["content"]
            ):
                total_tools += 1
            elif isinstance(msg["content"], list):
                for part in msg["content"]:
                    if isinstance(part, dict) and part.get("type") == "tool_result":
                        total_tools += 1

        cutoff = compute_compact_cutoff(total_tools, keep_recent_tools, compact_batch)
        tool_idx = 0

        for msg in messages:
            if not isinstance(msg, dict) or "content" not in msg:
                continue
            role = msg.get("role", "")
            if role == "tool" or (
                role == "user"
                and isinstance(msg["content"], str)
                and "<tool_response" in msg["content"]
            ):
                is_old = tool_idx < cutoff
                tool_idx += 1
                limit = old_tool_chars if is_old else max_tool_chars
                label = "old_tool" if is_old else "tool"
                msg["content"] = sanitize_content(msg["content"], limit, label, stats)
            elif isinstance(msg["content"], list):
                # Anthropic tool_result blocks live inside role="user" messages
                new_parts = []
                for part in msg["content"]:
                    if isinstance(part, dict) and part.get("type") == "tool_result":
                        is_old = tool_idx < cutoff
                        tool_idx += 1
                        limit = old_tool_chars if is_old else max_tool_chars
                        label = "old_tool_result" if is_old else "tool_result"
                        part = dict(part)
                        if "content" in part:
                            part["content"] = sanitize_content(part["content"], limit, label, stats)
                        new_parts.append(part)
                    else:
                        new_parts.append(part)
                msg["content"] = sanitize_content(new_parts, max_msg_chars, role or "message", stats)
            else:
                msg["content"] = sanitize_content(msg["content"], max_msg_chars, role or "message", stats)

    # OpenAI Responses API
    inp = payload.get("input")
    if isinstance(inp, list):
        total_tools = sum(
            1
            for item in inp
            if isinstance(item, dict) and item.get("type") == "function_call_output" and "output" in item
        )
        cutoff = compute_compact_cutoff(total_tools, keep_recent_tools, compact_batch)
        tool_idx = 0

        for item in inp:
            if not isinstance(item, dict):
                continue
            if item.get("type") == "function_call_output" and "output" in item:
                is_old = tool_idx < cutoff
                tool_idx += 1
                limit = old_tool_chars if is_old else max_tool_chars
                label = "old_function_call_output" if is_old else "function_call_output"
                item["output"] = sanitize_content(item["output"], limit, label, stats)
            elif "content" in item:
                item["content"] = sanitize_content(item["content"], max_msg_chars, item.get("role", "input"), stats)

    return payload, stats


def make_handler(
    upstream_url: str,
    max_tool_chars: int,
    max_msg_chars: int,
    timeout: float,
    keep_recent_tools: int = 10,
    old_tool_chars: int = 400,
    compact_batch: int = 10,
    temperature: float | None = None,
    top_p: float | None = None,
    top_k: int | None = None,
):
    parsed = urllib.parse.urlsplit(upstream_url)
    upstream_scheme = parsed.scheme or "http"
    upstream_host = parsed.hostname or "127.0.0.1"
    upstream_port = parsed.port or (443 if upstream_scheme == "https" else 80)
    upstream_base_path = parsed.path.rstrip("/")

    class ProxyHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args: Any) -> None:
            client = f"{self.client_address[0]}:{self.client_address[1]}" if self.client_address else self.address_string()
            ua = self.headers.get("User-Agent", "-") if self.headers else "-"
            origin = self.headers.get("Origin", "-") if self.headers else "-"
            referer = self.headers.get("Referer", "-") if self.headers else "-"
            xff = self.headers.get("X-Forwarded-For", "-") if self.headers else "-"
            host = self.headers.get("Host", "-") if self.headers else "-"
            auth_raw = self.headers.get("Authorization", "") if self.headers else ""
            auth_info = auth_raw.split(" ", 1)[0] if auth_raw else "-"
            sys.stderr.write(
                f"[proxy] {client} {fmt % args} | ua={ua!r} host={host!r} origin={origin!r} "
                f"referer={referer!r} xff={xff!r} auth={auth_info}\n"
            )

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
                        payload, stats = sanitize_payload(
                            payload,
                            max_tool_chars,
                            max_msg_chars,
                            keep_recent_tools=keep_recent_tools,
                            old_tool_chars=old_tool_chars,
                            compact_batch=compact_batch,
                        )
                        modified = False
                        if any(k in payload for k in ("messages", "input", "prompt")):
                            if temperature is not None:
                                payload["temperature"] = temperature
                                modified = True
                            if top_p is not None:
                                payload["top_p"] = top_p
                                modified = True
                            if top_k is not None:
                                payload["top_k"] = top_k
                                modified = True
                            sys.stderr.write(
                                f"[proxy] sampling params -> "
                                f"temperature: {payload.get('temperature')}, "
                                f"top_p: {payload.get('top_p')}, "
                                f"top_k: {payload.get('top_k')}\n"
                            )
                        if stats or modified:
                            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                        if stats:
                            grouped: dict[str, list[int]] = {}
                            for lbl, orig, new in stats:
                                entry = grouped.setdefault(lbl, [0, 0, 0])
                                entry[0] += 1
                                entry[1] += orig
                                entry[2] += new
                            summary = ", ".join(
                                f"{lbl} x{cnt} ({orig}->{new})"
                                for lbl, (cnt, orig, new) in grouped.items()
                            )
                            sys.stderr.write(f"[proxy] truncated {summary}\n")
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
    parser.add_argument("--keep-recent-tools", type=int, default=int(os.getenv("KEEP_RECENT_TOOLS", "10")))
    parser.add_argument("--old-tool-chars", type=int, default=int(os.getenv("OLD_TOOL_CHARS", "400")))
    parser.add_argument("--compact-batch", type=int, default=int(os.getenv("COMPACT_BATCH", "10")))
    parser.add_argument("--temperature", type=float, default=(float(os.environ["PROXY_TEMPERATURE"]) if os.getenv("PROXY_TEMPERATURE") else None))
    parser.add_argument("--top-p", type=float, default=(float(os.environ["PROXY_TOP_P"]) if os.getenv("PROXY_TOP_P") else None))
    parser.add_argument("--top-k", type=int, default=(int(os.environ["PROXY_TOP_K"]) if os.getenv("PROXY_TOP_K") else None))
    parser.add_argument("--timeout", type=float, default=float(os.getenv("PROXY_TIMEOUT", "600")))
    args = parser.parse_args()

    handler = make_handler(
        args.upstream,
        args.max_tool_chars,
        args.max_msg_chars,
        args.timeout,
        keep_recent_tools=args.keep_recent_tools,
        old_tool_chars=args.old_tool_chars,
        compact_batch=args.compact_batch,
        temperature=args.temperature,
        top_p=args.top_p,
        top_k=args.top_k,
    )
    server = ThreadingHTTPServer((args.host, args.port), handler)
    sampling_parts = []
    if args.temperature is not None:
        sampling_parts.append(f"temperature={args.temperature}")
    if args.top_p is not None:
        sampling_parts.append(f"top_p={args.top_p}")
    if args.top_k is not None:
        sampling_parts.append(f"top_k={args.top_k}")
    sampling_info = (", " + ", ".join(sampling_parts)) if sampling_parts else ""
    sys.stderr.write(
        f"[proxy] listening on http://{args.host}:{args.port} -> {args.upstream} "
        f"(max_tool_chars={args.max_tool_chars}, max_msg_chars={args.max_msg_chars}, "
        f"keep_recent_tools={args.keep_recent_tools}, old_tool_chars={args.old_tool_chars}, "
        f"compact_batch={args.compact_batch}{sampling_info})\n"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
