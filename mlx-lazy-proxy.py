#!/usr/bin/env python3
import argparse
import atexit
import hmac
import http.server
import json
import os
import pathlib
import re
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
import webbrowser

LISTEN_PORT = 8082
BACKEND_PORT = 8081
LISTEN_HOST = "127.0.0.1"
API_KEY: str | None = None
FULL_OFFLINE: bool = False
ENABLE_GUI: bool = True
IDLE_TIMEOUT = 300  # секунд простоя до выгрузки модели
DEFAULT_MODEL = "mlx-community/gemma-4-e4b-it-qat-OptiQ-4bit"
PINNED_MODEL: str | None = None
MLX_LM_SPEC = "mlx-lm>=0.31.1"
SERVER_LOG_FILE = "/tmp/mlx-server.log"
PROXY_LOG_FILE = "/tmp/mlx-proxy.log"
MAX_LOG_BYTES = 4 * 1024 * 1024
KEEP_LOG_BYTES = 2 * 1024 * 1024
MAX_BODY_BYTES = 220_000  # ~50k токенов, защита от переполнения 18 GB Unified Memory
KV_CACHE_BYTES = 2 * 1024 * 1024 * 1024  # 2 GB лимит KV-кэша
HF_HUB_DIR = pathlib.Path(os.path.expanduser("~/.cache/huggingface/hub"))
LAST_MODEL_FILE = pathlib.Path(os.path.expanduser("~/.cache/mlx-lazy-last-model"))
MODEL_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$")
MODELS_CACHE_TTL = 15.0

proc = None
loaded_model: str | None = None
dl_proc = None
last_req = 0.0
active_requests = 0
lock = threading.Lock()
cleanup_lock = threading.Lock()
cache_lock = threading.Lock()
_models_cache_ts = 0.0
_models_cache: list[tuple[str, float]] = []
_dir_size_cache: dict[str, tuple[tuple[float, float], float]] = {}
stop_event = threading.Event()
http_server: http.server.ThreadingHTTPServer | None = None
infer_sem = threading.Semaphore(1)  # очередь: не более 1 инференса на Metal одновременно


def _is_valid_model_spec(model_spec: str) -> bool:
    if not model_spec or "\x00" in model_spec or model_spec.startswith("-"):
        return False
    if PINNED_MODEL and model_spec == PINNED_MODEL:
        return True
    return bool(MODEL_ID_RE.match(model_spec))


def _rotate_log_if_needed(path: str) -> None:
    try:
        size = os.path.getsize(path)
        if size <= MAX_LOG_BYTES:
            return
        with open(path, "rb") as f:
            f.seek(max(0, size - KEEP_LOG_BYTES))
            tail = f.read()
        nl = tail.find(b"\n")
        if nl != -1:
            tail = tail[nl + 1:]
        tmp_path = f"{path}.tmp"
        with open(tmp_path, "wb") as f:
            f.write(tail)
        os.replace(tmp_path, path)
    except OSError:
        pass


def dir_size_gb(path: pathlib.Path) -> float:
    total = 0
    for p in path.rglob("*"):
        if p.is_file() and not p.is_symlink():
            try:
                total += p.stat().st_size
            except OSError:
                pass
    return total / (1024 ** 3)


def list_local_models(force_refresh: bool = False) -> list[tuple[str, float]]:
    global _models_cache_ts, _models_cache
    now = time.monotonic()
    with cache_lock:
        if not force_refresh and _models_cache and (now - _models_cache_ts < MODELS_CACHE_TTL):
            return list(_models_cache)

    models: list[tuple[str, float]] = []
    if not HF_HUB_DIR.exists():
        with cache_lock:
            _models_cache = []
            _models_cache_ts = now
        return models

    live_keys: set[str] = set()
    for d in sorted(HF_HUB_DIR.glob("models--*")):
        snaps = d / "snapshots"
        try:
            if not snaps.exists() or not any(snaps.iterdir()):
                continue
            d_mtime = d.stat().st_mtime
            snaps_mtime = snaps.stat().st_mtime
        except OSError:
            continue
        parts = d.name[len("models--"):].split("--", 1)
        if len(parts) == 2:
            repo_id = f"{parts[0]}/{parts[1]}"
            cache_key = str(d)
            live_keys.add(cache_key)
            stamp = (d_mtime, snaps_mtime)
            with cache_lock:
                cached = _dir_size_cache.get(cache_key)
            if not force_refresh and cached is not None and cached[0] == stamp:
                size_gb = cached[1]
            else:
                size_gb = dir_size_gb(d)
                with cache_lock:
                    _dir_size_cache[cache_key] = (stamp, size_gb)
            models.append((repo_id, size_gb))

    with cache_lock:
        for stale_key in list(_dir_size_cache.keys()):
            if stale_key not in live_keys:
                _dir_size_cache.pop(stale_key, None)
        _models_cache = models
        _models_cache_ts = time.monotonic()
    return list(models)


def download_model(repo_id: str) -> bool:
    global dl_proc
    print(f"\nСкачиваю модель {repo_id} через huggingface_hub...", flush=True)
    cmd = [
        "uvx", "--from", MLX_LM_SPEC, "python", "-c",
        "import sys; from huggingface_hub import snapshot_download; snapshot_download(sys.argv[1])",
        repo_id,
    ]
    dl_proc = subprocess.Popen(cmd, start_new_session=True)
    try:
        returncode = dl_proc.wait()
    finally:
        dl_proc = None

    if returncode != 0:
        print(f"Ошибка скачивания {repo_id} (код {returncode}).", file=sys.stderr)
        return False
    print(f"Модель {repo_id} скачана и готова к запуску.\n", flush=True)
    return True


def kill_proc_group(p: subprocess.Popen | None, wait_timeout: float = 5.0) -> None:
    if not p or p.poll() is not None:
        return
    try:
        pgid = os.getpgid(p.pid)
    except OSError:
        return
    if wait_timeout <= 0:
        try:
            os.killpg(pgid, signal.SIGKILL)
            p.wait(timeout=1.0)
        except (OSError, subprocess.TimeoutExpired):
            pass
        return
    try:
        os.killpg(pgid, signal.SIGTERM)
    except OSError:
        return
    try:
        p.wait(timeout=wait_timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(pgid, signal.SIGKILL)
            p.wait(timeout=1.0)
        except (OSError, subprocess.TimeoutExpired):
            pass


def cleanup(reason: str | None = None, force: bool = False) -> None:
    global proc, loaded_model, dl_proc
    stop_event.set()
    with cleanup_lock:
        if reason:
            log_proxy(reason)
        timeout = 0.0 if force else 2.0
        kill_proc_group(dl_proc, wait_timeout=timeout)
        dl_proc = None
        kill_proc_group(proc, wait_timeout=timeout)
        proc = None
        loaded_model = None


def stop(signum, frame) -> None:
    if http_server is None:
        stop_event.set()
        raise SystemExit(128 + signum)
    if stop_event.is_set():
        # Avoid acquiring locks or doing I/O inside a signal handler.
        for p in (dl_proc, proc):
            if p and p.poll() is None:
                try:
                    os.killpg(os.getpgid(p.pid), signal.SIGKILL)
                except OSError:
                    pass
        os._exit(128 + signum)
    stop_event.set()

    def _shutdown() -> None:
        log_proxy(f"Stopping proxy (signal={signum})")
        http_server.shutdown()

    threading.Thread(target=_shutdown, daemon=True).start()


def load_last_model() -> str | None:
    try:
        val = LAST_MODEL_FILE.read_text(encoding="utf-8").strip()
        return val or None
    except OSError:
        return None


def save_last_model(model: str) -> None:
    try:
        LAST_MODEL_FILE.parent.mkdir(parents=True, exist_ok=True)
        LAST_MODEL_FILE.write_text(model + "\n", encoding="utf-8")
    except OSError:
        pass


def select_model_interactive() -> str:
    last_model = load_last_model()
    while True:
        models = list_local_models()
        print("\n=== Доступные локальные модели (Hugging Face cache) ===")
        if last_model:
            print(f"Последняя выбранная: {last_model}")
        default_idx = None
        for idx, (repo_id, size_gb) in enumerate(models, 1):
            tags = []
            if repo_id == last_model:
                tags.append("последняя")
                default_idx = idx
            if repo_id == DEFAULT_MODEL:
                tags.append("по умолчанию")
            mark = f" ({', '.join(tags)})" if tags else ""
            print(f"  [{idx}] {repo_id}  ({size_gb:.2f} GB){mark}")
        add_idx = len(models) + 1
        print(f"  [{add_idx}] + Добавить и скачать новую модель")

        default_choice = str(default_idx) if default_idx else ("1" if models else str(add_idx))
        raw = input(f"\nВыберите номер [{default_choice}]: ").strip() or default_choice
        if not raw.isdigit():
            print("Введите номер из списка.")
            continue
        choice = int(raw)
        if 1 <= choice <= len(models):
            return models[choice - 1][0]
        if choice == add_idx:
            repo_id = input("Введите Hugging Face repo ID (например, mlx-community/...): ").strip()
            if not repo_id or "/" not in repo_id:
                print("Некорректный repo ID, нужен формат owner/model.")
                continue
            if download_model(repo_id):
                return repo_id
        else:
            print("Неверный номер.")


def log_proxy(msg: str) -> None:
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}"
    print(line, flush=True)
    try:
        with open(PROXY_LOG_FILE, "a", encoding="utf-8") as f:
            f.write(line + "\n")
        _rotate_log_if_needed(PROXY_LOG_FILE)
    except OSError:
        pass


def backend_ready() -> bool:
    try:
        with socket.create_connection(("127.0.0.1", BACKEND_PORT), timeout=0.5):
            return True
    except OSError:
        return False


def _tail_server_log(offset: int) -> str:
    try:
        with open(SERVER_LOG_FILE, "rb") as f:
            f.seek(offset)
            chunk = f.read().decode("utf-8", errors="replace").strip()
        if not chunk:
            return ""
        lines = [ln.strip() for ln in chunk.splitlines() if ln.strip()]
        return " | ".join(lines[-4:])
    except OSError:
        return ""


def _find_local_mlx_python() -> str | None:
    script_dir = pathlib.Path(__file__).resolve().parent
    candidates = [
        script_dir / ".venv" / "bin" / "python",
        pathlib.Path(sys.executable),
    ]
    seen: set[str] = set()
    for candidate in candidates:
        py = str(candidate)
        if py in seen or not candidate.is_file():
            continue
        seen.add(py)
        try:
            res = subprocess.run(
                [py, "-c", "import importlib.util, sys; sys.exit(0 if importlib.util.find_spec('mlx_lm.server') else 1)"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            )
            if res.returncode == 0:
                return py
        except (OSError, subprocess.SubprocessError):
            continue
    return None


def _spawn_mlx_server(target_model: str, offline: bool, local_python: str | None = None) -> tuple[subprocess.Popen, int]:
    _rotate_log_if_needed(SERVER_LOG_FILE)
    try:
        offset = os.path.getsize(SERVER_LOG_FILE)
    except OSError:
        offset = 0
    if local_python:
        cmd = [local_python, "-m", "mlx_lm.server"]
    else:
        cmd = ["uvx"]
        if offline:
            cmd.append("--offline")
        cmd.extend(["--from", MLX_LM_SPEC, "mlx_lm.server"])
    cmd.extend([
        "--model", target_model,
        "--host", "127.0.0.1",
        "--port", str(BACKEND_PORT),
        "--decode-concurrency", "1",
        "--prompt-concurrency", "1",
        "--prompt-cache-size", "1",
        "--prompt-cache-bytes", str(KV_CACHE_BYTES),
    ])
    env = os.environ.copy()
    if offline:
        env["UV_OFFLINE"] = "1"
    else:
        env.pop("UV_OFFLINE", None)
    if FULL_OFFLINE:
        env["HF_HUB_OFFLINE"] = "1"
        env["TRANSFORMERS_OFFLINE"] = "1"
    with open(SERVER_LOG_FILE, "ab") as logf:
        p = subprocess.Popen(
            cmd,
            stdout=logf,
            stderr=subprocess.STDOUT,
            env=env,
            start_new_session=True,
        )
    return p, offset


def ensure_backend(target_model: str) -> None:
    global proc, loaded_model, last_req
    with lock:
        if stop_event.is_set():
            raise RuntimeError("Proxy is shutting down")
        last_req = time.time()
        if proc is not None and proc.poll() is None and loaded_model != target_model:
            log_proxy(f"Switching model {loaded_model} -> {target_model}, stopping mlx_lm.server (pid={proc.pid})")
            kill_proc_group(proc, wait_timeout=5.0)
            proc = None
            loaded_model = None
        if proc is None or proc.poll() is not None:
            loaded_model = None
            local_python = _find_local_mlx_python()
            if local_python:
                attempts = (True,)
            else:
                attempts = (True,) if FULL_OFFLINE else (True, False)
            for offline in attempts:
                if local_python:
                    mode = "local-venv, full-offline" if FULL_OFFLINE else "local-venv"
                else:
                    mode = "full-offline" if FULL_OFFLINE else ("offline" if offline else "online (populating uv cache)")
                log_proxy(f"Starting mlx_lm.server ({target_model}, {mode}) on :{BACKEND_PORT}, logs -> {SERVER_LOG_FILE}")
                proc, log_offset = _spawn_mlx_server(target_model, offline=offline, local_python=local_python)
                ready = False
                exited_early = False
                max_ticks = 120 if (local_python or offline) else 600
                for _ in range(max_ticks):
                    if stop_event.is_set():
                        kill_proc_group(proc, wait_timeout=2.0)
                        proc = None
                        raise RuntimeError("Proxy is shutting down")
                    if proc.poll() is not None:
                        code = proc.returncode
                        proc = None
                        detail = _tail_server_log(log_offset)
                        if not local_python and offline and not FULL_OFFLINE and ("not found in the cache" in detail or "network was disabled" in detail):
                            log_proxy("mlx-lm missing from uv cache; retrying without --offline")
                            exited_early = True
                            break
                        log_proxy(f"mlx_lm.server exited early with code {code}; check {SERVER_LOG_FILE}")
                        suffix = f": {detail}" if detail else f" (see {SERVER_LOG_FILE})"
                        raise RuntimeError(f"mlx_lm.server exited with code {code}{suffix}")
                    if backend_ready():
                        log_proxy(f"mlx_lm.server ready (pid={proc.pid}, model={target_model})")
                        loaded_model = target_model
                        ready = True
                        break
                    time.sleep(0.5)
                if ready:
                    break
                if exited_early:
                    continue
                kill_proc_group(proc, wait_timeout=2.0)
                proc = None
                raise RuntimeError("Timed out waiting for mlx_lm.server to start")
        last_req = time.time()


def reaper() -> None:
    global proc, loaded_model
    while not stop_event.wait(10):
        with lock:
            if (
                active_requests == 0
                and proc
                and proc.poll() is None
                and (time.time() - last_req > IDLE_TIMEOUT)
            ):
                log_proxy(f"Idle timeout ({IDLE_TIMEOUT}s) reached, stopping mlx_lm.server (pid={proc.pid})")
                kill_proc_group(proc, wait_timeout=5.0)
                proc = None
                loaded_model = None


def unload_backend(reason: str = "Manual unload via Web GUI") -> tuple[bool, str]:
    global proc, loaded_model
    with lock:
        if active_requests > 0:
            return False, "Cannot unload while a request is active"
        if proc is None or proc.poll() is not None:
            proc = None
            loaded_model = None
            return True, "No model loaded"
        log_proxy(f"{reason}, stopping mlx_lm.server (pid={proc.pid})")
        kill_proc_group(proc, wait_timeout=5.0)
        proc = None
        loaded_model = None
        return True, "Model unloaded"


def get_status_payload(force_refresh: bool = False) -> dict:
    global proc, loaded_model
    with lock:
        if proc is not None and proc.poll() is not None:
            proc = None
            loaded_model = None
        running = proc is not None
        cur_model = loaded_model if running else None
        cur_active = active_requests
        idle_sec = round(max(0.0, time.time() - last_req), 1) if (running and last_req > 0) else 0.0
    models = [{"id": repo_id, "size_gb": round(size_gb, 2)} for repo_id, size_gb in list_local_models(force_refresh=force_refresh)]
    return {
        "backend_running": running,
        "loaded_model": cur_model,
        "pinned_model": PINNED_MODEL,
        "active_requests": cur_active,
        "idle_timeout": IDLE_TIMEOUT,
        "idle_seconds": idle_sec,
        "offline": FULL_OFFLINE,
        "requires_api_key": bool(API_KEY),
        "models": models,
    }


def read_log_tail(path: str, max_lines: int = 200) -> str:
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            chunk_size = min(size, 65536)
            f.seek(size - chunk_size)
            text = f.read().decode("utf-8", errors="replace")
        lines = text.splitlines()
        return "\n".join(lines[-max_lines:])
    except OSError:
        return ""


WEB_GUI_HTML = r"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Maakloei — Local MLX Chat</title>
  <style>
    :root {
      color-scheme: light dark;
      --bg: #ffffff;
      --bg-subtle: #f5f6f8;
      --bg-elevated: #ffffff;
      --border: #e2e5ea;
      --text: #16181d;
      --text-muted: #5c6370;
      --accent: #2563eb;
      --accent-hover: #1d4ed8;
      --accent-soft: rgba(37, 99, 235, 0.12);
      --danger: #dc2626;
      --ok: #16a34a;
      --warn: #d97706;
      --code-bg: #f1f3f6;
      --user-bg: #2563eb;
      --user-text: #ffffff;
      --assistant-bg: #f5f6f8;
      --radius: 12px;
      --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
      --font-mono: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #0f1115;
        --bg-subtle: #171a21;
        --bg-elevated: #1c2029;
        --border: #2a2f3a;
        --text: #e8ecf2;
        --text-muted: #9aa3b2;
        --accent: #3b82f6;
        --accent-hover: #60a5fa;
        --accent-soft: rgba(59, 130, 246, 0.16);
        --danger: #ef4444;
        --ok: #22c55e;
        --warn: #f59e0b;
        --code-bg: #11141a;
        --user-bg: #2563eb;
        --user-text: #ffffff;
        --assistant-bg: #171a21;
      }
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0;
      padding: 0;
      height: 100%;
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-sans);
      font-size: 15px;
      line-height: 1.5;
    }
    .app {
      display: flex;
      flex-direction: column;
      height: 100dvh;
      max-width: 1080px;
      margin: 0 auto;
    }
    header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      padding: 10px 16px;
      border-bottom: 1px solid var(--border);
      background: var(--bg);
    }
    .header-left {
      display: flex;
      align-items: center;
      gap: 10px;
      min-width: 0;
      flex: 0 1 auto;
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 8px;
      font-weight: 700;
      font-size: 16px;
      letter-spacing: -0.01em;
      white-space: nowrap;
    }
    .status-pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      padding: 4px 10px;
      border-radius: 999px;
      font-size: 12px;
      font-weight: 500;
      background: var(--bg-subtle);
      border: 1px solid var(--border);
      color: var(--text-muted);
      min-width: 0;
      max-width: 260px;
    }
    .status-pill #statusText {
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
    }
    .dot {
      width: 8px;
      height: 8px;
      border-radius: 50%;
      background: var(--text-muted);
      flex: 0 0 auto;
    }
    .dot.ok { background: var(--ok); }
    .dot.warn { background: var(--warn); }
    .dot.err { background: var(--danger); }
    .controls {
      display: flex;
      align-items: center;
      gap: 6px;
      min-width: 0;
      flex: 0 1 auto;
    }
    select, button, input, textarea {
      font: inherit;
      color: inherit;
    }
    select, input[type="text"], input[type="password"], input[type="number"] {
      background: var(--bg-subtle);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 5px 10px;
      font-size: 13px;
    }
    select {
      min-width: 140px;
      max-width: 240px;
      text-overflow: ellipsis;
    }
    button {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 6px;
      background: var(--bg-subtle);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 5px 10px;
      font-size: 13px;
      font-weight: 500;
      white-space: nowrap;
      cursor: pointer;
      transition: background 0.12s ease, border-color 0.12s ease, opacity 0.12s ease;
    }
    @media (max-width: 900px) {
      header {
        flex-wrap: wrap;
      }
      .header-left {
        width: 100%;
      }
      .status-pill {
        max-width: none;
      }
      .controls {
        width: 100%;
        flex-wrap: wrap;
      }
      .controls select {
        flex: 1 1 200px;
        max-width: none;
      }
    }
    button:hover:not(:disabled) {
      border-color: var(--accent);
      background: var(--accent-soft);
    }
    button:disabled {
      opacity: 0.5;
      cursor: not-allowed;
    }
    button.primary {
      background: var(--accent);
      border-color: var(--accent);
      color: #fff;
    }
    button.primary:hover:not(:disabled) {
      background: var(--accent-hover);
      border-color: var(--accent-hover);
    }
    button.danger {
      color: var(--danger);
    }
    .settings-panel {
      display: none;
      padding: 12px 16px;
      border-bottom: 1px solid var(--border);
      background: var(--bg-subtle);
      gap: 12px;
      flex-wrap: wrap;
    }
    .settings-panel.open {
      display: flex;
    }
    .logs-panel {
      display: none;
      flex-direction: column;
      border-bottom: 1px solid var(--border);
      background: var(--bg-subtle);
      padding: 10px 16px;
      gap: 8px;
    }
    .logs-panel.open {
      display: flex;
    }
    .logs-toolbar {
      display: flex;
      align-items: center;
      gap: 8px;
      font-size: 12px;
      color: var(--text-muted);
    }
    .logs-toolbar button.active {
      border-color: var(--accent);
      background: var(--accent-soft);
      color: var(--text);
    }
    .logs-pre {
      margin: 0;
      padding: 10px 12px;
      max-height: 220px;
      overflow: auto;
      background: var(--code-bg);
      border: 1px solid var(--border);
      border-radius: 8px;
      font-family: var(--font-mono);
      font-size: 12px;
      line-height: 1.4;
      white-space: pre-wrap;
      word-break: break-word;
    }
    details.thinking {
      margin-bottom: 8px;
      padding: 6px 10px;
      border: 1px solid var(--border);
      border-radius: 8px;
      background: var(--bg);
      font-size: 13px;
      color: var(--text-muted);
    }
    details.thinking summary {
      cursor: pointer;
      font-weight: 500;
      user-select: none;
    }
    details.thinking .thinking-body {
      margin-top: 6px;
      white-space: pre-wrap;
    }
    .field {
      display: flex;
      flex-direction: column;
      gap: 4px;
      font-size: 12px;
      color: var(--text-muted);
    }
    .field.grow {
      flex: 1 1 280px;
    }
    .field textarea {
      background: var(--bg);
      border: 1px solid var(--border);
      border-radius: 8px;
      padding: 6px 10px;
      font-size: 13px;
      resize: vertical;
      min-height: 36px;
    }
    .banner {
      display: none;
      padding: 8px 16px;
      font-size: 13px;
      background: rgba(220, 38, 38, 0.12);
      color: var(--danger);
      border-bottom: 1px solid rgba(220, 38, 38, 0.25);
    }
    .banner.show { display: block; }
    main {
      flex: 1;
      overflow-y: auto;
      padding: 20px 16px;
      display: flex;
      flex-direction: column;
      gap: 16px;
    }
    .empty-state {
      margin: auto;
      text-align: center;
      max-width: 440px;
      color: var(--text-muted);
    }
    .empty-state h2 {
      margin: 0 0 8px;
      color: var(--text);
      font-size: 20px;
    }
    .msg {
      display: flex;
      flex-direction: column;
      max-width: 85%;
      gap: 4px;
    }
    .msg.user {
      align-self: flex-end;
    }
    .msg.assistant {
      align-self: flex-start;
      max-width: 92%;
    }
    .msg-meta {
      display: flex;
      align-items: center;
      gap: 8px;
      font-size: 11px;
      color: var(--text-muted);
      padding: 0 4px;
    }
    .msg.user .msg-meta {
      justify-content: flex-end;
    }
    .msg-copy {
      padding: 1px 6px;
      font-size: 11px;
      border-radius: 6px;
    }
    .bubble {
      padding: 10px 14px;
      border-radius: var(--radius);
      word-wrap: break-word;
      overflow-wrap: anywhere;
    }
    .msg.user .bubble {
      background: var(--user-bg);
      color: var(--user-text);
      white-space: pre-wrap;
    }
    .msg.assistant .bubble {
      background: var(--assistant-bg);
      border: 1px solid var(--border);
    }
    .bubble p { margin: 0 0 10px; }
    .bubble p:last-child { margin-bottom: 0; }
    .bubble ul, .bubble ol { margin: 6px 0 10px 20px; padding: 0; }
    .bubble h1, .bubble h2, .bubble h3 { margin: 12px 0 6px; font-size: 1.08em; }
    .bubble code {
      font-family: var(--font-mono);
      font-size: 0.9em;
      background: var(--code-bg);
      padding: 1px 5px;
      border-radius: 5px;
    }
    .code-wrap {
      position: relative;
      margin: 8px 0;
      border: 1px solid var(--border);
      border-radius: 8px;
      overflow: hidden;
      background: var(--code-bg);
    }
    .code-head {
      display: flex;
      justify-content: space-between;
      align-items: center;
      padding: 4px 10px;
      font-size: 11px;
      color: var(--text-muted);
      border-bottom: 1px solid var(--border);
    }
    .code-head button {
      padding: 2px 8px;
      font-size: 11px;
    }
    .code-wrap pre {
      margin: 0;
      padding: 10px 12px;
      overflow-x: auto;
      font-family: var(--font-mono);
      font-size: 13px;
      line-height: 1.45;
    }
    .code-wrap pre code {
      background: transparent;
      padding: 0;
    }
    footer {
      padding: 12px 16px 16px;
      border-top: 1px solid var(--border);
      background: var(--bg);
    }
    .composer {
      display: flex;
      gap: 8px;
      align-items: flex-end;
      background: var(--bg-subtle);
      border: 1px solid var(--border);
      border-radius: var(--radius);
      padding: 8px;
    }
    .composer:focus-within {
      border-color: var(--accent);
    }
    .composer textarea {
      flex: 1;
      border: none;
      background: transparent;
      resize: none;
      outline: none;
      min-height: 24px;
      max-height: 200px;
      padding: 4px 6px;
      line-height: 1.45;
    }
    .composer-hint {
      font-size: 11px;
      color: var(--text-muted);
      margin-top: 6px;
      display: flex;
      justify-content: space-between;
    }
  </style>
</head>
<body>
  <div class="app">
    <header>
      <div class="header-left">
        <div class="brand">Maakloei</div>
        <div class="status-pill" id="statusPill" title="MLX backend status">
          <span class="dot" id="statusDot"></span>
          <span id="statusText">Checking…</span>
        </div>
      </div>
      <div class="controls">
        <select id="modelSelect" aria-label="Select model"></select>
        <button id="refreshBtn" type="button" title="Refresh models & status">Refresh</button>
        <button id="unloadBtn" type="button" title="Unload model from memory">Unload</button>
        <button id="logsBtn" type="button" title="Show server & proxy logs">Logs</button>
        <button id="settingsBtn" type="button">Settings</button>
        <button id="clearBtn" type="button" class="danger">New Chat</button>
      </div>
    </header>

    <section class="settings-panel" id="settingsPanel" aria-label="Chat settings">
      <label class="field grow">
        System Prompt
        <textarea id="systemPrompt" rows="1" placeholder="You are a helpful local coding assistant."></textarea>
      </label>
      <label class="field">
        Temperature
        <input id="temperature" type="number" min="0" max="2" step="0.1" value="0.7" style="width:90px" />
      </label>
      <label class="field">
        Max Tokens
        <input id="maxTokens" type="number" min="64" max="32768" step="64" value="2048" style="width:110px" />
      </label>
      <label class="field" id="apiKeyField">
        API Key (optional)
        <input id="apiKey" type="password" placeholder="Bearer token" style="width:170px" />
      </label>
    </section>

    <section class="logs-panel" id="logsPanel" aria-label="Server logs">
      <div class="logs-toolbar">
        <button id="tabServerLog" type="button" class="active">mlx-server.log</button>
        <button id="tabProxyLog" type="button">mlx-proxy.log</button>
        <button id="refreshLogsBtn" type="button">Refresh</button>
        <button id="copyLogsBtn" type="button">Copy</button>
        <span id="logsPath" style="margin-left:auto"></span>
      </div>
      <pre class="logs-pre" id="logsPre">Loading logs…</pre>
    </section>

    <div class="banner" id="errorBanner" role="alert"></div>

    <main id="chatLog" aria-live="polite"></main>

    <footer>
      <form class="composer" id="chatForm">
        <textarea id="promptInput" rows="1" placeholder="Ask anything… (Enter to send, Shift+Enter for newline)"></textarea>
        <button id="stopBtn" type="button" class="danger" style="display:none">Stop</button>
        <button id="sendBtn" type="submit" class="primary">Send</button>
      </form>
      <div class="composer-hint">
        <span>100% local MLX proxy &amp; Web GUI</span>
        <span id="timingInfo"></span>
      </div>
    </footer>
  </div>

  <script>
    const STORAGE_KEY = "maakloei_web_state_v1";
    const SESSION_API_KEY = "maakloei_web_apikey_v1";
    const MAX_STORED_MESSAGES = 100;
    const els = {
      statusDot: document.getElementById("statusDot"),
      statusText: document.getElementById("statusText"),
      modelSelect: document.getElementById("modelSelect"),
      refreshBtn: document.getElementById("refreshBtn"),
      unloadBtn: document.getElementById("unloadBtn"),
      logsBtn: document.getElementById("logsBtn"),
      logsPanel: document.getElementById("logsPanel"),
      tabServerLog: document.getElementById("tabServerLog"),
      tabProxyLog: document.getElementById("tabProxyLog"),
      refreshLogsBtn: document.getElementById("refreshLogsBtn"),
      copyLogsBtn: document.getElementById("copyLogsBtn"),
      logsPath: document.getElementById("logsPath"),
      logsPre: document.getElementById("logsPre"),
      settingsBtn: document.getElementById("settingsBtn"),
      settingsPanel: document.getElementById("settingsPanel"),
      clearBtn: document.getElementById("clearBtn"),
      systemPrompt: document.getElementById("systemPrompt"),
      temperature: document.getElementById("temperature"),
      maxTokens: document.getElementById("maxTokens"),
      apiKey: document.getElementById("apiKey"),
      errorBanner: document.getElementById("errorBanner"),
      chatLog: document.getElementById("chatLog"),
      chatForm: document.getElementById("chatForm"),
      promptInput: document.getElementById("promptInput"),
      sendBtn: document.getElementById("sendBtn"),
      stopBtn: document.getElementById("stopBtn"),
      timingInfo: document.getElementById("timingInfo"),
    };

    let state = {
      messages: [],
      model: "",
      systemPrompt: "You are a helpful, concise local coding assistant.",
      temperature: 0.7,
      maxTokens: 2048,
      apiKey: "",
    };
    let abortCtrl = null;
    let isGenerating = false;
    let activeLogTab = "server";
    let lastLogsData = { server: "", proxy: "", server_path: "", proxy_path: "" };

    function loadState() {
      let migratedApiKey = false;
      try {
        const raw = localStorage.getItem(STORAGE_KEY);
        if (raw) {
          const parsed = JSON.parse(raw);
          if (parsed && typeof parsed === "object") {
            if (parsed.apiKey && !sessionStorage.getItem(SESSION_API_KEY)) {
              sessionStorage.setItem(SESSION_API_KEY, String(parsed.apiKey));
              migratedApiKey = true;
            }
            delete parsed.apiKey;
            Object.assign(state, parsed);
          }
        }
      } catch {}
      try {
        state.apiKey = sessionStorage.getItem(SESSION_API_KEY) || "";
      } catch {}
      if (migratedApiKey) saveState();
      els.systemPrompt.value = state.systemPrompt || "";
      els.temperature.value = String(state.temperature ?? 0.7);
      els.maxTokens.value = String(state.maxTokens ?? 2048);
      els.apiKey.value = state.apiKey || "";
    }

    function saveState() {
      try {
        if (state.apiKey) sessionStorage.setItem(SESSION_API_KEY, state.apiKey);
        else sessionStorage.removeItem(SESSION_API_KEY);
      } catch {}
      let msgs = Array.isArray(state.messages) ? state.messages.slice(-MAX_STORED_MESSAGES) : [];
      while (true) {
        try {
          const persisted = {
            messages: msgs,
            model: state.model,
            systemPrompt: state.systemPrompt,
            temperature: state.temperature,
            maxTokens: state.maxTokens,
          };
          localStorage.setItem(STORAGE_KEY, JSON.stringify(persisted));
          break;
        } catch {
          if (msgs.length <= 1) break;
          msgs = msgs.slice(Math.ceil(msgs.length / 2));
        }
      }
    }

    function isNearBottom(el, threshold = 64) {
      return el.scrollHeight - el.scrollTop - el.clientHeight <= threshold;
    }

    function showError(msg) {
      if (!msg) {
        els.errorBanner.textContent = "";
        els.errorBanner.classList.remove("show");
        return;
      }
      els.errorBanner.textContent = msg;
      els.errorBanner.classList.add("show");
    }

    function authHeaders() {
      const h = { "Content-Type": "application/json" };
      if (state.apiKey && state.apiKey.trim()) {
        h["Authorization"] = "Bearer " + state.apiKey.trim();
      }
      return h;
    }

    function escapeHtml(str) {
      return str
        .replace(/&/g, "&amp;")
        .replace(/</g, "&lt;")
        .replace(/>/g, "&gt;")
        .replace(/"/g, "&quot;")
        .replace(/'/g, "&#39;");
    }

    function renderMarkdown(text) {
      const codeBlocks = [];
      let safe = escapeHtml(String(text || "").replace(/\u0000/g, ""));
      safe = safe.replace(/```([a-zA-Z0-9_-]*)\n([\s\S]*?)```/g, (_, lang, code) => {
        const idx = codeBlocks.length;
        codeBlocks.push({ lang: lang || "code", code });
        return `\n\n\u0000CODEBLOCK_${idx}\u0000\n\n`;
      });

      safe = safe.replace(/`([^`\n]+)`/g, "<code>$1</code>");
      safe = safe.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
      safe = safe.replace(/(^|\n)### ([^\n]+)/g, "$1<h3>$2</h3>");
      safe = safe.replace(/(^|\n)## ([^\n]+)/g, "$1<h2>$2</h2>");
      safe = safe.replace(/(^|\n)# ([^\n]+)/g, "$1<h1>$2</h1>");

      const paragraphs = safe.split(/\n{2,}/).map((b) => b.trim()).filter(Boolean).map((block) => {
        if (block.startsWith("\u0000CODEBLOCK_") || /^<h[1-3]>/.test(block)) {
          return block;
        }
        return "<p>" + block.replace(/\n/g, "<br />") + "</p>";
      });
      let html = paragraphs.join("");

      html = html.replace(/\u0000CODEBLOCK_(\d+)\u0000/g, (match, idx) => {
        const b = codeBlocks[Number(idx)];
        if (!b) return match;
        return (
          `<div class="code-wrap">` +
            `<div class="code-head"><span>${b.lang}</span><button type="button" data-copy-idx="${idx}">Copy</button></div>` +
            `<pre><code>${b.code}</code></pre>` +
          `</div>`
        );
      });
      return html;
    }

    function renderMessages() {
      els.chatLog.innerHTML = "";
      if (!state.messages.length) {
        const div = document.createElement("div");
        div.className = "empty-state";
        div.innerHTML = "<h2>Ready to chat locally</h2><p>Select a local MLX model above and send a message. The backend starts on demand and unloads automatically when idle.</p>";
        els.chatLog.appendChild(div);
        return;
      }
      for (const m of state.messages) {
        appendMessageNode(m.role, m.content, m.meta || "", m.reasoning || "");
      }
      els.chatLog.scrollTop = els.chatLog.scrollHeight;
    }

    function appendMessageNode(role, content, meta = "", reasoning = "") {
      const empty = els.chatLog.querySelector(".empty-state");
      if (empty) empty.remove();

      const wrap = document.createElement("div");
      wrap.className = "msg " + role;

      const metaEl = document.createElement("div");
      metaEl.className = "msg-meta";
      const metaLabel = document.createElement("span");
      metaLabel.textContent = meta || (role === "user" ? "You" : (state.model || "Assistant"));
      const copyBtn = document.createElement("button");
      copyBtn.type = "button";
      copyBtn.className = "msg-copy";
      copyBtn.textContent = "Copy";
      copyBtn.dataset.copyMsg = "1";
      metaEl.appendChild(metaLabel);
      metaEl.appendChild(copyBtn);

      const bubble = document.createElement("div");
      bubble.className = "bubble";
      if (role === "user") {
        bubble.textContent = content;
      } else {
        updateAssistantBubble(bubble, content, reasoning);
      }

      wrap.appendChild(metaEl);
      wrap.appendChild(bubble);
      els.chatLog.appendChild(wrap);
      els.chatLog.scrollTop = els.chatLog.scrollHeight;
      return bubble;
    }

    function updateAssistantBubble(bubble, content, reasoning) {
      let thinkingSlot = bubble.querySelector(":scope > .thinking-slot");
      let answerSlot = bubble.querySelector(":scope > .answer-slot");
      if (!thinkingSlot || !answerSlot) {
        bubble.textContent = "";
        thinkingSlot = document.createElement("div");
        thinkingSlot.className = "thinking-slot";
        answerSlot = document.createElement("div");
        answerSlot.className = "answer-slot";
        bubble.appendChild(thinkingSlot);
        bubble.appendChild(answerSlot);
      }

      const trimmedReasoning = (reasoning || "").trim();
      if (trimmedReasoning) {
        let details = thinkingSlot.querySelector("details.thinking");
        if (!details) {
          details = document.createElement("details");
          details.className = "thinking";
          const summary = document.createElement("summary");
          summary.textContent = "Thinking";
          const body = document.createElement("div");
          body.className = "thinking-body";
          details.appendChild(summary);
          details.appendChild(body);
          thinkingSlot.appendChild(details);
        }
        const bodyEl = details.querySelector(".thinking-body");
        if (bodyEl) bodyEl.textContent = trimmedReasoning;
      } else if (thinkingSlot.firstChild) {
        thinkingSlot.textContent = "";
      }

      if (content) {
        answerSlot.innerHTML = renderMarkdown(content);
      } else if (!trimmedReasoning) {
        answerSlot.textContent = "…";
      } else {
        answerSlot.textContent = "";
      }
    }

    async function refreshLogs() {
      if (!els.logsPanel.classList.contains("open")) return;
      try {
        const res = await fetch("/api/logs", { headers: authHeaders() });
        if (!res.ok) {
          els.logsPre.textContent = `Failed to load logs (HTTP ${res.status})`;
          return;
        }
        lastLogsData = await res.json();
        renderActiveLog();
      } catch (err) {
        els.logsPre.textContent = `Failed to load logs: ${err}`;
      }
    }

    function renderActiveLog() {
      const text = activeLogTab === "server" ? lastLogsData.server : lastLogsData.proxy;
      const path = activeLogTab === "server" ? lastLogsData.server_path : lastLogsData.proxy_path;
      els.logsPath.textContent = path || "";
      els.logsPre.textContent = text || "(empty)";
      els.logsPre.scrollTop = els.logsPre.scrollHeight;
    }

    els.chatLog.addEventListener("click", (e) => {
      const codeBtn = e.target.closest("button[data-copy-idx]");
      if (codeBtn) {
        const pre = codeBtn.closest(".code-wrap")?.querySelector("pre");
        if (!pre) return;
        navigator.clipboard?.writeText(pre.textContent || "").then(() => {
          const prev = codeBtn.textContent;
          codeBtn.textContent = "Copied";
          setTimeout(() => { codeBtn.textContent = prev; }, 1200);
        });
        return;
      }
      const msgBtn = e.target.closest("button[data-copy-msg]");
      if (msgBtn) {
        const bubble = msgBtn.closest(".msg")?.querySelector(".bubble");
        if (!bubble) return;
        navigator.clipboard?.writeText(bubble.innerText || bubble.textContent || "").then(() => {
          const prev = msgBtn.textContent;
          msgBtn.textContent = "Copied";
          setTimeout(() => { msgBtn.textContent = prev; }, 1200);
        });
      }
    });

    async function refreshStatus(forceRefresh = false) {
      try {
        const url = forceRefresh ? "/api/status?refresh=1" : "/api/status";
        const res = await fetch(url, { headers: authHeaders() });
        if (res.status === 401) {
          els.statusDot.className = "dot err";
          els.statusText.textContent = "API key required";
          els.settingsPanel.classList.add("open");
          showError("This proxy requires an API key. Enter it in Settings.");
          return;
        }
        if (!res.ok) throw new Error("HTTP " + res.status);
        const data = await res.json();
        showError("");

        if (data.active_requests > 0) {
          els.statusDot.className = "dot warn";
          els.statusText.textContent = "Generating…";
        } else if (data.backend_running && data.loaded_model) {
          els.statusDot.className = "dot ok";
          const shortName = data.loaded_model.split("/").pop();
          const left = Math.max(0, Math.round(data.idle_timeout - data.idle_seconds));
          els.statusText.textContent = `Loaded: ${shortName} (${left}s idle left)`;
        } else {
          els.statusDot.className = "dot";
          els.statusText.textContent = "Idle (unloaded)";
        }

        els.unloadBtn.disabled = !data.backend_running || data.active_requests > 0;

        const models = data.pinned_model
          ? [{ id: data.pinned_model, size_gb: null }]
          : (data.models || []);
        const prev = state.model || els.modelSelect.value;
        els.modelSelect.innerHTML = "";
        if (!models.length) {
          const opt = document.createElement("option");
          opt.value = "";
          opt.textContent = "No local models found";
          els.modelSelect.appendChild(opt);
        } else {
          for (const m of models) {
            const opt = document.createElement("option");
            opt.value = m.id;
            opt.textContent = m.size_gb != null ? `${m.id} (${m.size_gb} GB)` : m.id;
            els.modelSelect.appendChild(opt);
          }
          const validPrev = models.some((m) => m.id === prev);
          state.model = validPrev ? prev : (data.loaded_model || models[0].id);
          els.modelSelect.value = state.model;
          saveState();
        }
      } catch (err) {
        els.statusDot.className = "dot err";
        els.statusText.textContent = "Proxy unreachable";
      }
    }

    async function sendMessage(text) {
      if (!text.trim() || isGenerating) return;
      if (!state.model) {
        showError("No model selected. Download a local Hugging Face MLX model first.");
        return;
      }
      showError("");
      isGenerating = true;
      els.sendBtn.disabled = true;
      els.stopBtn.style.display = "inline-flex";
      els.timingInfo.textContent = "Starting / generating…";

      state.messages.push({ role: "user", content: text });
      saveState();
      appendMessageNode("user", text);

      const assistantMsg = { role: "assistant", content: "", reasoning: "", meta: state.model };
      state.messages.push(assistantMsg);
      const bubble = appendMessageNode("assistant", "…", state.model);

      const apiMessages = [];
      if (state.systemPrompt && state.systemPrompt.trim()) {
        apiMessages.push({ role: "system", content: state.systemPrompt.trim() });
      }
      for (const m of state.messages.slice(0, -1)) {
        if (m.isError) continue;
        if (!m.content || !m.content.trim()) continue;
        if (m.role === "assistant" && (m.content.startsWith("Error:") || m.content === "…")) continue;
        apiMessages.push({ role: m.role, content: m.content });
      }

      abortCtrl = new AbortController();
      const t0 = performance.now();

      try {
        const res = await fetch("/v1/chat/completions", {
          method: "POST",
          headers: authHeaders(),
          signal: abortCtrl.signal,
          body: JSON.stringify({
            model: state.model,
            messages: apiMessages,
            temperature: Number(state.temperature) || 0.7,
            max_tokens: Number(state.maxTokens) || 2048,
            stream: true,
          }),
        });

        if (!res.ok) {
          let detail = `HTTP ${res.status}`;
          try {
            const errJson = await res.json();
            detail = errJson.error?.message || detail;
          } catch {}
          throw new Error(detail);
        }

        const ctype = (res.headers.get("content-type") || "").toLowerCase();
        if (ctype.includes("text/event-stream") && res.body) {
          const reader = res.body.getReader();
          const decoder = new TextDecoder();
          let buffer = "";
          let rafId = 0;
          const flushRender = () => {
            rafId = 0;
            const stickToBottom = isNearBottom(els.chatLog);
            updateAssistantBubble(bubble, assistantMsg.content, assistantMsg.reasoning);
            if (stickToBottom) {
              els.chatLog.scrollTop = els.chatLog.scrollHeight;
            }
          };
          while (true) {
            const { value, done } = await reader.read();
            if (done) break;
            buffer += decoder.decode(value, { stream: true });
            const lines = buffer.split("\n");
            buffer = lines.pop() || "";
            let dirty = false;
            for (const rawLine of lines) {
              const line = rawLine.trim();
              if (!line.startsWith("data:")) continue;
              const payload = line.slice(5).trim();
              if (!payload || payload === "[DONE]") continue;
              try {
                const chunk = JSON.parse(payload);
                const choice = chunk.choices?.[0];
                const deltaContent = choice?.delta?.content ?? choice?.text ?? "";
                const deltaReasoning = choice?.delta?.reasoning_content ?? choice?.delta?.reasoning ?? "";
                if (deltaContent || deltaReasoning) {
                  if (deltaContent) assistantMsg.content += deltaContent;
                  if (deltaReasoning) assistantMsg.reasoning += deltaReasoning;
                  dirty = true;
                }
              } catch {}
            }
            if (dirty && !rafId) {
              rafId = requestAnimationFrame(flushRender);
            }
          }
          if (rafId) cancelAnimationFrame(rafId);
          flushRender();
        } else {
          const data = await res.json();
          const msgObj = data.choices?.[0]?.message || {};
          assistantMsg.content = msgObj.content || "";
          assistantMsg.reasoning = msgObj.reasoning_content || msgObj.reasoning || "";
          updateAssistantBubble(bubble, assistantMsg.content, assistantMsg.reasoning);
        }

        if (!assistantMsg.content && !assistantMsg.reasoning) {
          assistantMsg.isError = true;
          assistantMsg.content = "_(empty response — check Logs)_";
          updateAssistantBubble(bubble, assistantMsg.content, "");
        }

        const sec = ((performance.now() - t0) / 1000).toFixed(1);
        els.timingInfo.textContent = `Done in ${sec}s`;
      } catch (err) {
        if (err.name === "AbortError") {
          els.timingInfo.textContent = "Stopped";
          if (!assistantMsg.content) {
            assistantMsg.isError = true;
            assistantMsg.content = "_(stopped)_";
          }
        } else {
          showError(err.message || String(err));
          els.timingInfo.textContent = "Error";
          if (!assistantMsg.content) {
            assistantMsg.isError = true;
            assistantMsg.content = `Error: ${err.message || err}`;
          }
        }
        updateAssistantBubble(bubble, assistantMsg.content, assistantMsg.reasoning);
      } finally {
        isGenerating = false;
        abortCtrl = null;
        els.sendBtn.disabled = false;
        els.stopBtn.style.display = "none";
        saveState();
        refreshStatus();
      }
    }

    function autoResize() {
      els.promptInput.style.height = "auto";
      els.promptInput.style.height = Math.min(els.promptInput.scrollHeight, 200) + "px";
    }

    els.promptInput.addEventListener("input", autoResize);
    els.promptInput.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        els.chatForm.requestSubmit();
      }
    });

    els.chatForm.addEventListener("submit", (e) => {
      e.preventDefault();
      const text = els.promptInput.value;
      if (!text.trim()) return;
      els.promptInput.value = "";
      autoResize();
      sendMessage(text);
    });

    els.stopBtn.addEventListener("click", () => {
      if (abortCtrl) abortCtrl.abort();
    });

    els.modelSelect.addEventListener("change", () => {
      state.model = els.modelSelect.value;
      saveState();
    });

    els.refreshBtn.addEventListener("click", () => refreshStatus(true));

    els.unloadBtn.addEventListener("click", async () => {
      try {
        const res = await fetch("/api/unload", { method: "POST", headers: authHeaders() });
        const data = await res.json();
        if (!res.ok) showError(data.error || "Unload failed");
        else showError("");
      } catch (err) {
        showError(String(err));
      } finally {
        refreshStatus();
      }
    });

    els.logsBtn.addEventListener("click", () => {
      els.logsPanel.classList.toggle("open");
      if (els.logsPanel.classList.contains("open")) refreshLogs();
    });

    els.tabServerLog.addEventListener("click", () => {
      activeLogTab = "server";
      els.tabServerLog.classList.add("active");
      els.tabProxyLog.classList.remove("active");
      renderActiveLog();
    });

    els.tabProxyLog.addEventListener("click", () => {
      activeLogTab = "proxy";
      els.tabProxyLog.classList.add("active");
      els.tabServerLog.classList.remove("active");
      renderActiveLog();
    });

    els.refreshLogsBtn.addEventListener("click", refreshLogs);

    els.copyLogsBtn.addEventListener("click", () => {
      navigator.clipboard?.writeText(els.logsPre.textContent || "").then(() => {
        const prev = els.copyLogsBtn.textContent;
        els.copyLogsBtn.textContent = "Copied";
        setTimeout(() => { els.copyLogsBtn.textContent = prev; }, 1200);
      });
    });

    els.settingsBtn.addEventListener("click", () => {
      els.settingsPanel.classList.toggle("open");
    });

    els.clearBtn.addEventListener("click", () => {
      if (isGenerating && abortCtrl) abortCtrl.abort();
      state.messages = [];
      saveState();
      renderMessages();
      els.timingInfo.textContent = "";
    });

    for (const [el, key] of [
      [els.systemPrompt, "systemPrompt"],
      [els.temperature, "temperature"],
      [els.maxTokens, "maxTokens"],
      [els.apiKey, "apiKey"],
    ]) {
      el.addEventListener("change", () => {
        state[key] = el.value;
        saveState();
        if (key === "apiKey") refreshStatus();
      });
    }

    loadState();
    renderMessages();
    refreshStatus();
    setInterval(() => {
      refreshStatus();
      refreshLogs();
    }, 5000);
  </script>
</body>
</html>
"""


class Proxy(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args) -> None:
        pass

    def _log_client_info(self, tag: str = "REQ") -> None:
        client = f"{self.client_address[0]}:{self.client_address[1]}" if self.client_address else "-"
        ua = self.headers.get("User-Agent", "-") if self.headers else "-"
        origin = self.headers.get("Origin", "-") if self.headers else "-"
        referer = self.headers.get("Referer", "-") if self.headers else "-"
        xff = self.headers.get("X-Forwarded-For", "-") if self.headers else "-"
        host = self.headers.get("Host", "-") if self.headers else "-"
        auth_raw = self.headers.get("Authorization", "") if self.headers else ""
        auth_info = auth_raw.split(" ", 1)[0] if auth_raw else "-"
        log_proxy(
            f"{tag} {self.command} {self.path} from {client} | "
            f"ua={ua!r} host={host!r} origin={origin!r} referer={referer!r} xff={xff!r} auth={auth_info}"
        )

    def _send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_html(self, status: int, html: str) -> None:
        data = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _check_auth(self) -> bool:
        if API_KEY and self.command != "OPTIONS":
            auth = self.headers.get("Authorization", "")
            if not hmac.compare_digest(auth, f"Bearer {API_KEY}"):
                self.send_error(401, "Unauthorized")
                return False
        return True

    def _handle_list_models(self) -> None:
        if PINNED_MODEL:
            ids = [PINNED_MODEL]
        else:
            ids = [repo_id for repo_id, _ in list_local_models()]
        self._send_json(
            200,
            {
                "object": "list",
                "data": [
                    {"id": model_id, "object": "model", "created": 0, "owned_by": "local"}
                    for model_id in ids
                ],
            },
        )

    def _read_request_body(self) -> tuple[bytes | None, bool]:
        transfer_enc = self.headers.get("Transfer-Encoding", "").lower()
        if "chunked" in transfer_enc:
            chunks: list[bytes] = []
            total = 0
            try:
                while True:
                    line = self.rfile.readline(65536)
                    if not line:
                        break
                    size_str = line.split(b";", 1)[0].strip()
                    if not size_str:
                        continue
                    chunk_len = int(size_str, 16)
                    if chunk_len < 0:
                        self.send_error(400, "Invalid chunk size")
                        return None, False
                    if chunk_len == 0:
                        while True:
                            trailer = self.rfile.readline(65536)
                            if not trailer or trailer in (b"\r\n", b"\n"):
                                break
                        break
                    total += chunk_len
                    if total > MAX_BODY_BYTES:
                        msg = f"Context too large ({total} bytes > {MAX_BODY_BYTES}). Run /compact or start a new session."
                        log_proxy(f"Rejected {self.command} {self.path}: {msg}")
                        self.send_error(413, msg)
                        return None, False
                    chunks.append(self.rfile.read(chunk_len))
                    self.rfile.read(2)
            except ValueError:
                self.send_error(400, "Invalid chunked encoding")
                return None, False
            return b"".join(chunks), True

        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            return None, True
        raw_len_stripped = raw_len.strip()
        if not raw_len_stripped.isdigit():
            self.send_error(400, "Invalid Content-Length")
            return None, False
        length = int(raw_len_stripped)
        if length > MAX_BODY_BYTES:
            msg = f"Context too large ({length} bytes > {MAX_BODY_BYTES}). Run /compact or start a new session."
            log_proxy(f"Rejected {self.command} {self.path}: {msg}")
            self.send_error(413, msg)
            return None, False
        return (self.rfile.read(length) if length else b""), True

    def handle_req(self) -> None:
        global last_req, active_requests
        path_only, _, query_str = self.path.partition("?")

        if ENABLE_GUI and self.command == "GET" and path_only in ("/", "/index.html"):
            self._send_html(200, WEB_GUI_HTML)
            return

        if ENABLE_GUI and path_only == "/api/status" and self.command == "GET":
            if not self._check_auth():
                return
            force_refresh = "refresh=1" in query_str
            self._send_json(200, get_status_payload(force_refresh=force_refresh))
            return

        if ENABLE_GUI and path_only == "/api/unload" and self.command == "POST":
            if not self._check_auth():
                return
            ok, msg = unload_backend()
            self._send_json(200 if ok else 409, {"ok": ok, "message": msg, "error": None if ok else msg})
            return

        if ENABLE_GUI and path_only == "/api/logs" and self.command == "GET":
            if not self._check_auth():
                return
            self._send_json(
                200,
                {
                    "server": read_log_tail(SERVER_LOG_FILE),
                    "proxy": read_log_tail(PROXY_LOG_FILE),
                    "server_path": SERVER_LOG_FILE,
                    "proxy_path": PROXY_LOG_FILE,
                },
            )
            return

        if not self.path.startswith("/v1/"):
            self._log_client_info("404")
            self.send_error(404, "Not Found")
            return
        if not self._check_auth():
            return

        if self.command == "GET" and path_only == "/v1/models":
            self._handle_list_models()
            return

        body, ok = self._read_request_body()
        if not ok:
            return

        drop_headers = {"host", "content-length", "transfer-encoding"}
        if API_KEY:
            drop_headers.add("authorization")
        headers = {k: v for k, v in self.headers.items() if k.lower() not in drop_headers}

        target_model: str | None = PINNED_MODEL
        if body and "application/json" in self.headers.get("Content-Type", "").lower():
            try:
                payload = json.loads(body)
                if isinstance(payload, dict):
                    if PINNED_MODEL and "model" in payload:
                        payload["model"] = PINNED_MODEL
                        body = json.dumps(payload).encode("utf-8")
                    elif not PINNED_MODEL and isinstance(payload.get("model"), str) and payload["model"].strip():
                        target_model = payload["model"].strip()
            except Exception:
                pass
        if body is not None:
            headers["Content-Length"] = str(len(body))

        if not target_model:
            with lock:
                target_model = loaded_model
        if not target_model:
            self.send_error(400, "No model specified in request")
            return
        if not _is_valid_model_spec(target_model):
            self.send_error(400, "Invalid model identifier")
            return

        req = urllib.request.Request(
            f"http://127.0.0.1:{BACKEND_PORT}{self.path}",
            data=body,
            method=self.command,
            headers=headers,
        )
        t0 = time.time()
        with infer_sem:
            waited = time.time() - t0
            if waited > 0.2:
                log_proxy(f"Queued {self.command} {self.path} waited {waited:.1f}s")
            with lock:
                active_requests += 1
            headers_sent = False
            try:
                ensure_backend(target_model)
                try:
                    with urllib.request.urlopen(req, timeout=600) as resp:
                        headers_sent = True
                        self._forward_response(resp.status, resp.getheaders(), resp)
                except urllib.error.HTTPError as e:
                    try:
                        headers_sent = True
                        self._forward_response(e.code, e.headers.items(), e)
                    finally:
                        e.close()
            except (BrokenPipeError, ConnectionResetError):
                log_proxy(f"Client disconnected during {self.command} {self.path}")
            except Exception as e:
                log_proxy(f"Backend error on {self.command} {self.path}: {e}")
                if not headers_sent:
                    self._send_json(502, {"error": {"message": str(e), "type": "backend_error"}})
            finally:
                with lock:
                    active_requests -= 1
                    last_req = time.time()

    def _forward_response(self, status: int, headers, stream) -> None:
        global last_req
        self.send_response(status)
        for k, v in headers:
            if k.lower() not in ("transfer-encoding", "connection"):
                self.send_header(k, v)
        self.end_headers()
        read_fn = getattr(stream, "read1", stream.read)
        while chunk := read_fn(4096):
            self.wfile.write(chunk)
            self.wfile.flush()
            last_req = time.time()

    do_GET = do_POST = do_OPTIONS = handle_req


if __name__ == "__main__":
    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, stop)
    atexit.register(cleanup)

    parser = argparse.ArgumentParser(description="Lazy MLX proxy with inference queue and built-in Web GUI")
    parser.add_argument("--model", help="Pin a specific Hugging Face model ID (otherwise chosen per request)")
    parser.add_argument("--interactive", action="store_true", help="Interactively pick/download a pinned model at startup")
    parser.add_argument("--host", default=LISTEN_HOST, help="Bind host (use 0.0.0.0 for Docker access)")
    parser.add_argument("--port", type=int, default=LISTEN_PORT, help=f"Listen port (default: {LISTEN_PORT})")
    parser.add_argument("--api-key", default=None, help="Optional Bearer token required on /v1/* and /api/* requests")
    parser.add_argument("--offline", action="store_true", help="Strict offline mode: never contact PyPI or Hugging Face Hub")
    parser.add_argument("--no-gui", action="store_true", help="Disable the built-in Web GUI at /")
    parser.add_argument("--open", action="store_true", help="Open the Web GUI in the default browser on startup")
    args = parser.parse_args()

    LISTEN_HOST = args.host
    LISTEN_PORT = args.port
    API_KEY = args.api_key
    FULL_OFFLINE = args.offline
    ENABLE_GUI = not args.no_gui
    try:
        if args.model:
            PINNED_MODEL = args.model
            save_last_model(PINNED_MODEL)
        elif args.interactive:
            PINNED_MODEL = select_model_interactive()
            save_last_model(PINNED_MODEL)

        http_server = http.server.ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Proxy)
        http_server.daemon_threads = True
        mode_desc = f"pinned={PINNED_MODEL}" if PINNED_MODEL else "dynamic (choose in client via /v1/models)"
        gui_url = f"http://{'127.0.0.1' if LISTEN_HOST == '0.0.0.0' else LISTEN_HOST}:{LISTEN_PORT}/"
        gui_desc = f", Web GUI -> {gui_url}" if ENABLE_GUI else ", Web GUI disabled"
        log_proxy(f"MLX proxy listening on http://{LISTEN_HOST}:{LISTEN_PORT} -> :{BACKEND_PORT} ({mode_desc}{gui_desc})")
        threading.Thread(target=reaper, daemon=True).start()
        if ENABLE_GUI and args.open:
            threading.Timer(0.4, lambda: webbrowser.open(gui_url)).start()
        http_server.serve_forever()
    except (KeyboardInterrupt, EOFError, SystemExit):
        pass
    finally:
        if http_server is not None:
            http_server.server_close()
        cleanup()
