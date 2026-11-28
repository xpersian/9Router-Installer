#!/usr/bin/env bash
set -euo pipefail

# =============================================================
# 9router — VPS Installer / Updater (Ubuntu/Debian)
#
# Usage:
#   sudo bash 9router-npm-script.sh                  interactive menu
#   sudo bash 9router-npm-script.sh install|update   smart install/update
#   sudo bash 9router-npm-script.sh uninstall        remove 9router
#   sudo bash 9router-npm-script.sh --auto-update    enable daily auto-update
#   sudo bash 9router-npm-script.sh --no-auto-update disable auto-update
#
# On install, the script copies itself to /usr/local/sbin/9router,
# so afterwards you can simply run:  sudo 9router
#
# NOTE: the repo's own "npm start" hardcodes --port 20127, so we
# launch custom-server.js directly with the chosen port instead.
# =============================================================

APP_NAME="9router"
APP_DIR="/opt/9router"
DATA_DIR="/var/lib/9router"
REPO="https://github.com/decolua/9router.git"
CLOUD_URL="https://9router.com"
ENV_FILE="$APP_DIR/.env"
ECO_FILE="$APP_DIR/ecosystem.config.js"
SELF_INSTALL_PATH="/usr/local/sbin/9router"
CRON_FILE="/etc/cron.d/9router-update"
UPDATE_LOG="/var/log/9router-update.log"
SWAP_FILE="/swapfile_temp"
CRON_TIME="45 4"   # auto-update daily at 04:45

# ---------- Colors ----------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
info()  { echo -e "${GREEN}[+]${NC} $1"; }
warn()  { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[x]${NC} $1"; exit 1; }

[[ $EUID -eq 0 ]] || error "Please run this script with sudo."

# Read from /dev/tty when available so `curl ... | sudo bash` works interactively
prompt_input() {
  local prompt_msg="$1"
  local var_name="$2"
  local input_val=""
  if [[ -r /dev/tty ]]; then
    read -rp "$prompt_msg" input_val < /dev/tty
  else
    read -rp "$prompt_msg" input_val
  fi
  printf -v "$var_name" '%s' "$input_val"
}

# ---------- Helpers ----------
get_env() {  # get_env KEY -> value from $ENV_FILE (quotes stripped)
  [[ -f "$ENV_FILE" ]] || return 0
  local line val
  line="$(grep -E "^${1}=" "$ENV_FILE" | head -n 1 || true)"
  [[ -n "$line" ]] || return 0
  val="${line#*=}"
  if [[ "$val" == \"*\" && "$val" == *\" ]]; then
    val="${val:1:${#val}-2}"
  elif [[ "$val" == \'*\' && "$val" == *\' ]]; then
    val="${val:1:${#val}-2}"
  fi
  printf '%s' "$val"
}

escape_js_single() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\'/\\\'}"
  printf '%s' "$s"
}

self_install() {  # copy this script to /usr/local/sbin/9router
  local src
  src="$(readlink -f "${BASH_SOURCE[0]}")"
  if [[ -f "$src" && "$src" != "$SELF_INSTALL_PATH" ]]; then
    cp "$src" "$SELF_INSTALL_PATH"
    chmod 755 "$SELF_INSTALL_PATH"
  fi
}

create_temp_swap() {  # build is memory hungry on small VPSes
  local total_mem_mb swap_mb
  total_mem_mb="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
  if (( total_mem_mb < 2048 )) && ! swapon --show 2>/dev/null | grep -q "$SWAP_FILE"; then
    swap_mb=$(( total_mem_mb < 1024 ? 4096 : 2048 ))
    info "Low RAM (${total_mem_mb}MB); creating temporary ${swap_mb}MB swap for the build ..."
    rm -f "$SWAP_FILE"
    fallocate -l "${swap_mb}M" "$SWAP_FILE"
    chmod 600 "$SWAP_FILE"
    mkswap "$SWAP_FILE" >/dev/null
    swapon "$SWAP_FILE"
  fi
}

remove_temp_swap() {
  if swapon --show 2>/dev/null | grep -q "$SWAP_FILE"; then
    swapoff "$SWAP_FILE" || true
  fi
  if [[ -f "$SWAP_FILE" ]]; then
    rm -f "$SWAP_FILE"
    info "Temporary swap removed."
  fi
}

cleanup_on_exit() {
  remove_temp_swap
}
trap cleanup_on_exit EXIT

# ---------- Node.js 22.x + npm ----------
node_ok() {
  command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 \
    && (( $(node -p 'Number(process.versions.node.split(".")[0])') >= 22 ))
}

ensure_node22() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get purge -y -qq nodejs npm >/dev/null 2>&1 || true
  apt-get autoremove -y -qq >/dev/null 2>&1 || true
  if curl -fsSL https://deb.nodesource.com/setup_22.x | bash - ; then
    apt-get install -y -qq nodejs
  else
    warn "NodeSource setup failed; trying distro packages."
    apt-get install -y -qq nodejs npm
  fi
}

ensure_recent_node() {
  if node_ok; then
    info "Node.js $(node -v) + npm $(npm -v) already installed and recent."
  else
    info "Installing/upgrading to the latest Node.js 22.x (required by Next.js 16) ..."
    ensure_node22
  fi
  hash -r
  command -v node >/dev/null 2>&1 || error "Node.js installation failed."
  command -v npm  >/dev/null 2>&1 || error "npm installation failed."

  local node_major node_minor
  node_major="$(node -p 'Number(process.versions.node.split(".")[0])')"
  node_minor="$(node -p 'Number(process.versions.node.split(".")[1])')"
  (( node_major > 20 || ( node_major == 20 && node_minor >= 9 ) )) \
    || error "Node.js >= 20.9 required by Next.js 16 (found: $(node -v))."
  info "Node.js: $(node -v) | npm: $(npm -v)"
}

ensure_pm2() {
  if ! command -v pm2 >/dev/null 2>&1 || ! pm2 -v >/dev/null 2>&1; then
    info "Installing PM2 ..."
    npm install -g pm2 --no-audit --no-fund
  fi
}

fetch_source() {
  command -v git >/dev/null 2>&1 || {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq git
  }

  if [[ -d "$APP_DIR/.git" ]]; then
    info "Updating source in $APP_DIR ..."
    git -C "$APP_DIR" fetch --all --prune
    local default_branch
    default_branch="$(git -C "$APP_DIR" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@' || true)"
    default_branch="${default_branch:-main}"
    git -C "$APP_DIR" checkout -B "$default_branch" "origin/$default_branch"
    git -C "$APP_DIR" reset --hard "origin/$default_branch"
  else
    info "Cloning repository ..."
    rm -rf "$APP_DIR"
    git clone "$REPO" "$APP_DIR"
  fi
}

build_app() {
  cd "$APP_DIR"
  # devDependencies (tailwind/postcss etc.) are required for Next.js build
  unset NODE_ENV
  info "Installing dependencies (npm ci / npm install) ..."
  if [[ -f package-lock.json ]]; then
    npm ci --include=dev --no-audit --no-fund || npm install --include=dev --no-audit --no-fund
  else
    npm install --include=dev --no-audit --no-fund
  fi

  info "Building project (npm run build) ..."
  create_temp_swap
  MAKEFLAGS="-j1" NODE_OPTIONS="--max-old-space-size=2048" npm run build
  remove_temp_swap
}

write_env() {
  cat > "$ENV_FILE" <<EOF
JWT_SECRET="$JWT_SECRET"
INITIAL_PASSWORD="$INITIAL_PASSWORD"
DATA_DIR="$DATA_DIR"
PORT="$PORT"
HOSTNAME="0.0.0.0"
NODE_ENV="production"
NEXT_PUBLIC_BASE_URL="$BASE_URL"
NEXT_PUBLIC_CLOUD_URL="$CLOUD_URL"
API_KEY_SECRET="$API_KEY_SECRET"
MACHINE_ID_SALT="$MACHINE_ID_SALT"
EOF
  chmod 600 "$ENV_FILE"
}

write_ecosystem() {
  local e_app_dir e_data_dir e_jwt e_pass e_base e_cloud e_api e_salt
  e_app_dir="$(escape_js_single "$APP_DIR")"
  e_data_dir="$(escape_js_single "$DATA_DIR")"
  e_jwt="$(escape_js_single "$JWT_SECRET")"
  e_pass="$(escape_js_single "$INITIAL_PASSWORD")"
  e_base="$(escape_js_single "$BASE_URL")"
  e_cloud="$(escape_js_single "$CLOUD_URL")"
  e_api="$(escape_js_single "$API_KEY_SECRET")"
  e_salt="$(escape_js_single "$MACHINE_ID_SALT")"

  cat > "$ECO_FILE" <<EOF
module.exports = {
  apps: [{
    name: '$APP_NAME',
    cwd: '$e_app_dir',
    script: 'node',
    args: 'custom-server.js --port $PORT',
    env: {
      NODE_ENV: 'production',
      PORT: '$PORT',
      HOSTNAME: '0.0.0.0',
      DATA_DIR: '$e_data_dir',
      JWT_SECRET: '$e_jwt',
      INITIAL_PASSWORD: '$e_pass',
      NEXT_PUBLIC_BASE_URL: '$e_base',
      NEXT_PUBLIC_CLOUD_URL: '$e_cloud',
      API_KEY_SECRET: '$e_api',
      MACHINE_ID_SALT: '$e_salt',
    },
  }],
};
EOF
  chmod 600 "$ECO_FILE"
}

start_app() {
  ensure_pm2
  pm2 delete "$APP_NAME" >/dev/null 2>&1 || true
  pm2 start "$ECO_FILE"
  pm2 save
}

verify_port() {
  sleep 3
  if command -v ss >/dev/null 2>&1 && ss -tln 2>/dev/null | grep -Eq "[:.]${PORT}([[:space:]]|$)"; then
    info "App is listening on 0.0.0.0:$PORT"
  else
    warn "Nothing detected on port $PORT yet. Check: pm2 logs $APP_NAME"
  fi
}

ensure_secrets() {
  command -v openssl >/dev/null 2>&1 || {
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq openssl
  }
  [[ -n "${JWT_SECRET:-}" ]]      || JWT_SECRET="$(openssl rand -hex 32)"
  [[ -n "${API_KEY_SECRET:-}" ]]  || API_KEY_SECRET="$(openssl rand -hex 32)"
  [[ -n "${MACHINE_ID_SALT:-}" ]] || MACHINE_ID_SALT="$(openssl rand -hex 32)"
}

# =============================================================
# INSTALL / UPDATE (one smart flow)
# =============================================================
main_9router() {
  local is_update=0

  if [[ -f "$ENV_FILE" ]]; then
    info "Existing install found; updating with saved config ..."
    PORT="$(get_env PORT)";                    PORT="${PORT:-20128}"
    BASE_URL="$(get_env NEXT_PUBLIC_BASE_URL)"
    JWT_SECRET="$(get_env JWT_SECRET)"
    INITIAL_PASSWORD="$(get_env INITIAL_PASSWORD)"
    API_KEY_SECRET="$(get_env API_KEY_SECRET)"
    MACHINE_ID_SALT="$(get_env MACHINE_ID_SALT)"
    ensure_secrets
    is_update=1
  else
    prompt_input "Initial admin password (INITIAL_PASSWORD): " INITIAL_PASSWORD
    [[ -n "$INITIAL_PASSWORD" ]] || error "Password cannot be empty."

    local custom_port=""
    prompt_input "Port to listen on (Enter = 20128): " custom_port
    PORT="${custom_port:-20128}"
    [[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || error "Invalid port: $PORT"

    local pub_ip default_url custom_url=""
    pub_ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    default_url="http://${pub_ip:-localhost}:$PORT"
    prompt_input "Public URL for NEXT_PUBLIC_BASE_URL (Enter = $default_url): " custom_url
    BASE_URL="${custom_url:-$default_url}"

    ensure_secrets
  fi

  ensure_recent_node
  fetch_source
  build_app

  mkdir -p "$DATA_DIR"
  chmod 700 "$DATA_DIR"
  write_env
  write_ecosystem

  if (( is_update )); then
    info "Restarting with PM2 on port $PORT ..."
  else
    info "Starting with PM2 on port $PORT ..."
  fi
  start_app

  if (( ! is_update )); then
    pm2 startup systemd -u root --hp /root >/dev/null 2>&1 || pm2 startup >/dev/null 2>&1 || true
    if command -v ufw >/dev/null 2>&1; then
      ufw allow "${PORT}/tcp" >/dev/null 2>&1 || true
      info "Port $PORT opened in ufw."
    else
      warn "ufw not found; make sure port $PORT is reachable."
    fi
  fi

  self_install
  verify_port
  enable_autoupdate

  echo
  if (( is_update )); then
    echo -e "${GREEN}================ Update complete ================${NC}"
  else
    echo -e "${GREEN}================ Installation complete ================${NC}"
  fi
  echo "  Public URL:   $BASE_URL"
  echo "  Port:         $PORT (bound on 0.0.0.0)"
  echo "  Data dir:     $DATA_DIR"
  echo "  Secrets file: $ENV_FILE (keep it safe)"
  echo "  Auto-update:  daily at $CRON_TIME (log: $UPDATE_LOG)"
  echo
  echo "  Update/upgrade anytime: sudo 9router"
  echo "  Disable auto-update:  sudo 9router --no-auto-update"
  if (( ! is_update )); then
    echo
    echo "IMPORTANT: if this VPS runs behind a cloud firewall"
    echo "(AWS/GCP/Hetzner/Oracle security group), also open TCP $PORT there."
  fi
}

# =============================================================
# UNINSTALL
# =============================================================
uninstall_9router() {
  [[ -d "$APP_DIR" || -d "$DATA_DIR" || -f "$SELF_INSTALL_PATH" ]] || error "9router does not appear to be installed."

  local confirm=""
  prompt_input "This will STOP and REMOVE 9router. Continue? [y/N]: " confirm
  [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { info "Cancelled."; exit 0; }

  local port
  port="$(get_env PORT)"

  info "Stopping app ..."
  if command -v pm2 >/dev/null 2>&1; then
    pm2 delete "$APP_NAME" >/dev/null 2>&1 || true
    pm2 save >/dev/null 2>&1 || true
  fi

  info "Removing app directory ($APP_DIR) ..."
  rm -rf "$APP_DIR"

  local deldata=""
  prompt_input "Also DELETE all 9router data in $DATA_DIR? [y/N]: " deldata
  if [[ "$deldata" == "y" || "$deldata" == "Y" ]]; then
    rm -rf "$DATA_DIR"
    info "Data directory removed."
  else
    info "Data directory kept at $DATA_DIR"
  fi

  if command -v ufw >/dev/null 2>&1 && [[ -n "$port" ]]; then
    ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
  fi

  rm -f "$CRON_FILE"
  rm -f "$SELF_INSTALL_PATH"
  rm -f "$UPDATE_LOG"

  echo
  info "9router uninstalled."
}

# =============================================================
# AUTO-UPDATE (daily cron)
# =============================================================
enable_autoupdate() {
  self_install
  cat > "$CRON_FILE" <<EOF
# 9router daily auto-update (edit time here if needed)
$CRON_TIME * * * root $SELF_INSTALL_PATH update >> $UPDATE_LOG 2>&1
EOF
  chmod 644 "$CRON_FILE"
  info "Daily auto-update enabled ($CRON_TIME), log: $UPDATE_LOG"
}

disable_autoupdate() {
  if [[ -f "$CRON_FILE" ]]; then
    rm -f "$CRON_FILE"
    info "Auto-update disabled."
  else
    info "Auto-update was not enabled."
  fi
}

# =============================================================
# MODE SELECTION
# =============================================================
MODE=""
if [[ -z "${1:-}" ]]; then
  if [[ -t 0 || -r /dev/tty ]]; then
    echo "=== 9router Manager ==="
    echo "  1) Install / Update (smart)"
    echo "  2) Uninstall"
    CHOICE=""
    prompt_input "Select [1-2]: " CHOICE
    case "$CHOICE" in
      1) MODE="main" ;;
      2) MODE="uninstall" ;;
      *) error "Invalid choice." ;;
    esac
  else
    MODE="main"
  fi
else
  case "$1" in
    install|-i|--install|update|-u|--update) MODE="main" ;;
    uninstall|remove|-r|--remove)            MODE="uninstall" ;;
    --auto-update)                           MODE="autoupdate" ;;
    --no-auto-update)                        MODE="noautoupdate" ;;
    *) error "Unknown option: $1 (use: install | update | uninstall | --auto-update | --no-auto-update)" ;;
  esac
fi

case "$MODE" in
  main)         main_9router ;;
  uninstall)    uninstall_9router ;;
  autoupdate)   enable_autoupdate ;;
  noautoupdate) disable_autoupdate ;;
esac
