#!/bin/bash
# Serveur CHAT Qwen4-35B-A3B (MoE Qwen, 35B total / ~3.8B actifs + table n-gram "engram" ~20B,
# multimodal texte+image+vidéo, contexte natif 1M) — jail bubblewrap, imbriqué dans distrobox
# Fedora (podman rootless) / Bazzite.
# Quant : unsloth UD-Q4_K_XL (~36 Go à télécharger, tête MTP intégrée au GGUF, mmproj auto).
# ⚠ llama.cpp récent obligatoire (support Qwen4 : ggml-org/llama.cpp#33626 et suivantes).
# Template de chat Jinja embarqué dans le GGUF -> --jinja.
# Modèle de raisonnement : niveau via --reasoning-effort (xhigh|high|low|off — PAS de "medium").
#   off = pas de réflexion, low = rapide, high = défaut officiel, xhigh = tâches dures (lent).
# DOWNLOAD-IF-MISSING via llama-server lui-même (-hf) : pas de CLI huggingface, pas de pip.
#   Le jail ne fait PAS --unshare-net -> réseau du host dispo dedans, donc -hf télécharge
#   directement. Cache llama.cpp redirigé vers $WORK_DIR (seul chemin bind en écriture).
# MCP distant (searxng-mcp) branché via la WebUI : nécessite --ui-mcp-proxy (dernière ligne).
# SÉCURITÉ / ACCÈS DISTANT (SANS clé API) : --tools (dont exec_shell_command / write_file)
#   + proxy MCP sur 0.0.0.0 -> llama-server refuse de démarrer sans clé, sauf avec
#   --allow-unauthenticated-tools (réservé aux réseaux de confiance). ⚠ Toute machine qui
#   joint le port 8080 peut piloter les outils (shell dans le jail, écriture dans $WORK_DIR) :
#   LAN de confiance uniquement, jamais exposé sur Internet (passer par un VPN type Tailscale).
#   Pas de --cors-origins : avec --tools, le défaut est "localhost" = même origine seulement.
#   La WebUI intégrée marche depuis le LAN, et une page web quelconque ouverte dans un
#   navigateur ne peut pas appeler le serveur (protection qui reste active sans clé).
# ÉCRITURES : uniquement $WORK_DIR. LECTURES : $WORK_DIR (rw) + runtime ro.
# Nested podman : /proc bindé, pas d'unshare-pid → sinon "Can't mount proc: Operation not permitted".
#
# ── MÉMOIRE (iGPU/UMA 780M, 64 Go, GTT 56 Gio) ────────────────────────────────
#   "VRAM" = RAM système (GTT). Le modèle se répartit en trois blocs :
#     - poids principaux + tête MTP (~24,7 Go)            -> GPU (-ngl 99)
#     - engram = table n-gram per_layer_token_embd (~11,5 Go, IQ4_NL) -> CPU (-ot ...=CPU)
#       Chaque token n'en lit que 16 lignes : aucun intérêt à la mettre en GTT.
#     - mmproj vision (~1 Go)                             -> GPU
#   --load-mode none (ancien --no-mmap) : on garde le fix anti double comptage
#   (page cache + buffer Vulkan). Contrepartie : l'engram est lu entièrement en RAM.
#   Total au pire ≈ 45-48 Go (poids + engram + KV + buffers + cache-ram) : OK sur 64 Go.
#   ALTERNATIVE (recette unsloth) : remplacer "--load-mode none" par
#   "--load-mode mmap --lazy-mode on" -> l'engram reste sur le SSD et n'est lu qu'à la
#   demande (~11 Go de RAM en moins), mais les poids GPU repassent par le page cache.
#   ⚠ GTT à 56 Gio : le GPU peut prendre presque toute la RAM. JAMAIS de 2e instance du
#   modèle (llama-bench, llama-cli...) pendant que la stack tourne -> gel complet du PC.
#
#   KV CACHE : seules 10 couches sur 40 en ont un (Qwen Sparse Attention, 2 têtes KV) ;
#   les 30 autres sont du Gated DeltaNet (état de taille fixe).
#   q8_0 : ~10,6 Kio/token -> 256k ≈ 2,7 Gio (mesuré sur 4090), + peut-être ~1,3 Gio de
#   clés d'indexer selon le stockage. Qualité ≈ f16 (KLD quasi nul dans les tests publics).
#   Bench maison 780M (llama-bench, sans MTP) : f16 et q8_0 identiques à ±1 %
#     pp2048 ~325 t/s (~255 t/s à 16k de profondeur), tg ~20 t/s (~19 t/s à 16k).
#   La taille de --ctx-size ne ralentit PAS les réponses : seul le nombre de tokens
#   réellement dans la conversation compte. 256k = plafond, pas un coût.
#   Remplir 256k au prefill prend ~15-20 min sur la 780M : inutile d'aller au-delà.
#   GDN = état récurrent -> --ctx-checkpoints : un checkpoint ≈ 60 Mo (estimation,
#   30 couches GDN). 8 checkpoints ≈ 0,5 Go pour bien réutiliser le prompt entre les tours
#   (le template garde la réflexion précédente -> préfixe stable).
#   --cache-ram reste borné (valeur positive) par principe.
# ──────────────────────────────────────────────────────────────────────────────
# Tous les chemins dérivent de $HOME → aucun chemin machine en dur.
set -euo pipefail

command -v bwrap >/dev/null || { echo "bwrap absent : sudo dnf install -y bubblewrap"; exit 1; }

export AMD_VULKAN_ICD=RADV
export RADV_PERFTEST=gpl
export RADV_DEBUG=zerovram
export GGML_VK_ALLOW_SYSMEM_FALLBACK=1
export OMP_NUM_THREADS=8
export GOMP_CPU_AFFINITY="0-7"

# $HOME est partagé host<->distrobox : aucun utilisateur codé en dur, le chemin est correct sur toute machine.
WORK_DIR="$HOME/All/llm-working-dir"
SLOT_DIR="$WORK_DIR/.slots"
export MESA_SHADER_CACHE_DIR="$WORK_DIR/.mesa_cache"
export MESA_SHADER_CACHE_MAX_SIZE="4G"

# Cache des modèles téléchargés par llama-server (-hf). Doit être inscriptible ET bind dans le jail.
export LLAMA_CACHE="$WORK_DIR/.llama-cache"

mkdir -p "$WORK_DIR" "$SLOT_DIR" "$MESA_SHADER_CACHE_DIR" "$LLAMA_CACHE"

LLAMA_DIR="$HOME/llama.cpp/build"                       # binaire + libs (ro)

# ── Modèle : Qwen4-35B-A3B, quant dynamique unsloth UD-Q4_K_XL (~36 Go, 2 fichiers + mmproj).
#    Pourquoi pas ggml-org/Qwen4-35B-A3B-GGUF:Q4_K_M (~33 Go) ? Il marche aussi, mais
#    UD-Q4_K_XL embarque la tête MTP dans le GGUF (pas de fichier draft séparé) et unsloth
#    publie la recette llama.cpp complète + mesures (≈ BF16 sur leurs benchs).
#    Plus précis : UD-Q5_K_M (~27 Go GPU + engram Q5_1 ~15 Go) si la mémoire le permet. ──
HF_MODEL="unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_XL"

# Niveau de raisonnement par défaut (surchargeable par requête côté client).
# Valeurs : xhigh | high | low | off. "high" = défaut officiel Qwen.
REASONING_EFFORT="high"

# PAS de `exec` : ce script reste le parent de bwrap et attend sa fin. Avec `exec`, le parent
# de bwrap devenait le processus qui a lancé le script ; lancé depuis le distrobox, c'est
# llm-stack.sh, qui se termine juste après le health-check -> --die-with-parent envoyait
# SIGKILL au serveur (mort silencieuse, rien dans le log).
bwrap \
  --die-with-parent \
  --unshare-user \
  --new-session \
  --bind /proc /proc \
  --dev /dev --dev-bind /dev/dri /dev/dri \
  --ro-bind /sys /sys \
  --tmpfs /tmp \
  --ro-bind /usr /usr \
  --symlink usr/bin /bin \
  --symlink usr/sbin /sbin \
  --symlink usr/lib /lib \
  --symlink usr/lib64 /lib64 \
  --ro-bind /etc /etc \
  --ro-bind "$LLAMA_DIR" "$LLAMA_DIR" \
  --bind "$WORK_DIR" "$WORK_DIR" \
  --chdir "$WORK_DIR" \
  "$LLAMA_DIR/bin/llama-server" \
    -hf "$HF_MODEL" \
    --alias qwen4-35b-a3b \
    -ngl 99 \
    -ot per_layer_token_embd=CPU \
    --load-mode none \
    --ctx-size 262144 \
    --cache-type-k q8_0 --cache-type-v q8_0 \
    --parallel 1 \
    --ctx-checkpoints 8 \
    --cache-ram 4096 \
    --slot-save-path "$SLOT_DIR" \
    -fa on \
    -b 2048 -ub 2048 \
    --threads 8 --threads-batch 8 \
    --spec-type draft-mtp --spec-draft-n-max 2 \
    --host 0.0.0.0 --port 8080 \
    --allow-unauthenticated-tools \
    --jinja \
    --reasoning-effort "$REASONING_EFFORT" \
    --tools read_file,write_file,edit_file,grep_search,file_glob_search,exec_shell_command \
    --temp 1.0 --top-p 0.95 --top-k 20 --min-p 0 --presence-penalty 0 \
    --ui-mcp-proxy \
    --ui-config-file "$WORK_DIR/mcp.json"
# KV q8_0 : le V quantifié exige Flash Attention (-fa on, déjà là).
# Sampling : valeurs officielles Qwen pour le mode thinking. En reasoning_effort=off, Qwen
#   recommande temp 0.7 / top-p 0.8 / top-k 20 / presence-penalty 1.5 (à passer par requête).
# MTP : tête multi-token intégrée au GGUF ; profondeur 2 = défaut recommandé par unsloth
#   (3 et 4 plus lents chez eux). En cas de souci sous Vulkan, retirer la ligne --spec-*.
# Vision : -hf télécharge et charge le mmproj automatiquement (images dans la WebUI).
#   Texte seul : ajouter --no-mmproj (~1 Go de gagné).
# Si --reasoning-effort n'a pas d'effet sur ce template, le remplacer par :
#   --chat-template-kwargs '{"reasoning_effort":"high"}'
# -ub 2048 : meilleur débit en prompt processing ; repasser à 512 si souci de mémoire/stabilité.
# -fa on : si plantage au chargement (attention sparse sous Vulkan), essayer -fa auto.
