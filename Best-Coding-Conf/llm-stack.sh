#!/bin/bash
# Orchestrateur : (re)lance le serveur chat dans le distrobox et vérifie sa santé.
# Le TÉLÉCHARGEMENT du modèle est géré par start-llm.sh lui-même (download-if-missing).
# Chat = Qwen4-35B-A3B (MoE Qwen, unsloth UD-Q4_K_XL, multimodal). Plus de serveur FIM.
# Tous les chemins dérivent de $HOME → aucun chemin machine en dur.
set -u

LOGDIR="$HOME/llm-logs"
mkdir -p "$LOGDIR"

CONTAINER="llm"
# $HOME est partagé host<->distrobox : aucun utilisateur codé en dur, le chemin est correct sur toute machine.
MAIN_SCRIPT="$HOME/start-llm.sh"

# --- Alias : DOIT correspondre à --alias dans start-llm.sh ---------------------
CHAT_ALIAS="qwen4-35b-a3b"
CHAT_PORT=8080
# ------------------------------------------------------------------------------

cmd="${1:-start}"

# Lancé depuis le host ou depuis le distrobox ? (podman crée /run/.containerenv,
# distrobox exporte CONTAINER_ID). Dans le box, la commande `distrobox` n'existe pas :
# on lance alors directement, sans `distrobox enter`.
if [ -f /run/.containerenv ] || [ -n "${CONTAINER_ID:-}" ]; then
  IN_BOX=1
else
  IN_BOX=0
fi

# Exécute une commande dans le distrobox (directement si on y est déjà).
box() {
  if [ "$IN_BOX" = 1 ]; then "$@"; else distrobox enter "$CONTAINER" -- "$@"; fi
}

stop_all() {
  echo "⏹  Arrêt du serveur..."
  box pkill -f "llama-server" </dev/null 2>/dev/null || true
  sleep 2
  box pkill -9 -f "llama-server" </dev/null 2>/dev/null || true
  rm -f "$LOGDIR"/*.pid
  echo "✅ Arrêté"
}

wait_ready() {
  local port=$1 timeout=$2 label=$3 pidfile=${4:-}
  echo -n "    Attente $label (port $port)"
  local i=0
  while true; do
    if curl -sf "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
      echo " — prêt en ${i}s ✅"
      return 0
    fi
    # si le process détaché est mort -> vrai échec, on n'attend pas pour rien
    if [ -n "$pidfile" ] && [ -f "$pidfile" ] && ! kill -0 "$(cat "$pidfile")" 2>/dev/null; then
      echo " ❌ process terminé (voir log)"
      return 1
    fi
    i=$((i+1))
    if [ "$i" -ge "$timeout" ]; then
      echo " ❌ timeout"
      return 1
    fi
    echo -n "."
    sleep 1
  done
}

# Lance un script dans le distrobox, totalement détaché du terminal.
launch_detached() {
  local script=$1 logfile=$2 pidfile=$3
  if [ "$IN_BOX" = 1 ]; then
    setsid nohup bash "$script" </dev/null >"$logfile" 2>&1 &
  else
    setsid nohup distrobox enter "$CONTAINER" -- bash "$script" </dev/null >"$logfile" 2>&1 &
  fi
  echo $! > "$pidfile"
  disown
}

warmup_chat() {
  local prompt="Explique en quelques phrases comment fonctionne une file de priorite basee sur un tas binaire, avec la complexite de insert et pop."
  echo "🌡  Warmup chat ($CHAT_ALIAS) ..."
  if curl -sf "http://127.0.0.1:$CHAT_PORT/v1/chat/completions" \
       -H "Content-Type: application/json" \
       -d "{\"model\":\"$CHAT_ALIAS\",\"messages\":[{\"role\":\"user\",\"content\":\"$prompt\"}],\"max_tokens\":64,\"stream\":false}" \
       >/dev/null 2>&1; then
    echo "🌡  Warmup chat terminé ✅"
  else
    echo "🌡  Warmup chat échoué (serveur pas prêt ?) ⚠"
  fi
}

start_all() {
  echo "═══ Stack LLM — Qwen4-35B-A3B (chat) ═══"

  if [ "$IN_BOX" = 1 ]; then
    echo "📦 [1/2] déjà dans le distrobox $CONTAINER — lancement direct"
  else
    echo "📦 [1/2] podman start $CONTAINER"
    podman start "$CONTAINER" </dev/null >/dev/null 2>&1 || true
  fi

  echo "🧠 [2/2] Qwen4-35B-A3B sur :$CHAT_PORT (download auto si absent)..."
  launch_detached "$MAIN_SCRIPT" "$LOGDIR/main.log" "$LOGDIR/main.pid"
  # timeout très large : couvre un 1er download complet (~36 Go + mmproj). Sans risque :
  # wait_ready sort tout de suite si le process meurt. Démarrages suivants : lecture des
  # ~36 Go depuis le disque (--load-mode none) -> quelques dizaines de secondes.
  wait_ready "$CHAT_PORT" 7200 "chat" "$LOGDIR/main.pid" || return 1

  # Warmup détaché : ne bloque pas, ne pollue pas l'écran.
  setsid bash -c "$(declare -f warmup_chat); \
    CHAT_ALIAS='$CHAT_ALIAS' CHAT_PORT='$CHAT_PORT'; \
    warmup_chat" </dev/null >>"$LOGDIR/warmup.log" 2>&1 &
  disown
  echo "🌡  Warmup lancé en arrière-plan (voir $LOGDIR/warmup.log)"

  echo "═══ Stack prête ═══"
}

status() {
  if curl -sf "http://127.0.0.1:$CHAT_PORT/health" >/dev/null 2>&1; then
    echo "  ✅ chat ($CHAT_ALIAS) port $CHAT_PORT"
  else
    echo "  ❌ chat ($CHAT_ALIAS) port $CHAT_PORT"
  fi
}

case "$cmd" in
  start)   start_all ;;
  stop)    stop_all ;;
  restart) stop_all; sleep 2; start_all ;;
  status)  status ;;
  logs)    tail -F "$LOGDIR"/main.log ;;
  warmup)  warmup_chat ;;
  *)       echo "Usage: $0 {start|stop|restart|status|logs|warmup}"; exit 1 ;;
esac
