# Best Coding Conf

Stack LLM locale pour le coding : **un seul serveur chat** — **Qwen4-35B-A3B** (MoE multimodal), servi par `llama.cpp` (Vulkan) dans un jail **bubblewrap** imbriqué dans la distrobox Fedora `llm` (podman rootless / Bazzite).

## 📦 Composants

| Rôle                                     | Modèle                                            | Alias              | Port | Points clés                                        |
| ---------------------------------------- | ------------------------------------------------- | ------------------ | ---- | -------------------------------------------------- |
| Chat (conversation + vision + outils)    | Qwen4-35B-A3B · unsloth UD-Q4_K_XL (~36 Go)       | `qwen4-35b-a3b`    | 8080 | Contexte 256K, speculative decoding MTP, KV q8_0  |

> ⚠️ Le serveur FIM (autocomplétion Qwen2.5-Coder-3B :8081) des versions précédentes a été **supprimé** : la stack ne fait que du chat.
> ⚠️ Un `llama.cpp` récent est obligatoire (support Qwen4 : ggml-org/llama.cpp#33626 et suivantes). Template de chat Jinja embarqué dans le GGUF → `--jinja`.

## 🚀 Utilisation

Depuis le host **ou** depuis la distrobox (le script se détecte lui-même) :

```bash
bash llm-stack.sh start     # 1er lancement : téléchargement auto du modèle (~36 Go + mmproj), puis warmup en arrière-plan
bash llm-stack.sh status    # ✅ / ❌ sur le port 8080
bash llm-stack.sh stop
bash llm-stack.sh restart
bash llm-stack.sh logs      # tail -F ~/llm-logs/main.log
bash llm-stack.sh warmup    # warmup manuel
```

Logs et pid dans `~/llm-logs/` (`main.log`, `main.pid`, `warmup.log`). L'orchestrateur attend le `/health` du serveur (timeout large : 2 h, pour couvrir un premier téléchargement complet).

## 🗂 Fichiers

| Fichier         | Rôle                                                                                          |
| --------------- | --------------------------------------------------------------------------------------------- |
| `llm-stack.sh`  | Orchestrateur : start/stop/restart/status/logs/warmup, health-check, warmup détaché.           |
| `start-llm.sh`  | Serveur chat : jail bubblewrap + `llama-server`, téléchargement auto du modèle via `-hf`.      |

## ⚙️ Paramètres notables (`start-llm.sh`)

- **Modèle** : `unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL` — la tête MTP est intégrée au GGUF (pas de fichier draft séparé) et le mmproj vision est téléchargé/chargé automatiquement par `-hf` (~1 Go ; `--no-mmproj` pour du texte seul).
- **Raisonnement** : `--reasoning-effort high` par défaut (`xhigh | high | low | off` — PAS de "medium" ; high = défaut officiel Qwen), surchargeable par requête côté client.
- **Spéculatif** : `--spec-type draft-mtp --spec-draft-n-max 2` (profondeur 2 = défaut recommandé par unsloth ; retirer les lignes `--spec-*` en cas de souci Vulkan).
- **Outils activés** : `read_file`, `write_file`, `edit_file`, `grep_search`, `file_glob_search`, `exec_shell_command` (shell exécuté dans le jail).
- **WebUI + MCP** : `--ui-mcp-proxy` + `--ui-config-file .../mcp.json` (ex. SearXNG distant) — à brancher dans l'UI.
- **Écritures** limitées à `~/All/llm-working-dir` ; le reste du système est en lecture seule (jail sans `--unshare-net` : le réseau du host est dispo, ce qui permet le `-hf`).
- **Sampling** (mode thinking) : temp 1.0, top-p 0.95, top-k 20, min-p 0. En `reasoning_effort=off`, Qwen recommande temp 0.7 / top-p 0.8 / top-k 20 / presence-penalty 1.5 (à passer par requête).
- **KV cache** : q8_0 (exige Flash Attention, `-fa on` déjà actif) ; 10 couches sur 40 seulement en ont un (Qwen Sparse Attention), les 30 autres sont du Gated DeltaNet (état de taille fixe) → `--ctx-checkpoints 8` pour réutiliser le prompt entre les tours.

## 🧠 Mémoire (iGPU/UMA 780M · 64 Go · GTT 56 Gio)

| Bloc                                  | Taille         | Où                                                |
| ------------------------------------- | -------------- | ------------------------------------------------- |
| Poids principaux + tête MTP           | ~24,7 Go       | GPU (`-ngl 99`)                                   |
| Engram (table n-gram, IQ4_NL)         | ~11,5 Go       | CPU (`-ot per_layer_token_embd=CPU`)              |
| mmproj vision                         | ~1 Go          | GPU                                               |

Total au pire ≈ 45-48 Go (poids + engram + KV + buffers + cache-ram) : OK sur 64 Go. `--load-mode none` (ancien `--no-mmap`) garde le fix anti double comptage (page cache + buffer Vulkan) ; l'engram est lu entièrement en RAM.

- ⚠️ **Jamais de 2e instance du modèle** (`llama-bench`, `llama-cli`…) pendant que la stack tourne : GTT à 56 Gio → gel complet du PC.
- 256K de contexte = plafond, pas un coût : seule la longueur réelle de la conversation ralentit les réponses. Remplir 256K au prefill prend ~15-20 min sur la 780M.
- Bench maison 780M (llama-bench, sans MTP) : pp2048 ~325 t/s (~255 t/s à 16K de profondeur), tg ~20 t/s.
- Alternative mémoire (recette unsloth) : `--load-mode mmap --lazy-mode on` → l'engram reste sur le SSD (~11 Go de RAM en moins), mais les poids GPU repassent par le page cache.

## 🔒 Sécurité

Serveur **sans clé API** avec outils shell/écriture activés et proxy MCP sur `0.0.0.0` (`--allow-unauthenticated-tools`) :

- Toute machine joignant le port 8080 peut piloter les outils (shell dans le jail, écriture dans le dossier de travail) → **LAN de confiance uniquement**, jamais exposé sur Internet (passer par un VPN type Tailscale).
- La WebUI intégrée marche depuis le LAN ; une page web quelconque ouverte dans un navigateur ne peut pas appeler le serveur (défaut d'origine = localhost, protection active même sans clé).