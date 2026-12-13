#!/usr/bin/env python3
import argparse
import atexit
import hmac
import http.server
import json
import os
import pathlib
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

LISTEN_PORT = 8080
BACKEND_PORT = 8081
LISTEN_HOST = "127.0.0.1"
API_KEY: str | None = None
IDLE_TIMEOUT = 300  # секунд простоя до выгрузки модели
DEFAULT_MODEL = "mlx-community/gemma-4-e4b-it-qat-OptiQ-4bit"
PINNED_MODEL: str | None = None
MLX_LM_SPEC = "mlx-lm>=0.31.1"
SERVER_LOG_FILE = "/tmp/mlx-server.log"
PROXY_LOG_FILE = "/tmp/mlx-proxy.log"
MAX_BODY_BYTES = 220_000  # ~50k токенов, защита от переполнения 18 GB Unified Memory
KV_CACHE_BYTES = 2 * 1024 * 1024 * 1024  # 2 GB лимит KV-кэша
HF_HUB_DIR = pathlib.Path(os.path.expanduser("~/.cache/huggingface/hub"))
LAST_MODEL_FILE = pathlib.Path(os.path.expanduser("~/.cache/mlx-lazy-last-model"))

proc = None
loaded_model: str | None = None
dl_proc = None
last_req = 0.0
active_requests = 0
lock = threading.Lock()
cleanup_lock = threading.Lock()
stop_event = threading.Event()
http_server: http.server.ThreadingHTTPServer | None = None
infer_sem = threading.Semaphore(1)  # очередь: не более 1 инференса на Metal одновременно


def dir_size_gb(path: pathlib.Path) -> float:
    total = 0
    for p in path.rglob("*"):
        if p.is_file() and not p.is_symlink():
            try:
                total += p.stat().st_size
            except OSError:
                pass
    return total / (1024 ** 3)


def list_local_models() -> list[tuple[str, float]]:
    models = []
    if not HF_HUB_DIR.exists():
        return models
    for d in sorted(HF_HUB_DIR.glob("models--*")):
        snaps = d / "snapshots"
        if not snaps.exists() or not any(snaps.iterdir()):
            continue
        parts = d.name[len("models--"):].split("--", 1)
        if len(parts) == 2:
            repo_id = f"{parts[0]}/{parts[1]}"
            models.append((repo_id, dir_size_gb(d)))
    return models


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
            p.wait(timeout=2.0)
        except (OSError, subprocess.TimeoutExpired):
            pass


def cleanup(reason: str | None = None, force: bool = False) -> None:
    global proc, loaded_model, dl_proc
    stop_event.set()
    with cleanup_lock:
        if reason:
            log_proxy(reason)
        timeout = 0.0 if force else 3.0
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
    except OSError:
        pass


def backend_ready() -> bool:
    try:
        with socket.create_connection(("127.0.0.1", BACKEND_PORT), timeout=0.5):
            return True
    except OSError:
        return False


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
            log_proxy(f"Starting mlx_lm.server ({target_model}) on :{BACKEND_PORT}, logs -> {SERVER_LOG_FILE}")
            with open(SERVER_LOG_FILE, "ab") as logf:
                proc = subprocess.Popen(
                    [
                        "uvx", "--offline", "--from", MLX_LM_SPEC, "mlx_lm.server",
                        "--model", target_model,
                        "--host", "127.0.0.1",
                        "--port", str(BACKEND_PORT),
                        "--decode-concurrency", "1",
                        "--prompt-concurrency", "1",
                        "--prompt-cache-size", "1",
                        "--prompt-cache-bytes", str(KV_CACHE_BYTES),
                    ],
                    stdout=logf,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            ready = False
            for _ in range(120):
                if stop_event.is_set():
                    kill_proc_group(proc, wait_timeout=2.0)
                    proc = None
                    raise RuntimeError("Proxy is shutting down")
                if proc.poll() is not None:
                    code = proc.returncode
                    proc = None
                    log_proxy(f"mlx_lm.server exited early with code {code}; check {SERVER_LOG_FILE}")
                    raise RuntimeError(f"mlx_lm.server exited with code {code}")
                if backend_ready():
                    log_proxy(f"mlx_lm.server ready (pid={proc.pid}, model={target_model})")
                    loaded_model = target_model
                    ready = True
                    break
                time.sleep(0.5)
            if not ready:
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


class Proxy(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args) -> None:
        pass

    def _send_json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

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

    def handle_req(self) -> None:
        global last_req, active_requests
        if not self.path.startswith("/v1/"):
            self.send_error(404, "Not Found")
            return
        if API_KEY and self.command != "OPTIONS":
            auth = self.headers.get("Authorization", "")
            if not hmac.compare_digest(auth, f"Bearer {API_KEY}"):
                self.send_error(401, "Unauthorized")
                return

        if self.command == "GET" and self.path.split("?", 1)[0] == "/v1/models":
            self._handle_list_models()
            return

        raw_len = self.headers.get("Content-Length", "0")
        length = int(raw_len) if raw_len.isdigit() else 0
        if length > MAX_BODY_BYTES:
            msg = f"Context too large ({length} bytes > {MAX_BODY_BYTES}). Run /compact or start a new session."
            log_proxy(f"Rejected {self.command} {self.path}: {msg}")
            self.send_error(413, msg)
            return
        body = self.rfile.read(length) if length else None

        drop_headers = {"host", "content-length"}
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
            target_model = loaded_model
        if not target_model:
            self.send_error(400, "No model specified in request")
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
                    self.send_error(502, str(e))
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

    parser = argparse.ArgumentParser(description="Lazy MLX proxy with inference queue")
    parser.add_argument("--model", help="Pin a specific Hugging Face model ID (otherwise chosen per request)")
    parser.add_argument("--interactive", action="store_true", help="Interactively pick/download a pinned model at startup")
    parser.add_argument("--host", default=LISTEN_HOST, help="Bind host (use 0.0.0.0 for Docker access)")
    parser.add_argument("--api-key", default=None, help="Optional Bearer token required on /v1/* requests")
    args = parser.parse_args()

    LISTEN_HOST = args.host
    API_KEY = args.api_key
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
        log_proxy(f"MLX proxy listening on http://{LISTEN_HOST}:{LISTEN_PORT} -> :{BACKEND_PORT} ({mode_desc})")
        threading.Thread(target=reaper, daemon=True).start()
        http_server.serve_forever()
    except (KeyboardInterrupt, EOFError, SystemExit):
        pass
    finally:
        if http_server is not None:
            http_server.server_close()
        cleanup()
