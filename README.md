# Maakloei

**English** | [Русский](README.ru.md) | [Mobile (Gemma 4)](mobile_readme.md)

Maakloei is a lightweight, local-first coding agent for Apple Silicon (macOS). It combines a lazy-loading MLX OpenAI-compatible proxy and a native SwiftUI desktop app — running 100% locally with zero cloud dependencies.

![Maakloei Screenshot](screenshots/screen.png)

## Features

- **Lazy MLX Proxy + Built-in Web GUI (`mlx-lazy-proxy.py`)**: Starts `mlx_lm.server` on demand, automatically unloads the model after idle timeout (default 5 minutes) to free Unified Memory, caps KV cache size, queues Metal inference requests safely, and serves a zero-dependency Web GUI at `http://127.0.0.1:8082/` from the same single Python file.
- **Native macOS App (`gui/`)**: SwiftUI desktop client with chat history persistence, workspace folder picker, model switcher, Markdown + code block rendering, and built-in proxy server start/stop controls.
- **Privacy-first**: Everything runs on `127.0.0.1` using your local Hugging Face / MLX models.

## Requirements

- macOS 14.0+ on Apple Silicon
- Python 3.10+ and [`uv`](https://docs.astral.sh/uv/) (for `uvx` + `mlx-lm`)
- Swift 5.9+ / Xcode Command Line Tools (for the macOS GUI)

## Quick Start

### 1. Start the Lazy MLX Proxy & Web GUI (Single File)

```bash
python3 mlx-lazy-proxy.py --open
```

By default it listens on `http://127.0.0.1:8082` (serving both the built-in Web GUI at `/` and the OpenAI-compatible API at `/v1/*`), proxies to `mlx_lm.server` on port `8081`, and unloads idle models automatically.

Optional flags:
- `--open`: Open the Web GUI in your default browser on startup.
- `--port <port>`: Change the listen port (default `8082`).
- `--no-gui`: Disable the Web GUI and run API-only.
- `--api-key <token>`: Require a Bearer token on `/v1/*` and `/api/*` requests.

### 2. Build & Run the macOS App

```bash
cd gui
./build.sh
open Maakloei.app
```

You can also start/stop `mlx-lazy-proxy.py` directly from the Maakloei app's toolbar (`⌘⇧S`).

## SpannerCG Code Graph Tool (Optional)

Maakloei includes a `spannercg_explore` tool powered by [SpannerCG](https://github.com/cloudspannerecosystem/spannercg) so the coding agent can query symbols, call paths, and blast radius across indexed repositories.

### Setup

1. **Install the CLI** (requires Node.js 22+):
   ```bash
   npm install -g @google-cloud/spannercg
   ```

2. **Connect to a SpannerCG instance**:
   - **Existing team instance**:
     ```bash
     spannercg connect
     ```
   - **New instance (Google Cloud Spanner or local Spanner Omni)**:
     ```bash
     gcloud auth application-default login
     spannercg setup
     ```

3. **Index your repository**:
   ```bash
   cd /path/to/your-repo
   spannercg census
   spannercg index
   ```
   *(Optional: pass `--scip path/to/index.scip` to `spannercg index` for compiler-verified cross-references.)*

4. **Use in Maakloei**:
   Once `spannercg` is installed and configured, rebuild the macOS app (`cd gui && ./build.sh`) and open your indexed project folder. The agent can then call `spannercg_explore` with a `query`.
   - For the current local project, omit `repo` (works with local indexing without a shared instance).
   - For cross-repo queries (`repo` parameter), bind to a shared instance via `spannercg setup`, `spannercg connect`, or set `SPANNERCG_SPANNER_INSTANCE` / `SPANNERCG_SPANNER_BACKEND=omni`.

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
