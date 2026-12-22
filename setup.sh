#!/usr/bin/env bash
# GameStory Lab installer: one line brings the stack up and asks once, in one
# line, for each optional cloud key. Enter on every question means "local
# Ollama, no key".
#
# In order it: checks the prerequisites, asks for the keys, writes .env itself
# (mode 0600), starts PostgreSQL with Docker Compose, runs the repository's own
# migration script, offers to install Ollama when it is missing, and starts
# both dev servers in the background. A second run changes nothing it already
# did; --reconfigure re-asks the keys.
#
#   From anywhere (clones into ./GameStory-Lab, then installs):
#     bash <(curl -fsSL https://raw.githubusercontent.com/simongonzalezdc/GameStory-Lab/main/setup.sh)
#
#   Inside a checkout:
#     ./setup.sh [--dir PATH] [--ref BRANCH | TAG | SHA] [--reconfigure]
#     ./setup.sh stop        stop the dev servers (PostgreSQL keeps running)
#     ./setup.sh --help
#
# Needs: bash 3.2+, git, Node.js 22+, npm, Docker with Compose, curl.
# No key is ever printed; unset providers stay empty in .env.

set -euo pipefail

REPO_URL="https://github.com/simongonzalezdc/GameStory-Lab.git"
DEFAULT_DIR="GameStory-Lab"
REF="main"
TARGET_DIR=""
RECONFIGURE=0
MODE="install"
SERVER_TIMEOUT=180

# Must match docker-compose.yml (the compose file hardcodes these).
PG_USER="gamestory"
PG_PASS_LOCAL="gamestory_dev_password"
PG_DB="gamestory"
PG_PORT="5432"
PG_CONTAINER="gamestory-postgres"

# Optional cloud providers: name in .env, question label, value typed by the user.
SLOT_NAMES=(MINIMAX_API_KEY GLM_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY)
SLOT_LABELS=(
  "MiniMax API key (primary cloud provider)"
  "GLM (Zhipu) API key"
  "OpenRouter API key"
  "Google Gemini API key"
)
SLOT_VALS=("" "" "" "")

REPO_ROOT=""
ENV_FILE=""
STATE_DIR=""
PIDFILE=""
LOGFILE=""
BACKEND_PORT="3001"
COMPOSE=""

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
ok()   { printf '   %s\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf 'setup.sh: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
GameStory Lab installer

Usage:
  setup.sh [--dir PATH] [--ref BRANCH | TAG | SHA] [--reconfigure]   install
  setup.sh stop                                                     stop the dev servers
  setup.sh --help                                                   this text

Options:
  --dir PATH        where to clone when run outside a checkout (default: ./GameStory-Lab)
  --ref REV         branch, tag or commit to clone (default: main)
  --reconfigure     re-ask the keys; Enter keeps the current one (the old .env is kept as .env.previous)

What it asks, once each, one line with a default:
  <provider> API key ... Enter = local Ollama, no key      (four providers; nothing is printed back)
  Ollama is not installed. Install it locally now? [Y/n]   (only when Ollama is missing)
USAGE
}

# Read one line from the terminal into REPLY (never from a pipe: the keys must not be echoed).
ask() {
  local silent="${2:-}"
  printf '%s' "$1"
  if [ "$silent" = "silent" ]; then
    IFS= read -r -s REPLY </dev/tty || { printf '\n'; die "no answer read (end of input) — nothing more was changed"; }
    printf '\n'
  else
    IFS= read -r REPLY </dev/tty || die "no answer read (end of input) — nothing more was changed"
  fi
  REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
  REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
}

# Value of NAME in an env file (empty when absent).
getenv() {
  local line
  line=$(grep -E "^$1=" "$2" 2>/dev/null | tail -n 1 || true)
  printf '%s' "${line#*=}"
}

# Append NAME=value to the .env being written; a value goes through %s, never through a format string.
put() {
  printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"
}

# A pasted value must be a single token made of the characters real keys use.
valid_value() {
  local bad='[^A-Za-z0-9._~-]'
  [ -n "$1" ] && [ "${#1}" -le 512 ] && ! [[ "$1" =~ $bad ]]
}

in_repo_root() {
  [ -f package.json ] && [ -f docker-compose.yml ] && grep -q '"name": "gamestory-lab"' package.json
}

locate_checkout() {
  if in_repo_root; then
    REPO_ROOT="$PWD"
    ok "Using the checkout at $REPO_ROOT"
    return 0
  fi
  local dest="${TARGET_DIR:-$DEFAULT_DIR}"
  case "$dest" in
    /*) ;;
    *) dest="$PWD/$dest" ;;
  esac
  if [ -e "$dest" ]; then
    die "'$dest' already exists — run ./setup.sh inside it, or pass --dir elsewhere"
  fi
  step "Cloning GameStory Lab into $dest (ref: $REF)"
  git clone -q "$REPO_URL" "$dest"
  if [ "$REF" != "main" ]; then
    git -C "$dest" checkout -q "$REF" || die "ref '$REF' was not found in the repository"
  fi
  REPO_ROOT="$dest"
}

check_prerequisites() {
  step "Checking prerequisites"
  local missing=0
  command -v git   >/dev/null 2>&1 || { ok "git: MISSING — https://git-scm.com/downloads"; missing=1; }
  command -v node  >/dev/null 2>&1 || { ok "node: MISSING — https://nodejs.org (22 or newer)"; missing=1; }
  command -v npm   >/dev/null 2>&1 || { ok "npm: MISSING — comes with Node.js"; missing=1; }
  command -v curl  >/dev/null 2>&1 || { ok "curl: MISSING — https://curl.se"; missing=1; }
  command -v docker >/dev/null 2>&1 || { ok "docker: MISSING — https://docs.docker.com/get-docker/"; missing=1; }
  [ "$missing" -eq 0 ] || die "install what is marked MISSING above, then run this again"
  if ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)'; then
    die "Node.js 22 or newer is required (found $(node --version)) — https://nodejs.org"
  fi
  ok "node $(node --version), npm $(npm --version), git $(git --version | awk '{print $3}')"
  if ! docker info >/dev/null 2>&1; then
    die "Docker is not running — start Docker (Desktop or the docker service), then run this again"
  fi
  ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '(server version unreadable)')"
  if docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE="docker-compose"
  else
    die "Docker Compose is not installed — https://docs.docker.com/compose/install/"
  fi
  ok "$COMPOSE $($COMPOSE version --short 2>/dev/null || $COMPOSE version | head -n 1)"
}

ask_keys() {
  local i name label current
  for i in "${!SLOT_NAMES[@]}"; do
    name="${SLOT_NAMES[$i]}"
    label="${SLOT_LABELS[$i]}"
    current=$(getenv "$name" "$ENV_FILE")
    while :; do
      if [ -n "$current" ]; then
        ask "$label — Enter keeps the current one, or paste a new one: " silent
        if [ -z "$REPLY" ]; then SLOT_VALS[i]="$current"; ok "$label: kept"; break; fi
      else
        ask "$label — Enter = local Ollama, no key: " silent
        if [ -z "$REPLY" ]; then SLOT_VALS[i]=""; ok "$label: local Ollama, no key"; break; fi
      fi
      if valid_value "$REPLY"; then
        SLOT_VALS[i]="$REPLY"
        ok "$label: set"
        break
      fi
      info "That does not look like a key (letters, digits, . _ - ~ only) — try again, or press Enter for no key"
    done
  done
}

write_env_file() {
  local i
  if [ -f "$ENV_FILE" ]; then
    cp -p "$ENV_FILE" "$ENV_FILE.previous"
    chmod 600 "$ENV_FILE.previous"
  fi
  ( umask 077; : >"$ENV_FILE" )
  chmod 600 "$ENV_FILE"
  {
    printf '# Written by setup.sh on %s. Enter on every question = local Ollama, no key.\n' "$(date -u +%Y-%m-%d)"
    printf '# Re-ask the keys: ./setup.sh --reconfigure.  Reference for every option: .env.example\n'
    printf '# Database: the PostgreSQL service in docker-compose.yml.\n'
    printf 'DATABASE_URL=postgresql://%s:%s@localhost:%s/%s\n' "$PG_USER" "$PG_PASS_LOCAL" "$PG_PORT" "$PG_DB"
    printf '\n# Optional cloud providers — empty means not configured.\n'
    for i in "${!SLOT_NAMES[@]}"; do
      put "${SLOT_NAMES[$i]}" "${SLOT_VALS[$i]}"
    done
    printf 'MINIMAX_API_BASE_URL=https://api.minimax.io/anthropic\n'
    printf 'GLM_API_BASE_URL=https://open.bigmodel.cn/api/paas/v4\n'
    printf '\n# Local AI (the default when no key is set).\n'
    printf 'OLLAMA_BASE_URL=http://localhost:11434\n'
    printf '\n# Application settings.\n'
    printf 'NODE_ENV=development\n'
    printf 'PORT=%s\n' "$BACKEND_PORT"
    printf 'FRONTEND_URL=http://localhost:5173\n'
    printf 'RATE_LIMIT_MAX=20\n'
    printf 'RATE_LIMIT_WINDOW_MS=60000\n'
    printf 'AI_COST_LIMIT_PER_HOUR_USD=5.00\n'
  } >>"$ENV_FILE"
  ok "wrote $(basename "$ENV_FILE") (mode 600): database URL, $(count_set_providers) of ${#SLOT_NAMES[@]} cloud keys set, app defaults"
}

count_set_providers() {
  local i n=0
  for i in "${!SLOT_VALS[@]}"; do [ -n "${SLOT_VALS[$i]}" ] && n=$((n + 1)); done
  printf '%s' "$n"
}

set_providers_line() {
  local i out="" short=(MiniMax GLM OpenRouter Gemini)
  for i in "${!SLOT_VALS[@]}"; do
    [ -n "${SLOT_VALS[$i]}" ] && out="${out:+$out, }${short[$i]}"
  done
  if [ -z "$out" ]; then out="none (local Ollama)"; fi
  printf '%s' "$out"
}

load_backend_port() {
  local p
  p=$(getenv PORT "$ENV_FILE")
  case "$p" in
    ''|*[!0-9]*) BACKEND_PORT=3001 ;;
    *) BACKEND_PORT="$p" ;;
  esac
}

install_dependencies() {
  step "Installing dependencies (npm ci)"
  npm ci --no-audit --no-fund
}

start_postgres() {
  step "Starting PostgreSQL ($COMPOSE up -d)"
  $COMPOSE up -d
  local i status=""
  for i in $(seq 1 45); do
    status=$(docker inspect --format '{{.State.Health.Status}}' "$PG_CONTAINER" 2>/dev/null || true)
    [ "$status" = "healthy" ] && break
    sleep 2
  done
  if [ "$status" != "healthy" ]; then
    die "PostgreSQL did not become healthy — see: $COMPOSE logs postgres"
  fi
  ok "$PG_CONTAINER is healthy on port $PG_PORT"
}

# The installer applies the repository's migration history without a prompt
# (`migrate deploy`, the root db:deploy script). `db:migrate` is the contributor
# command: it asks for a name whenever schema.prisma differs from the migrations
# and writes a migration folder into the checkout, which an install must not do.
run_migrations() {
  step "Applying the database migrations (npm run db:deploy)"
  npm run db:deploy
  ok "database schema is up to date"
}

ensure_ollama() {
  step "Ollama (local AI, the default when no key is set)"
  if command -v ollama >/dev/null 2>&1; then
    ok "Ollama found ($(ollama --version 2>/dev/null | head -n 1))"
    return 0
  fi
  if [ -f "$STATE_DIR/ollama-skipped" ]; then
    ok "skipped on an earlier run (install it any time: https://ollama.com/download)"
    return 0
  fi
  local tmp
  while :; do
    ask "Ollama is not installed. Install it locally now? [Y/n] (official installer; on Linux it may ask for your password) "
    case "$REPLY" in
      ''|y|Y|yes|YES)
        tmp=$(mktemp "${TMPDIR:-/tmp}/ollama-install.XXXXXX")
        if curl -fsSL -o "$tmp" https://ollama.com/install.sh && sh "$tmp"; then
          ok "Ollama installed — if 'ollama list' fails, start it with: ollama serve"
        else
          info "could not download https://ollama.com/install.sh — install it from https://ollama.com/download"
        fi
        rm -f "$tmp"
        return 0
        ;;
      n|N|no|NO)
        : >"$STATE_DIR/ollama-skipped"
        ok "skipped — local AI stays off until Ollama is installed (https://ollama.com/download)"
        return 0
        ;;
      *)
        info "answer y or n"
        ;;
    esac
  done
}

vite_local_url() {
  local esc
  esc=$(printf '\033')
  sed "s/${esc}\[[0-9;]*m//g" "$1" 2>/dev/null | grep -oE 'Local:[[:space:]]+https?://[^[:space:]]+' | head -n 1 | awk '{print $2}'
}

backend_answers() {
  curl -sf -o /dev/null --max-time 5 "http://localhost:$BACKEND_PORT/health"
}

dev_servers_running() {
  local pid
  [ -f "$PIDFILE" ] || return 1
  pid=$(cat "$PIDFILE" 2>/dev/null || true)
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# The frontend looks for the backend at VITE_API_URL (its built-in default is a different port);
# the installer points it at PORT from .env so the two servers it starts find each other.
write_frontend_api_url() {
  local f="$REPO_ROOT/packages/frontend/.env.local"
  if [ -f "$f" ] && ! head -n 1 "$f" | grep -q 'written by setup.sh'; then
    info "packages/frontend/.env.local exists and was not written by setup.sh — left as is"
    return 0
  fi
  {
    printf '# written by setup.sh: the frontend finds the backend on PORT from .env\n'
    printf 'VITE_API_URL=http://localhost:%s\n' "$BACKEND_PORT"
  } >"$f"
}

start_dev_servers() {
  step "Starting the dev servers (backend on port $BACKEND_PORT, frontend via Vite)"
  if dev_servers_running; then
    ok "already running (pid $(cat "$PIDFILE"))"
    return 0
  fi
  rm -f "$PIDFILE"
  if backend_answers; then
    die "port $BACKEND_PORT already answers (another process) — stop it, then run this again"
  fi
  write_frontend_api_url
  (
    cd "$REPO_ROOT"
    nohup npm run dev >"$LOGFILE" 2>&1 </dev/null &
    echo $! >"$PIDFILE"
  )
  local i fe_url=""
  for i in $(seq 1 "$SERVER_TIMEOUT"); do
    if [ -z "$fe_url" ]; then fe_url=$(vite_local_url "$LOGFILE"); fi
    if backend_answers && [ -n "$fe_url" ] && curl -sf -o /dev/null --max-time 5 "$fe_url"; then
      ok "backend  http://localhost:$BACKEND_PORT  (health: http://localhost:$BACKEND_PORT/health)"
      ok "frontend $fe_url"
      ok "logs: ${LOGFILE#"$REPO_ROOT"/}   stop: ./setup.sh stop"
      return 0
    fi
    if ! kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then break; fi
    sleep 1
  done
  printf '\n--- last lines of %s ---\n' "${LOGFILE#"$REPO_ROOT"/}" >&2
  tail -n 40 "$LOGFILE" >&2 || true
  die "the dev servers did not answer within ${SERVER_TIMEOUT}s"
}

stop_dev_servers() {
  local pid i
  if ! dev_servers_running; then
    rm -f "$PIDFILE"
    ok "no dev servers recorded as running by setup.sh (PostgreSQL keeps running: $COMPOSE stop postgres)"
    return 0
  fi
  pid=$(cat "$PIDFILE")
  kill "$pid" 2>/dev/null || true
  for i in $(seq 1 50); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  if kill -0 "$pid" 2>/dev/null; then
    die "pid $pid did not stop — stop it by hand: kill $pid"
  fi
  rm -f "$PIDFILE"
  ok "dev servers stopped (PostgreSQL keeps running: $COMPOSE stop postgres)"
}

print_summary() {
  local fe_url
  fe_url=$(vite_local_url "$LOGFILE" || true)
  printf '\nGameStory Lab is up\n'
  printf '  frontend  %s\n' "${fe_url:-http://localhost:5173/}"
  printf '  backend   http://localhost:%s  (health: /health)\n' "$BACKEND_PORT"
  printf '  AI        cloud keys set: %s\n' "$(set_providers_line)"
  printf '  logs      %s    stop: ./setup.sh stop\n' "${LOGFILE#"$REPO_ROOT"/}"
  if [ "$(count_set_providers)" -eq 0 ]; then
    printf '  next      generation needs a provider: pull an Ollama model (ollama pull qwen3:30b-a3b) or add a key (./setup.sh --reconfigure)\n'
  fi
}

main() {
  local arg
  while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
      --dir)         [ $# -ge 2 ] || die "--dir needs a path"; TARGET_DIR="$2"; shift 2 ;;
      --dir=*)       TARGET_DIR="${arg#--dir=}"; shift ;;
      --ref)         [ $# -ge 2 ] || die "--ref needs a branch, tag or commit"; REF="$2"; shift 2 ;;
      --ref=*)       REF="${arg#--ref=}"; shift ;;
      --reconfigure) RECONFIGURE=1; shift ;;
      stop)          MODE="stop"; shift ;;
      -h|--help)     usage; exit 0 ;;
      *)             usage >&2; die "unknown argument: $arg" ;;
    esac
  done

  locate_checkout
  cd "$REPO_ROOT"
  ENV_FILE="$REPO_ROOT/.env"
  STATE_DIR="$REPO_ROOT/.gamestory"
  mkdir -p "$STATE_DIR"
  PIDFILE="$STATE_DIR/dev.pid"
  LOGFILE="$STATE_DIR/dev.log"
  [ -f "$ENV_FILE" ] && load_backend_port

  if [ "$MODE" = "stop" ]; then
    check_prerequisites_stop
    stop_dev_servers
    exit 0
  fi

  check_prerequisites
  step "Configuration (.env)"
  if [ -f "$ENV_FILE" ] && [ "$RECONFIGURE" -eq 0 ]; then
    for i in "${!SLOT_NAMES[@]}"; do SLOT_VALS[i]=$(getenv "${SLOT_NAMES[$i]}" "$ENV_FILE"); done
    ok "keeping the existing .env (./setup.sh --reconfigure re-asks the keys)"
  else
    ask_keys
    write_env_file
  fi

  install_dependencies
  start_postgres
  run_migrations
  ensure_ollama
  start_dev_servers
  print_summary
}

# `stop` only needs Docker Compose to be named in its messages.
check_prerequisites_stop() {
  if docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"; else COMPOSE="docker-compose"; fi
}

main "$@"
