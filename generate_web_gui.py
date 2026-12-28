#!/usr/bin/env python3
"""Generate a 1:1 Tailwind v4 single-file Web GUI from MaakloeiGUI Swift sources."""

import argparse
import json
import pathlib
import re
import sys


def read_swift_sources(src_dir: pathlib.Path) -> str:
    files = sorted(src_dir.rglob("*.swift"))
    if not files:
        raise FileNotFoundError(f"No .swift files found in {src_dir}")
    return "\n\n".join(f.read_text(encoding="utf-8", errors="ignore") for f in files)


def extract_swift_metadata(swift_code: str) -> dict:
    def find(pattern: str, default: str) -> str:
        m = re.search(pattern, swift_code)
        return m.group(1) if m else default

    app_title = find(r'WindowGroup\("([^"]+)"\)', "Maakloei")
    base_url = find(r'var\s+baseURL:\s*String\s*=\s*"([^"]+)"', "http://127.0.0.1:8082")
    max_tool_chars = find(r'proxyMaxToolChars:\s*String\s*=\s*"([^"]+)"', "8000")
    welcome_title = find(r'Text\("(Welcome to [^"]+)"\)', f"Welcome to {app_title}")
    welcome_sub = find(r'Text\("(Your local AI [^"]+)"\)', "Your local AI coding assistant powered by MLX.")

    tools = sorted(set(re.findall(r'"name":\s*"([a-zA-Z0-9_]+)"', swift_code)))
    if not tools:
        tools = ["grep", "list_files", "read_file", "edit_file", "web_search"]

    log_tabs = re.findall(r'case\s+(\w+)\s*=\s*"([^"]+)"', swift_code)
    logs = [{"id": k, "label": v} for k, v in log_tabs if k in ("app", "proxy", "server")]
    if not logs:
        logs = [
            {"id": "app", "label": "App"},
            {"id": "proxy", "label": "Proxy"},
            {"id": "server", "label": "MLX Server"},
        ]

    return {
        "appTitle": app_title,
        "defaultBaseURL": base_url,
        "defaultMaxToolChars": max_tool_chars,
        "welcomeTitle": welcome_title,
        "welcomeSubtitle": welcome_sub,
        "tools": tools,
        "logTabs": logs,
    }


HTML_TEMPLATE = r"""<!doctype html>
<html lang="en" class="h-full">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>__APP_TITLE__</title>
  <script src="https://cdn.jsdelivr.net/npm/@tailwindcss/browser@4"></script>
</head>
<body class="h-full bg-white text-zinc-900 dark:bg-zinc-950 dark:text-zinc-100 antialiased selection:bg-blue-500/20">
  <div id="app" class="flex h-dvh w-full overflow-hidden text-[14px]">

    <!-- Chats Sidebar -->
    <aside id="sidebar" class="hidden w-[230px] shrink-0 flex-col border-r border-zinc-200 bg-zinc-50 dark:border-zinc-800 dark:bg-zinc-900/80">
      <div class="flex items-center justify-between border-b border-zinc-200 px-3 py-2.5 dark:border-zinc-800">
        <span class="font-semibold">Chats</span>
        <button id="sidebarNewChatBtn" title="Start New Chat (⌘N)" class="rounded p-1 text-zinc-600 hover:bg-zinc-200/70 dark:text-zinc-300 dark:hover:bg-zinc-800">✎</button>
      </div>
      <div id="sessionsList" class="flex-1 overflow-y-auto p-2 space-y-1"></div>
    </aside>

    <!-- Main Column -->
    <div class="flex min-w-0 flex-1 flex-col">

      <!-- Top Bar -->
      <header class="flex flex-wrap items-center gap-2 border-b border-zinc-200 bg-zinc-50/90 px-3 py-2 backdrop-blur dark:border-zinc-800 dark:bg-zinc-900/90">
        <button id="toggleSidebarBtn" title="Toggle chats" class="rounded-md border border-zinc-200 bg-white px-2 py-1 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">☰</button>
        <button id="newChatBtn" title="Start New Chat (⌘N)" class="rounded-md border border-zinc-200 bg-white px-2.5 py-1 text-xs font-medium hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">✎ New Chat</button>

        <div class="relative">
          <button id="folderBtn" class="flex max-w-[180px] items-center gap-1.5 rounded-md border border-zinc-200 bg-white px-2.5 py-1 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">
            <span>📁</span>
            <span id="folderLabel" class="truncate">Select Folder…</span>
          </button>
          <div id="folderMenu" class="hidden absolute left-0 top-9 z-30 w-64 rounded-lg border border-zinc-200 bg-white p-1.5 shadow-lg dark:border-zinc-700 dark:bg-zinc-900">
            <div id="recentDirsList" class="space-y-0.5"></div>
            <div class="my-1 border-t border-zinc-200 dark:border-zinc-800"></div>
            <button id="pickFolderBtn" class="flex w-full items-center gap-2 rounded px-2 py-1.5 text-left text-xs hover:bg-zinc-100 dark:hover:bg-zinc-800">📂 Set Project Folder…</button>
          </div>
        </div>

        <div class="flex-1"></div>

        <button id="settingsBtn" class="flex items-center gap-1.5 rounded-md border border-zinc-200 bg-white px-2.5 py-1 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">
          <span id="serverDot" class="h-2 w-2 rounded-full bg-zinc-400"></span>
          <span>⚙ Settings</span>
        </button>

        <div class="flex items-center gap-1.5">
          <select id="modelSelect" class="max-w-[240px] rounded-md border border-zinc-200 bg-white px-2 py-1 text-xs outline-none focus:border-blue-500 dark:border-zinc-700 dark:bg-zinc-800"></select>
          <button id="refreshModelsBtn" title="Refresh models" class="rounded-md border border-zinc-200 bg-white px-2 py-1 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">↻</button>
        </div>

        <button id="selectModeBtn" title="Select messages to copy" class="rounded-md border border-zinc-200 bg-white px-2 py-1 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:bg-zinc-800 dark:hover:bg-zinc-700">☑</button>
        <button id="clearChatBtn" title="Clear chat" class="rounded-md border border-zinc-200 bg-white px-2 py-1 text-xs text-red-600 hover:bg-red-50 dark:border-zinc-700 dark:bg-zinc-800 dark:text-red-400 dark:hover:bg-red-950/40">🗑</button>
      </header>

      <!-- Selection Bar -->
      <div id="selectionBar" class="hidden items-center gap-2 border-b border-zinc-200 bg-zinc-50 px-4 py-2 text-xs dark:border-zinc-800 dark:bg-zinc-900">
        <span id="selectedCount" class="font-medium text-zinc-500">0 selected</span>
        <button id="selectAllBtn" class="rounded border border-zinc-300 px-2 py-0.5 hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">Select All</button>
        <div class="flex-1"></div>
        <button id="copySelectedBtn" class="rounded bg-blue-600 px-2.5 py-1 font-medium text-white hover:bg-blue-700 disabled:opacity-40">Copy Selected</button>
        <button id="doneSelectBtn" class="rounded border border-zinc-300 px-2.5 py-1 hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">Done</button>
      </div>

      <!-- Chat Area -->
      <main id="chatArea" class="flex-1 overflow-y-auto px-4 py-4">
        <div id="chatContent" class="mx-auto flex max-w-4xl flex-col gap-3"></div>
      </main>

      <!-- Composer Bar -->
      <footer class="relative border-t border-zinc-200 bg-zinc-50 p-3 dark:border-zinc-800 dark:bg-zinc-900">
        <!-- @ Mention Popup -->
        <div id="mentionPopup" class="hidden absolute bottom-full left-3 right-3 z-20 mb-1 max-h-60 overflow-y-auto rounded-lg border border-zinc-200 bg-white p-1.5 shadow-lg dark:border-zinc-700 dark:bg-zinc-900"></div>

        <div class="mx-auto flex max-w-4xl items-end gap-2">
          <div class="flex-1 rounded-lg border border-zinc-300 bg-white px-2.5 py-2 focus-within:border-blue-500 dark:border-zinc-700 dark:bg-zinc-950">
            <textarea id="promptInput" rows="1" placeholder="Ask __APP_TITLE__… (type @ to attach a file)" class="max-h-40 w-full resize-none bg-transparent text-sm outline-none placeholder:text-zinc-400"></textarea>
          </div>
          <span id="runTimer" class="hidden pb-2 font-mono text-xs text-zinc-500">0s</span>
          <button id="stopBtn" class="hidden rounded-lg bg-red-600 px-3 py-2 text-xs font-medium text-white hover:bg-red-700">■ Stop</button>
          <button id="sendBtn" disabled class="rounded-lg bg-blue-600 px-3 py-2 text-xs font-medium text-white hover:bg-blue-700 disabled:opacity-40">➤ Send</button>
        </div>
      </footer>
    </div>
  </div>

  <!-- Settings Modal -->
  <div id="settingsModal" class="hidden fixed inset-0 z-40 items-center justify-center bg-black/40 p-4 backdrop-blur-xs">
    <div class="w-full max-w-[460px] overflow-hidden rounded-xl border border-zinc-200 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900">
      <div class="flex items-center justify-between border-b border-zinc-200 px-4 py-3 dark:border-zinc-800">
        <h2 class="font-semibold">Settings</h2>
        <button data-close="settingsModal" class="rounded px-2 py-0.5 text-xs hover:bg-zinc-100 dark:hover:bg-zinc-800">Done</button>
      </div>
      <div class="space-y-4 p-4 text-xs">
        <div class="space-y-2.5">
          <div class="font-semibold text-zinc-700 dark:text-zinc-200">Local Server</div>
          <div class="flex items-center gap-2">
            <span id="settingsStatusDot" class="h-2 w-2 rounded-full bg-zinc-400"></span>
            <span id="settingsStatusText" class="text-zinc-500">Checking…</span>
            <div class="flex-1"></div>
            <button id="openLogsBtn" class="rounded border border-zinc-300 px-2.5 py-1 hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">Logs</button>
          </div>
          <label class="flex items-center gap-2">
            <input id="chkAutoStart" type="checkbox" class="rounded" />
            <span>Run server on Start this app</span>
          </label>
          <label class="flex items-center gap-2">
            <input id="chkFullOffline" type="checkbox" class="rounded" />
            <span>Full offline</span>
          </label>
        </div>

        <hr class="border-zinc-200 dark:border-zinc-800" />

        <div class="space-y-2.5">
          <div class="font-semibold text-zinc-700 dark:text-zinc-200">Connect to Server</div>
          <div class="flex gap-2">
            <input id="baseURLInput" type="text" class="flex-1 rounded-md border border-zinc-300 bg-white px-2.5 py-1.5 dark:border-zinc-700 dark:bg-zinc-950" />
            <button id="connectBtn" class="rounded-md bg-blue-600 px-3 py-1.5 font-medium text-white hover:bg-blue-700">Connect</button>
          </div>
          <input id="apiKeyInput" type="password" placeholder="API Key (optional)" class="w-full rounded-md border border-zinc-300 bg-white px-2.5 py-1.5 dark:border-zinc-700 dark:bg-zinc-950" />
          <label class="flex items-center gap-2">
            <input id="chkLocalTools" type="checkbox" class="rounded" />
            <span>Use tool call by this app</span>
          </label>

          <div class="grid grid-cols-4 gap-2 pt-1">
            <label class="flex flex-col gap-1 text-[11px] text-zinc-500">Max tool
              <input id="maxToolCharsInput" type="text" class="rounded border border-zinc-300 bg-white px-2 py-1 text-xs text-zinc-900 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100" />
            </label>
            <label class="flex flex-col gap-1 text-[11px] text-zinc-500">Temp
              <input id="tempInput" type="text" placeholder="1.0" class="rounded border border-zinc-300 bg-white px-2 py-1 text-xs text-zinc-900 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100" />
            </label>
            <label class="flex flex-col gap-1 text-[11px] text-zinc-500">Top-p
              <input id="topPInput" type="text" placeholder="0.95" class="rounded border border-zinc-300 bg-white px-2 py-1 text-xs text-zinc-900 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100" />
            </label>
            <label class="flex flex-col gap-1 text-[11px] text-zinc-500">Top-k
              <input id="topKInput" type="text" placeholder="64" class="rounded border border-zinc-300 bg-white px-2 py-1 text-xs text-zinc-900 dark:border-zinc-700 dark:bg-zinc-950 dark:text-zinc-100" />
            </label>
          </div>

          <div class="flex items-center gap-2 pt-1">
            <button id="copyProxyCmdBtn" class="rounded border border-zinc-300 px-2.5 py-1 hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">Copy cmd</button>
            <span class="text-[11px] text-zinc-500">Tools: <span id="toolsListBadge" class="font-mono"></span></span>
          </div>
        </div>

        <hr class="border-zinc-200 dark:border-zinc-800" />

        <button id="showWelcomeBtn" class="rounded border border-zinc-300 px-2.5 py-1 hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">👋 Show Welcome Message</button>
      </div>
    </div>
  </div>

  <!-- Server Logs Modal -->
  <div id="logsModal" class="hidden fixed inset-0 z-40 items-center justify-center bg-black/40 p-4 backdrop-blur-xs">
    <div class="flex h-[460px] w-full max-w-[680px] flex-col overflow-hidden rounded-xl border border-zinc-200 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900">
      <div class="flex items-center gap-2 border-b border-zinc-200 bg-zinc-50 px-3 py-2.5 dark:border-zinc-800 dark:bg-zinc-900">
        <span class="font-semibold">Logs</span>
        <div id="logTabs" class="flex rounded-md border border-zinc-300 p-0.5 text-xs dark:border-zinc-700"></div>
        <div class="flex-1"></div>
        <button id="refreshLogsBtn" class="rounded border border-zinc-300 px-2 py-0.5 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">↻</button>
        <button id="copyLogsBtn" class="rounded border border-zinc-300 px-2 py-0.5 text-xs hover:bg-zinc-100 dark:border-zinc-700 dark:hover:bg-zinc-800">Copy</button>
        <button data-close="logsModal" class="rounded bg-blue-600 px-2.5 py-0.5 text-xs text-white">Done</button>
      </div>
      <pre id="logsOutput" class="flex-1 overflow-auto bg-white p-3 font-mono text-xs text-zinc-700 dark:bg-zinc-950 dark:text-zinc-300"></pre>
    </div>
  </div>

  <!-- Welcome Modal -->
  <div id="welcomeModal" class="hidden fixed inset-0 z-40 items-center justify-center bg-black/40 p-4 backdrop-blur-xs">
    <div class="w-full max-w-[420px] overflow-hidden rounded-xl border border-zinc-200 bg-white shadow-2xl dark:border-zinc-700 dark:bg-zinc-900">
      <div class="flex flex-col items-center gap-3 p-6 text-center">
        <div class="flex h-14 w-14 items-center justify-center rounded-2xl bg-blue-600/15 text-2xl">✨</div>
        <h2 id="welcomeTitle" class="text-lg font-bold"></h2>
        <p id="welcomeSubtitle" class="text-xs text-zinc-500"></p>
        <div class="w-full space-y-2 rounded-lg bg-zinc-50 p-3 text-left text-xs dark:bg-zinc-800/60">
          <div>📁 Select a project folder from the top bar.</div>
          <div>🖥 Start the local server or connect to an existing one.</div>
          <div>💬 Pick a model and start chatting.</div>
          <hr class="border-zinc-200 dark:border-zinc-700" />
          <div class="font-medium">▶ Run proxy first:</div>
          <code class="block break-all rounded bg-zinc-200/70 p-1.5 font-mono text-[11px] dark:bg-zinc-950">python3 rapid-mlx-proxy.py --port 8081 --upstream http://127.0.0.1:8000 --max-tool-chars __MAX_TOOL_CHARS__</code>
        </div>
      </div>
      <div class="flex items-center justify-between border-t border-zinc-200 px-5 py-3 text-xs dark:border-zinc-800">
        <label class="flex items-center gap-2">
          <input id="chkHideWelcome" type="checkbox" class="rounded" />
          <span>Don't show this again</span>
        </label>
        <button data-close="welcomeModal" class="rounded-md bg-blue-600 px-3 py-1.5 font-medium text-white hover:bg-blue-700">Close</button>
      </div>
    </div>
  </div>

  <script>
    const CONFIG = __CONFIG_JSON__;
    const STORE_SESSIONS = "maakloei_web_sessions_v1";
    const STORE_PREFS = "maakloei_web_prefs_v1";

    const prefs = Object.assign({
      baseURL: CONFIG.defaultBaseURL,
      apiKey: "",
      selectedModel: "",
      workDir: "",
      recentWorkDirs: [],
      useLocalToolCalls: false,
      autoStart: false,
      fullOffline: false,
      hideWelcome: false,
      maxToolChars: CONFIG.defaultMaxToolChars,
      temperature: "",
      topP: "",
      topK: "",
    }, JSON.parse(localStorage.getItem(STORE_PREFS) || "{}"));

    let sessions = JSON.parse(localStorage.getItem(STORE_SESSIONS) || "[]");
    let activeSessionId = sessions[0]?.id || null;
    let models = [];
    let isRunning = false;
    let runStart = null;
    let runTimerId = null;
    let abortCtrl = null;
    let isSelecting = false;
    let selectedIds = new Set();
    let activeLogTab = CONFIG.logTabs[0]?.id || "server";
    let mentionState = { open: false, query: "", start: -1, items: [], index: 0 };

    const $ = (id) => document.getElementById(id);

    function savePrefs() { localStorage.setItem(STORE_PREFS, JSON.stringify(prefs)); }
    function saveSessions() { localStorage.setItem(STORE_SESSIONS, JSON.stringify(sessions)); }
    function activeSession() { return sessions.find((s) => s.id === activeSessionId) || null; }
    function estTokens(text) { return text ? Math.max(1, Math.floor((new TextEncoder().encode(text).length + 3) / 4)) : 0; }
    function esc(s) { return String(s || "").replace(/[&<>"']/g, (c) => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c])); }
    function authHeaders() {
      const h = { "Content-Type": "application/json" };
      if (prefs.apiKey.trim()) h.Authorization = "Bearer " + prefs.apiKey.trim();
      return h;
    }

    function renderMarkdown(md) {
      const blocks = [];
      let text = esc(md).replace(/```([a-zA-Z0-9_-]*)\n([\s\S]*?)```/g, (_, lang, code) => {
        const idx = blocks.length;
        blocks.push({ lang: lang || "code", code });
        return `\n@@CODE_${idx}@@\n`;
      });
      text = text
        .replace(/`([^`\n]+)`/g, '<code class="rounded bg-zinc-200/70 px-1 py-0.5 font-mono text-[12px] dark:bg-zinc-800">$1</code>')
        .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
        .replace(/^### (.+)$/gm, '<h3 class="mt-2 font-semibold">$1</h3>')
        .replace(/^## (.+)$/gm, '<h2 class="mt-2 text-base font-bold">$1</h2>')
        .replace(/^# (.+)$/gm, '<h1 class="mt-2 text-lg font-bold">$1</h1>');
      let html = text.split(/\n{2,}/).filter(Boolean).map((p) =>
        p.trim().startsWith("@@CODE_") || /^<h[1-3]/.test(p.trim())
          ? p.trim()
          : `<p class="leading-relaxed">${p.trim().replace(/\n/g, "<br/>")}</p>`
      ).join('<div class="h-1.5"></div>');
      return html.replace(/@@CODE_(\d+)@@/g, (_, i) => {
        const b = blocks[Number(i)];
        return `<div class="my-1.5 overflow-hidden rounded-lg border border-zinc-200 bg-white dark:border-zinc-700 dark:bg-zinc-950">
          <div class="flex items-center justify-between bg-zinc-100/80 px-2.5 py-1 text-[11px] text-zinc-500 dark:bg-zinc-800/70">
            <span class="font-mono">${b.lang}</span>
            <button data-copy-code="${i}" class="hover:text-zinc-900 dark:hover:text-white">Copy</button>
          </div>
          <pre class="overflow-x-auto p-2.5 font-mono text-xs leading-relaxed"><code>${b.code}</code></pre>
        </div>`;
      });
    }

    function renderEditDiff(args) {
      const oldLines = (args.old_text || "").split("\n");
      const newLines = (args.new_text || "").split("\n");
      const maxLen = Math.max(oldLines.length, newLines.length);
      let rows = "";
      for (let i = 0; i < maxLen; i++) {
        const l = oldLines[i] ?? null;
        const r = newLines[i] ?? null;
        const same = l === r;
        rows += `<div class="grid grid-cols-2 divide-x divide-zinc-200 font-mono text-[11px] dark:divide-zinc-800">
          <div class="px-2 py-0.5 ${l === null ? "bg-zinc-50 dark:bg-zinc-900/40" : same ? "" : "bg-red-500/10 text-red-600 dark:text-red-400"}">${l === null ? "&nbsp;" : (same ? "  " : "- ") + esc(l)}</div>
          <div class="px-2 py-0.5 ${r === null ? "bg-zinc-50 dark:bg-zinc-900/40" : same ? "" : "bg-green-500/10 text-green-600 dark:text-green-400"}">${r === null ? "&nbsp;" : (same ? "  " : "+ ") + esc(r)}</div>
        </div>`;
      }
      return `<div class="mt-2 overflow-hidden rounded-md border border-zinc-200 bg-white dark:border-zinc-800 dark:bg-zinc-950">
        <div class="grid grid-cols-2 divide-x divide-zinc-200 border-b border-zinc-200 bg-zinc-50 text-[11px] font-semibold text-zinc-500 dark:divide-zinc-800 dark:border-zinc-800 dark:bg-zinc-900">
          <div class="px-2 py-1">Old</div><div class="px-2 py-1">New</div>
        </div>
        <div class="max-h-72 overflow-y-auto">${rows}</div>
      </div>`;
    }

    function renderSidebar() {
      const el = $("sessionsList");
      if (!sessions.length) {
        el.innerHTML = '<div class="py-10 text-center text-xs text-zinc-500">No saved chats yet</div>';
        return;
      }
      el.innerHTML = sessions.map((s) => {
        const active = s.id === activeSessionId;
        const dirName = s.workDir ? s.workDir.split("/").filter(Boolean).pop() : "";
        return `<div data-session="${s.id}" class="group flex cursor-pointer items-center gap-1.5 rounded-md px-2 py-1.5 ${active ? "bg-blue-500/15 font-medium" : "hover:bg-zinc-200/60 dark:hover:bg-zinc-800"}">
          <div class="min-w-0 flex-1">
            <div class="truncate text-xs">${esc(s.title)}</div>
            <div class="truncate text-[10px] text-zinc-500">${dirName ? esc(dirName) + " · " : ""}${new Date(s.updatedAt).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })}</div>
          </div>
          <button data-del-session="${s.id}" class="opacity-0 group-hover:opacity-100 text-[11px] text-zinc-400 hover:text-red-500">🗑</button>
        </div>`;
      }).join("");
    }

    function renderChat() {
      const box = $("chatContent");
      const sess = activeSession();
      const entries = sess?.entries || [];

      $("selectionBar").classList.toggle("hidden", !isSelecting);
      $("selectionBar").classList.toggle("flex", isSelecting);
      $("selectedCount").textContent = `${selectedIds.size} selected`;
      $("copySelectedBtn").disabled = selectedIds.size === 0;

      if (!entries.length && !isRunning) {
        box.innerHTML = `<div class="flex flex-col items-center gap-2 pt-20 text-center">
          <div class="text-3xl text-zinc-400">✨</div>
          <div class="text-base font-semibold">${esc(CONFIG.appTitle)} Coding Agent</div>
          <div class="text-xs text-zinc-500">Select a folder and model above, then ask anything.</div>
        </div>`;
        return;
      }

      box.innerHTML = entries.map((e) => {
        const checked = selectedIds.has(e.id);
        const checkbox = isSelecting
          ? `<button data-toggle-sel="${e.id}" class="mt-2 text-base ${checked ? "text-blue-600" : "text-zinc-400"}">${checked ? "☑" : "☐"}</button>`
          : "";
        let inner = "";
        if (e.kind === "user") {
          inner = `<div class="flex justify-end w-full">
            <div class="flex max-w-[80%] flex-col items-end gap-1">
              <div class="whitespace-pre-wrap rounded-xl bg-blue-500/15 px-3 py-2 text-sm">${esc(e.text)}</div>
              <div class="flex items-center gap-2 pr-1 text-[11px] text-zinc-500">
                <span class="font-mono">~${estTokens(e.text)} tok</span>
                <button data-copy-entry="${e.id}" class="hover:text-zinc-900 dark:hover:text-white">Copy</button>
                <button data-del-entry="${e.id}" class="hover:text-red-500">Delete</button>
              </div>
            </div>
          </div>`;
        } else if (e.kind === "assistant") {
          const stats = e.usage?.total_tokens
            ? `Done in ${(e.elapsed || 0).toFixed(2)}s • ${e.usage.total_tokens} tok (${e.usage.prompt_tokens} in, ${e.usage.completion_tokens} out)`
            : `Done in ${(e.elapsed || 0).toFixed(2)}s • ~${estTokens(e.text)} tok`;
          inner = `<div class="flex w-full flex-col gap-1.5">
            <div class="rounded-xl bg-zinc-100 p-3 text-sm dark:bg-zinc-900">${renderMarkdown(e.text)}</div>
            <div class="flex items-center gap-2 pl-1 text-[11px] text-zinc-500">
              <span class="font-mono">${stats}</span>
              <button data-copy-entry="${e.id}" class="hover:text-zinc-900 dark:hover:text-white">Copy</button>
              <button data-del-entry="${e.id}" class="hover:text-red-500">Delete</button>
            </div>
          </div>`;
        } else if (e.kind === "tool") {
          let parsed = null;
          try { if (e.name === "edit_file") parsed = JSON.parse(e.arguments); } catch {}
          inner = `<details ${e.name === "edit_file" ? "open" : ""} class="w-full rounded-lg border border-zinc-200 bg-zinc-50/80 px-2.5 py-2 text-xs dark:border-zinc-800 dark:bg-zinc-900/60">
            <summary class="flex cursor-pointer items-center gap-2 select-none">
              <span>${e.isError ? "❌" : "✅"}</span>
              <span class="rounded bg-blue-500/15 px-1.5 py-0.5 font-mono font-semibold">${esc(e.name)}</span>
              <span class="truncate font-mono text-zinc-500">${esc(parsed ? parsed.path : e.arguments)}</span>
            </summary>
            ${parsed ? renderEditDiff(parsed) : `<pre class="mt-2 max-h-48 overflow-auto rounded bg-white p-2 font-mono text-[11px] dark:bg-zinc-950">${esc(e.output || e.arguments)}</pre>`}
          </details>`;
        } else {
          inner = `<div class="text-xs ${e.isError ? "text-red-500" : "text-zinc-500"}">${esc(e.text)}</div>`;
        }
        return `<div class="flex items-start gap-2 rounded-xl ${isSelecting && checked ? "bg-blue-500/10 p-1" : ""}">${checkbox}${inner}</div>`;
      }).join("") + (isRunning ? `<div class="flex items-center gap-2 rounded-xl bg-zinc-100 px-3 py-2 text-xs text-zinc-500 dark:bg-zinc-900">
        <span class="inline-block h-3 w-3 animate-spin rounded-full border-2 border-zinc-400 border-t-transparent"></span>
        <span>Thinking…</span>
      </div>` : "");

      $("chatArea").scrollTop = $("chatArea").scrollHeight;
    }

    function renderFolderMenu() {
      $("folderLabel").textContent = prefs.workDir ? prefs.workDir.split("/").filter(Boolean).pop() : "Select Folder…";
      $("recentDirsList").innerHTML = prefs.recentWorkDirs.length
        ? prefs.recentWorkDirs.map((d) => `<button data-dir="${esc(d)}" class="flex w-full items-center justify-between rounded px-2 py-1 text-left text-xs hover:bg-zinc-100 dark:hover:bg-zinc-800">
            <span class="truncate">${esc(d.split("/").filter(Boolean).pop() || d)}</span>
            ${d === prefs.workDir ? "<span>✓</span>" : ""}
          </button>`).join("")
        : '<div class="px-2 py-1 text-[11px] text-zinc-400">No recent folders</div>';
    }

    async function fetchModels() {
      const sel = $("modelSelect");
      try {
        const res = await fetch(`${prefs.baseURL}/v1/models`, { headers: authHeaders() });
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const data = await res.json();
        models = (data.data || []).map((m) => m.id);
        sel.innerHTML = models.length
          ? models.map((m) => `<option value="${esc(m)}">${esc(m)}</option>`).join("")
          : '<option value="">No models</option>';
        if (!prefs.selectedModel || !models.includes(prefs.selectedModel)) prefs.selectedModel = models[0] || "";
        sel.value = prefs.selectedModel;
        savePrefs();
        setServerDot("green", `Connected (${prefs.baseURL})`);
      } catch (err) {
        sel.innerHTML = '<option value="">No models</option>';
        setServerDot("red", `Disconnected: ${err.message}`);
      }
    }

    function setServerDot(color, text) {
      const cls = { green: "bg-green-500", orange: "bg-amber-500", red: "bg-red-500", gray: "bg-zinc-400" }[color];
      $("serverDot").className = `h-2 w-2 rounded-full ${cls}`;
      $("settingsStatusDot").className = `h-2 w-2 rounded-full ${cls}`;
      $("settingsStatusText").textContent = text;
    }

    async function sendPrompt() {
      const input = $("promptInput");
      const text = input.value.trim();
      if (!text || isRunning) return;
      input.value = "";
      input.style.height = "auto";
      $("sendBtn").disabled = true;

      let sess = activeSession();
      if (!sess) {
        sess = { id: crypto.randomUUID(), title: text.slice(0, 48), workDir: prefs.workDir, updatedAt: Date.now(), entries: [] };
        sessions.unshift(sess);
        activeSessionId = sess.id;
      }
      sess.entries.push({ id: crypto.randomUUID(), kind: "user", text });
      sess.updatedAt = Date.now();
      saveSessions();
      renderSidebar();

      isRunning = true;
      runStart = Date.now();
      $("stopBtn").classList.remove("hidden");
      $("sendBtn").classList.add("hidden");
      $("runTimer").classList.remove("hidden");
      runTimerId = setInterval(() => { $("runTimer").textContent = `${Math.floor((Date.now() - runStart) / 1000)}s`; }, 500);
      renderChat();

      const apiMessages = sess.entries
        .filter((e) => e.kind === "user" || e.kind === "assistant")
        .map((e) => ({ role: e.kind, content: e.text }));

      abortCtrl = new AbortController();
      try {
        const body = { model: prefs.selectedModel, messages: apiMessages, max_tokens: 4096 };
        if (prefs.temperature) body.temperature = Number(prefs.temperature);
        if (prefs.topP) body.top_p = Number(prefs.topP);
        const res = await fetch(`${prefs.baseURL}/v1/chat/completions`, {
          method: "POST",
          headers: authHeaders(),
          signal: abortCtrl.signal,
          body: JSON.stringify(body),
        });
        if (!res.ok) throw new Error(`HTTP ${res.status}: ${await res.text()}`);
        const data = await res.json();
        const msg = data.choices?.[0]?.message || {};
        sess.entries.push({
          id: crypto.randomUUID(),
          kind: "assistant",
          text: msg.content || "",
          elapsed: (Date.now() - runStart) / 1000,
          usage: data.usage || {},
        });
      } catch (err) {
        sess.entries.push({
          id: crypto.randomUUID(),
          kind: "status",
          text: err.name === "AbortError" ? "Cancelled." : `Error: ${err.message}`,
          isError: err.name !== "AbortError",
        });
      } finally {
        clearInterval(runTimerId);
        isRunning = false;
        abortCtrl = null;
        $("stopBtn").classList.add("hidden");
        $("sendBtn").classList.remove("hidden");
        $("runTimer").classList.add("hidden");
        sess.updatedAt = Date.now();
        saveSessions();
        renderSidebar();
        renderChat();
      }
    }

    async function loadLogs() {
      $("logsOutput").textContent = "Loading…";
      try {
        const res = await fetch(`${prefs.baseURL}/api/logs`, { headers: authHeaders() });
        if (!res.ok) throw new Error(`HTTP ${res.status}`);
        const data = await res.json();
        $("logsOutput").textContent = data[activeLogTab] || data.server || data.proxy || "(no logs)";
      } catch (err) {
        $("logsOutput").textContent = `Cannot fetch /api/logs from ${prefs.baseURL} (${err.message})`;
      }
    }

    function openModal(id) { $(id).classList.remove("hidden"); $(id).classList.add("flex"); }
    function closeModal(id) { $(id).classList.add("hidden"); $(id).classList.remove("flex"); }

    // Wire events
    $("toggleSidebarBtn").onclick = () => $("sidebar").classList.toggle("hidden") || $("sidebar").classList.toggle("flex");
    const startNew = () => { activeSessionId = null; isSelecting = false; selectedIds.clear(); renderSidebar(); renderChat(); };
    $("newChatBtn").onclick = startNew;
    $("sidebarNewChatBtn").onclick = startNew;
    $("clearChatBtn").onclick = startNew;

    $("folderBtn").onclick = () => $("folderMenu").classList.toggle("hidden");
    $("pickFolderBtn").onclick = () => {
      $("folderMenu").classList.add("hidden");
      const dir = prompt("Project folder path:", prefs.workDir || "/Users/you/project");
      if (dir && dir.trim()) {
        prefs.workDir = dir.trim();
        prefs.recentWorkDirs = [prefs.workDir, ...prefs.recentWorkDirs.filter((d) => d !== prefs.workDir)].slice(0, 10);
        savePrefs();
        renderFolderMenu();
      }
    };
    $("recentDirsList").onclick = (e) => {
      const btn = e.target.closest("[data-dir]");
      if (!btn) return;
      prefs.workDir = btn.dataset.dir;
      savePrefs();
      renderFolderMenu();
      $("folderMenu").classList.add("hidden");
    };

    $("modelSelect").onchange = (e) => { prefs.selectedModel = e.target.value; savePrefs(); };
    $("refreshModelsBtn").onclick = fetchModels;
    $("selectModeBtn").onclick = () => { isSelecting = !isSelecting; if (!isSelecting) selectedIds.clear(); renderChat(); };
    $("doneSelectBtn").onclick = () => { isSelecting = false; selectedIds.clear(); renderChat(); };
    $("selectAllBtn").onclick = () => {
      const entries = activeSession()?.entries || [];
      if (selectedIds.size === entries.length) selectedIds.clear();
      else selectedIds = new Set(entries.map((e) => e.id));
      renderChat();
    };
    $("copySelectedBtn").onclick = () => {
      const text = (activeSession()?.entries || []).filter((e) => selectedIds.has(e.id)).map((e) => e.text || e.output || "").join("\n\n");
      navigator.clipboard.writeText(text);
    };

    $("sessionsList").onclick = (e) => {
      const del = e.target.closest("[data-del-session]");
      if (del) {
        sessions = sessions.filter((s) => s.id !== del.dataset.delSession);
        if (activeSessionId === del.dataset.delSession) activeSessionId = sessions[0]?.id || null;
        saveSessions(); renderSidebar(); renderChat(); return;
      }
      const row = e.target.closest("[data-session]");
      if (row) { activeSessionId = row.dataset.session; isSelecting = false; selectedIds.clear(); renderSidebar(); renderChat(); }
    };

    $("chatContent").onclick = (e) => {
      const sel = e.target.closest("[data-toggle-sel]");
      if (sel) {
        const id = sel.dataset.toggleSel;
        selectedIds.has(id) ? selectedIds.delete(id) : selectedIds.add(id);
        renderChat(); return;
      }
      const cpCode = e.target.closest("[data-copy-code]");
      if (cpCode) {
        const code = cpCode.closest("div").nextElementSibling?.textContent || "";
        navigator.clipboard.writeText(code);
        cpCode.textContent = "Copied"; setTimeout(() => (cpCode.textContent = "Copy"), 1200); return;
      }
      const cp = e.target.closest("[data-copy-entry]");
      if (cp) {
        const entry = activeSession()?.entries.find((x) => x.id === cp.dataset.copyEntry);
        if (entry) navigator.clipboard.writeText(entry.text || "");
        cp.textContent = "Copied"; setTimeout(() => (cp.textContent = "Copy"), 1200); return;
      }
      const del = e.target.closest("[data-del-entry]");
      if (del && activeSession()) {
        activeSession().entries = activeSession().entries.filter((x) => x.id !== del.dataset.delEntry);
        saveSessions(); renderChat();
      }
    };

    $("promptInput").addEventListener("input", (e) => {
      e.target.style.height = "auto";
      e.target.style.height = Math.min(e.target.scrollHeight, 160) + "px";
      $("sendBtn").disabled = !e.target.value.trim();
    });
    $("promptInput").addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); sendPrompt(); }
    });
    $("sendBtn").onclick = sendPrompt;
    $("stopBtn").onclick = () => abortCtrl?.abort();

    $("settingsBtn").onclick = () => {
      $("baseURLInput").value = prefs.baseURL;
      $("apiKeyInput").value = prefs.apiKey;
      $("chkLocalTools").checked = prefs.useLocalToolCalls;
      $("chkAutoStart").checked = prefs.autoStart;
      $("chkFullOffline").checked = prefs.fullOffline;
      $("maxToolCharsInput").value = prefs.maxToolChars;
      $("tempInput").value = prefs.temperature;
      $("topPInput").value = prefs.topP;
      $("topKInput").value = prefs.topK;
      openModal("settingsModal");
    };
    $("connectBtn").onclick = () => {
      prefs.baseURL = $("baseURLInput").value.trim().replace(/\/+$/, "") || CONFIG.defaultBaseURL;
      prefs.apiKey = $("apiKeyInput").value;
      prefs.useLocalToolCalls = $("chkLocalTools").checked;
      prefs.autoStart = $("chkAutoStart").checked;
      prefs.fullOffline = $("chkFullOffline").checked;
      prefs.maxToolChars = $("maxToolCharsInput").value.trim() || CONFIG.defaultMaxToolChars;
      prefs.temperature = $("tempInput").value.trim();
      prefs.topP = $("topPInput").value.trim();
      prefs.topK = $("topKInput").value.trim();
      savePrefs();
      closeModal("settingsModal");
      fetchModels();
    };
    $("copyProxyCmdBtn").onclick = () => {
      let cmd = `python3 rapid-mlx-proxy.py --port 8081 --upstream ${prefs.baseURL} --max-tool-chars ${prefs.maxToolChars || 8000}`;
      if (prefs.temperature) cmd += ` --temperature ${prefs.temperature}`;
      if (prefs.topP) cmd += ` --top-p ${prefs.topP}`;
      if (prefs.topK) cmd += ` --top-k ${prefs.topK}`;
      navigator.clipboard.writeText(cmd);
      $("copyProxyCmdBtn").textContent = "Copied";
      setTimeout(() => ($("copyProxyCmdBtn").textContent = "Copy cmd"), 1200);
    };
    $("openLogsBtn").onclick = () => { closeModal("settingsModal"); openModal("logsModal"); loadLogs(); };
    $("refreshLogsBtn").onclick = loadLogs;
    $("copyLogsBtn").onclick = () => navigator.clipboard.writeText($("logsOutput").textContent || "");
    $("showWelcomeBtn").onclick = () => { closeModal("settingsModal"); openModal("welcomeModal"); };
    $("chkHideWelcome").onchange = (e) => { prefs.hideWelcome = e.target.checked; savePrefs(); };

    document.querySelectorAll("[data-close]").forEach((b) => (b.onclick = () => closeModal(b.dataset.close)));

    // Init UI from Swift metadata
    $("welcomeTitle").textContent = CONFIG.welcomeTitle;
    $("welcomeSubtitle").textContent = CONFIG.welcomeSubtitle;
    $("toolsListBadge").textContent = CONFIG.tools.join(", ");
    $("logTabs").innerHTML = CONFIG.logTabs.map((t) =>
      `<button data-log-tab="${t.id}" class="rounded px-2 py-0.5 ${t.id === activeLogTab ? "bg-blue-600 text-white" : ""}">${esc(t.label)}</button>`
    ).join("");
    $("logTabs").onclick = (e) => {
      const b = e.target.closest("[data-log-tab]");
      if (!b) return;
      activeLogTab = b.dataset.logTab;
      $("logTabs").querySelectorAll("button").forEach((x) => x.className = `rounded px-2 py-0.5 ${x.dataset.logTab === activeLogTab ? "bg-blue-600 text-white" : ""}`);
      loadLogs();
    };

    renderFolderMenu();
    renderSidebar();
    renderChat();
    fetchModels();
    if (!prefs.hideWelcome) openModal("welcomeModal");
  </script>
</body>
</html>
"""


def render_html(meta: dict) -> str:
    return (
        HTML_TEMPLATE
        .replace("__APP_TITLE__", meta["appTitle"])
        .replace("__MAX_TOOL_CHARS__", meta["defaultMaxToolChars"])
        .replace("__CONFIG_JSON__", json.dumps(meta, ensure_ascii=False))
    )


def inject_into_proxy(proxy_path: pathlib.Path, html: str) -> None:
    src = proxy_path.read_text(encoding="utf-8")
    pattern = re.compile(r'WEB_GUI_HTML\s*=\s*r?""".*?"""', re.DOTALL)
    if not pattern.search(src):
        raise ValueError(f"WEB_GUI_HTML block not found in {proxy_path}")
    escaped = html.replace('"""', r'\"\"\"')
    updated = pattern.sub(lambda _: f'WEB_GUI_HTML = r"""{escaped}"""', src, count=1)
    proxy_path.write_text(updated, encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate Tailwind Web GUI from SwiftUI sources")
    parser.add_argument("swift_dir", help="Path to Swift sources (e.g. gui/Sources/MaakloeiGUI)")
    parser.add_argument("-o", "--output", default="maakloei-web.html", help="Output HTML file")
    parser.add_argument("--inject-proxy", help="Optional path to mlx-lazy-proxy.py to replace WEB_GUI_HTML in-place")
    args = parser.parse_args()

    swift_code = read_swift_sources(pathlib.Path(args.swift_dir))
    meta = extract_swift_metadata(swift_code)
    html = render_html(meta)

    out_path = pathlib.Path(args.output)
    out_path.write_text(html, encoding="utf-8")
    print(f"Generated {out_path} ({len(html)} bytes) | tools={meta['tools']}")

    if args.inject_proxy:
        inject_into_proxy(pathlib.Path(args.inject_proxy), html)
        print(f"Injected WEB_GUI_HTML into {args.inject_proxy}")


if __name__ == "__main__":
    main()
