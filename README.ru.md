# Maakloei

[English](README.md) | **Русский**

Maakloei — лёгкий локальный ИИ-агент для программирования на Apple Silicon (macOS). Включает ленивый MLX-прокси с OpenAI-совместимым API и нативное SwiftUI-приложение для macOS — всё работает на 100% локально без облачных сервисов.

## Возможности

- **Ленивый MLX-прокси (`mlx-lazy-proxy.py`)**: запускает `mlx_lm.server` по первому запросу, автоматически выгружает модель после простоя (по умолчанию 5 минут) для освобождения Unified Memory, ограничивает KV-кэш и безопасно ставит запросы к Metal в очередь.
- **Нативное приложение для macOS (`gui/`)**: SwiftUI-клиент с сохранением истории чата, выбором рабочей папки, переключением моделей, рендерингом Markdown и блоков кода, а также управлением прокси-сервером прямо из интерфейса.
- **Полная приватность**: всё работает на `127.0.0.1` с вашими локальными моделями из кэша Hugging Face / MLX.

## Требования

- macOS 14.0+ на Apple Silicon
- Python 3.10+ и [`uv`](https://docs.astral.sh/uv/) (для запуска `mlx-lm` через `uvx`)
- Swift 5.9+ / Xcode Command Line Tools (для сборки macOS-приложения)

## Быстрый старт

### 1. Запуск ленивого MLX-прокси

```bash
python3 mlx-lazy-proxy.py
```

По умолчанию прокси слушает `http://127.0.0.1:8080`, проксирует запросы на `mlx_lm.server` (порт `8081`) и выгружает модель при простое.

Полезные флаги:
- `--api-key <token>` — требовать Bearer-токен для запросов к `/v1/*`.

### 2. Сборка и запуск macOS-приложения

```bash
cd gui
./build.sh
open Maakloei.app
```

Запускать и останавливать `mlx-lazy-proxy.py` можно прямо из панели инструментов Maakloei (`⌘⇧S`).

## Структура проекта

```text
.
├── mlx-lazy-proxy.py      # Ленивый прокси для MLX с автовыгрузкой модели
└── gui/
    ├── Package.swift      # Манифест SwiftPM для MaakloeiGUI
    ├── build.sh           # Сборка release-бандла Maakloei.app
    └── Sources/MaakloeiGUI/
        ├── MaakloeiGUIApp.swift
        ├── ContentView.swift
        ├── AgentEngine.swift
        ├── ProxyServerManager.swift
        └── MarkdownView.swift
```

## Лицензия

MIT — см. [LICENSE](LICENSE).
