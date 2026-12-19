# Best Coding Conf

Local LLM stack for coding: **a single chat server** — **Qwen4-35B-A3B** (multimodal MoE), served by `llama.cpp` (Vulkan) inside a **bubblewrap** jail nested in the Fedora `llm` distrobox (rootless podman / Bazzite).

## 📦 Components

| Role                                    | Model                                            | Alias              | Port | Key points                                       |
| --------------------------------------- | ------------------------------------------------ | ------------------ | ---- | ------------------------------------------------ |
| Chat (conversation + vision + tools)    | Qwen4-35B-A3B · unsloth UD-Q4_K_XL (~36 GB)      | `qwen4-35b-a3b`    | 8080 | 256K context, MTP speculative decoding, KV q8_0  |

> ⚠️ A recent `llama.cpp` build is required (Qwen4 support: ggml-org/llama.cpp#33626 and successors). Chat template (Jinja) is embedded in the GGUF → `--jinja`.

## 🚀 Usage

From the host **or** from inside the distrobox (the script detects where it runs):

```bash
bash llm-stack.sh start     # first run: automatic model download (~36 GB + mmproj), then background warmup
bash llm-stack.sh status    # ✅ / ❌ on port 8080
bash llm-stack.sh stop
bash llm-stack.sh restart
bash llm-stack.sh logs      # tail -F ~/llm-logs/main.log
bash llm-stack.sh warmup    # manual warmup
```

Logs and pid files live in `~/llm-logs/` (`main.log`, `main.pid`, `warmup.log`). The orchestrator waits for the server's `/health` endpoint (generous timeout: 2 h, to cover a full first download).

## 🗂 Files

| File            | Role                                                                                     |
| --------------- | ---------------------------------------------------------------------------------------- |
| `llm-stack.sh`  | Orchestrator: start/stop/restart/status/logs/warmup, health check, detached warmup.       |
| `start-llm.sh`  | Chat server: bubblewrap jail + `llama-server`, automatic model download via `-hf`.        |

## ⚙️ Notable settings (`start-llm.sh`)

- **Model**: `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL` — the MTP head is embedded in the GGUF (no separate draft file) and the vision mmproj is downloaded/loaded automatically by `-hf` (~1 GB; use `--no-mmproj` for text-only).
- **Reasoning**: `--reasoning-effort high` by default (`xhigh | high | low | off` — NO "medium"; high = official Qwen default), overridable per request from the client.
- **Speculative decoding**: `--spec-type draft-mtp --spec-draft-n-max 2` (depth 2 = unsloth's recommended default; drop the `--spec-*` lines if you hit Vulkan issues).
- **Enabled tools**: `read_file`, `write_file`, `edit_file`, `grep_search`, `file_glob_search`, `exec_shell_command` (shell runs inside the jail).
- **WebUI + MCP**: `--ui-mcp-proxy` + `--ui-config-file .../mcp.json` (e.g. a remote SearXNG) — wire it up in the UI.
- **Writes** are restricted to `~/All/llm-working-dir`; the rest of the system is read-only (jail without `--unshare-net`: the host network is available, which is what makes `-hf` downloads possible).
- **Sampling** (thinking mode): temp 1.0, top-p 0.95, top-k 20, min-p 0. With `reasoning_effort=off`, Qwen recommends temp 0.7 / top-p 0.8 / top-k 20 / presence-penalty 1.5 (pass per request).
- **KV cache**: q8_0 (requires Flash Attention, `-fa on` already set); only 10 of 40 layers have one (Qwen Sparse Attention), the other 30 are Gated DeltaNet (fixed-size state) → `--ctx-checkpoints 8` to reuse the prompt across turns.

## 🧠 Memory (iGPU/UMA 780M · 64 GB · 56 GiB GTT)

| Block                                 | Size           | Where                                             |
| ------------------------------------- | -------------- | ------------------------------------------------- |
| Main weights + MTP head               | ~24.7 GB       | GPU (`-ngl 99`)                                   |
| Engram (n-gram table, IQ4_NL)         | ~11.5 GB       | CPU (`-ot per_layer_token_embd=CPU`)              |
| Vision mmproj                         | ~1 GB          | GPU                                               |

Worst-case total ≈ 45-48 GB (weights + engram + KV + buffers + RAM cache): fine on 64 GB. `--load-mode none` (old `--no-mmap`) keeps the anti double-counting fix (page cache + Vulkan buffer); the engram is read entirely into RAM.

- ⚠️ **Never run a second instance of the model** (`llama-bench`, `llama-cli`…) while the stack is up: with 56 GiB of GTT → the whole PC freezes.
- 256K context is a ceiling, not a cost: only the actual conversation length slows responses. Filling 256K at prefill takes ~15-20 min on the 780M.
- Home bench on 780M (llama-bench, without MTP): pp2048 ~325 t/s (~255 t/s at 16K depth), tg ~20 t/s.
- Memory-saving alternative (unsloth recipe): `--load-mode mmap --lazy-mode on` → the engram stays on the SSD (~11 GB less RAM), but GPU weights go back through the page cache.

## 🔒 Security

Server runs **without an API key** with shell/write tools enabled and an MCP proxy on `0.0.0.0` (`--allow-unauthenticated-tools`):

- Any machine that can reach port 8080 can drive the tools (shell inside the jail, writes to the working dir) → **trusted LAN only**, never exposed to the Internet (go through a VPN such as Tailscale).
- The built-in WebUI works from the LAN; any web page open in a browser cannot call the server (default origin = localhost, protection stays active even without a key).
