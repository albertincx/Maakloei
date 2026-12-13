# Maakloei

**English** | [Русский](README.ru.md)

Maakloei is a lightweight, local-first coding agent for Apple Silicon (macOS). It combines a lazy-loading MLX OpenAI-compatible proxy and a native SwiftUI desktop app — running 100% locally with zero cloud dependencies.

## Features

- **Lazy MLX Proxy (`mlx-lazy-proxy.py`)**: Starts `mlx_lm.server` on demand, automatically unloads the model after idle timeout (default 5 minutes) to free Unified Memory, caps KV cache size, and queues Metal inference requests safely.
- **Native macOS App (`gui/`)**: SwiftUI desktop client with chat history persistence, workspace folder picker, model switcher, Markdown + code block rendering, and built-in proxy server start/stop controls.
- **Privacy-first**: Everything runs on `127.0.0.1` using your local Hugging Face / MLX models.

## Requirements

- macOS 14.0+ on Apple Silicon
- Python 3.10+ and [`uv`](https://docs.astral.sh/uv/) (for `uvx` + `mlx-lm`)
- Swift 5.9+ / Xcode Command Line Tools (for the macOS GUI)

## Quick Start

### 1. Start the Lazy MLX Proxy

```bash
python3 mlx-lazy-proxy.py
```

By default it listens on `http://127.0.0.1:8080`, proxies to `mlx_lm.server` on port `8081`, and unloads idle models automatically.

Optional flags:
- `--api-key <token>`: Require a Bearer token on `/v1/*` requests.

### 2. Build & Run the macOS App

```bash
cd gui
./build.sh
open Maakloei.app
```

You can also start/stop `mlx-lazy-proxy.py` directly from the Maakloei app's toolbar (`⌘⇧S`).

## Project Structure

```text
.
├── mlx-lazy-proxy.py      # On-demand MLX server proxy with idle unload
└── gui/
    ├── Package.swift      # SwiftPM manifest for MaakloeiGUI
    ├── build.sh           # Builds release Maakloei.app bundle
    └── Sources/MaakloeiGUI/
        ├── MaakloeiGUIApp.swift
        ├── ContentView.swift
        ├── AgentEngine.swift
        ├── ProxyServerManager.swift
        └── MarkdownView.swift
```

## License

MIT — see [LICENSE](LICENSE).
