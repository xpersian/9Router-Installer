#!/usr/bin/env bash
set -euo pipefail

# =============================================================
# 9router — VPS Installer / Updater (Ubuntu/Debian)
#
# Usage (as root / with sudo):
#   sudo bash 9router-npm-script.sh                  interactive menu
#   sudo bash 9router-npm-script.sh install          install, or full rebuild of an existing install
#   sudo bash 9router-npm-script.sh update           incremental update: pulls the source and
#                                                    rebuilds ONLY if upstream has new commits
#   sudo bash 9router-npm-script.sh update --force   rebuild even if nothing changed
#   sudo bash 9router-npm-script.sh uninstall        remove 9router
#   sudo bash 9router-npm-script.sh --auto-update    enable daily auto-update
#   sudo bash 9router-npm-script.sh --no-auto-update disable daily auto-update
#
# On install, the script copies itself to /usr/local/sbin/9router,
# so afterwards you can simply run:  sudo 9router [update|uninstall|...]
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
SCRIPT_URL="https://raw.githubusercontent.com/xpersian/9Router-Installer/main/9router-npm-script.sh"
CRON_FILE="/etc/cron.d/9router-update"
LOGROTATE_FILE="/etc/logrotate.d/9router"
UPDATE_LOG="/var/log/9router-update.log"
CRON_TIME="45 4"   # auto-update daily at 04:45 ("minute hour")
SWAP_FILE="/swapfile_temp"

# Keys this script owns inside .env. Any OTHER key the user adds to .env
# (HTTP_PROXY, AUTH_COOKIE_SECURE, REQUIRE_API_KEY, ...) is preserved on update.
MANAGED_ENV_KEYS="JWT_SECRET INITIAL_PASSWORD DATA_DIR PORT HOSTNAME NODE_ENV BASE_URL CLOUD_URL NEXT_PUBLIC_BASE_URL NEXT_PUBLIC_CLOUD_URL API_KEY_SECRET MACHINE_ID_SALT"

# No interactive apt/needrestart dialogs (also required for the unattended cron run)
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
# PM2 always runs as root here (the script runs as root); keep its home explicit
export PM2_HOME="/root/.pm2"

# State flags
FORCE=0
IS_UPDATE=0
SOURCE_CHANGED=1
GENERATED_PASSWORD=0
BUILD_BACKUP=0
SWAP_ACTIVE=0

# ---------- Output ----------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; NC='\033[0m'
if [[ -t 1 ]]; then IS_TTY=1; else IS_TTY=0; fi
ts() { if (( IS_TTY )); then :; else printf '%s ' "$(date '+%F %T')"; fi; }  # timestamps only in logs/cron
info()  { echo -e "$(ts)${GREEN}[+]${NC} $1"; }
warn()  { echo -e "$(ts)${YELLOW}[!]${NC} $1"; }
error() { echo -e "$(ts)${RED}[x]${NC} $1" >&2; exit 1; }

[[ $EUID -eq 0 ]] || error "Please run this script with sudo."

# ---------- Cleanup (runs on every exit, including failures) ----------
cleanup() {
  if (( BUILD_BACKUP )) && [[ -d "$APP_DIR/.next.bak" ]]; then
    warn "Build did not finish; restoring the previous build ..."
    rm -rf "$APP_DIR/.next" || true
    mv "$APP_DIR/.next.bak" "$APP_DIR/.next" || true
    BUILD_BACKUP=0
  fi
  if (( SWAP_ACTIVE )); then remove_temp_swap || true; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------- Input helpers ----------
# Prompts read from the terminal (/dev/tty) so they still work if the script
# itself was piped into bash (curl ... | sudo bash) and never eat script lines.
tty_in() {
  if [[ -t 0 ]]; then echo /dev/stdin
  elif ( : </dev/tty ) 2>/dev/null; then echo /dev/tty
  else return 1
  fi
}

ask() {  # ask VAR "Prompt: " [secret]
  local __var="$1" __prompt="$2" __mode="${3:-}" __src __val=""
  __src="$(tty_in)" || error "Interactive input is required but no terminal is available."
  if [[ "$__mode" == "secret" ]]; then
    read -rsp "$__prompt" __val <"$__src" || true
    echo
  else
    read -rp "$__prompt" __val <"$__src" || true
  fi
  printf -v "$__var" '%s' "$__val"
}

# Values end up in .env and are re-read by this script, so keep them to a safe charset.
PW_RE='^[A-Za-z0-9@#%^&*_+=.,:;!?~/-]+$'
URL_RE='^https?://[][A-Za-z0-9._~:/-]+$'
valid_password() { [[ ${#1} -ge 8 && $1 =~ $PW_RE ]]; }
valid_url()      { [[ $1 =~ $URL_RE ]]; }
valid_port()     { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
gen_password()   { openssl rand -hex 12; }

# ---------- Helpers ----------
get_env() {  # get_env KEY -> value from $ENV_FILE (quotes stripped)
  [[ -f "$ENV_FILE" ]] || return 0
  local v
  v="$(grep -E "^$1=" "$ENV_FILE" | head -1 | cut -d= -f2- || true)"
  v="${v%\"}"; v="${v#\"}"
  printf '%s' "$v"
}

cron_time_human() {  # "45 4" -> 04:45
  printf '%02d:%02d' "$((10#${CRON_TIME#* }))" "$((10#${CRON_TIME% *}))"
}

self_install() {  # copy this script to /usr/local/sbin/9router
  local src
  src="$(readlink -f "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"
  if [[ -n "$src" && -f "$src" ]]; then
    if [[ "$src" != "$SELF_INSTALL_PATH" ]]; then
      install -m 0755 "$src" "$SELF_INSTALL_PATH"
    fi
  else
    # Script was piped into bash, so there is no file to copy: download a copy.
    if curl -fsSL "$SCRIPT_URL" -o "$SELF_INSTALL_PATH.tmp"; then
      install -m 0755 "$SELF_INSTALL_PATH.tmp" "$SELF_INSTALL_PATH"
    else
      warn "Could not install the 'sudo 9router' helper (download failed)."
    fi
    rm -f "$SELF_INSTALL_PATH.tmp"
  fi
}

ensure_prereqs() {
  command -v apt-get >/dev/null || error "This installer supports Ubuntu/Debian only (apt-get not found)."
  local need=()
  command -v curl    >/dev/null || need+=(curl)
  command -v git     >/dev/null || need+=(git)
  command -v openssl >/dev/null || need+=(openssl)
  dpkg -s ca-certificates >/dev/null 2>&1 || need+=(ca-certificates)
  if (( ${#need[@]} )); then
    info "Installing prerequisites: ${need[*]} ..."
    apt-get update -qq
    apt-get install -y -qq "${need[@]}"
  fi
}

ensure_cron() {  # /etc/cron.d needs a running cron daemon (missing on minimal images)
  if ! command -v cron >/dev/null 2>&1 && ! command -v crond >/dev/null 2>&1; then
    info "Installing cron ..."
    apt-get update -qq
    apt-get install -y -qq cron
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl enable --now cron >/dev/null 2>&1 || true
  fi
}

# ---------- Temporary swap (the build is memory hungry on small VPSes) ----------
create_temp_swap() {
  local ram_mb swap_mb want_mb free_mb method ok=0
  ram_mb="$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
  swap_mb="$(awk '/^SwapTotal:/ {print int($2/1024)}' /proc/meminfo)"
  # Enough RAM or swap already available -> nothing to do
  if (( ram_mb >= 2048 || swap_mb >= 2048 )); then return 0; fi
  if grep -q "^$SWAP_FILE " /proc/swaps 2>/dev/null; then return 0; fi

  want_mb=$(( ram_mb < 1024 ? 4096 : 2048 ))
  free_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  if (( free_mb < want_mb + 1024 )); then
    warn "Not enough free disk space for a ${want_mb}MB swap file; building without it."
    return 0
  fi

  info "Low RAM (${ram_mb}MB); creating temporary ${want_mb}MB swap for the build ..."
  for method in fallocate dd; do   # fallocate'd swap is rejected on some filesystems -> dd fallback
    rm -f "$SWAP_FILE"
    if [[ "$method" == "fallocate" ]]; then
      fallocate -l "${want_mb}M" "$SWAP_FILE" 2>/dev/null || continue
    else
      dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$want_mb" status=none 2>/dev/null || continue
    fi
    chmod 600 "$SWAP_FILE"
    if mkswap "$SWAP_FILE" >/dev/null 2>&1 && swapon "$SWAP_FILE" 2>/dev/null; then ok=1; break; fi
  done
  if (( ok )); then
    SWAP_ACTIVE=1
  else
    rm -f "$SWAP_FILE"
    warn "Could not enable temporary swap; continuing without it."
  fi
}

remove_temp_swap() {
  if grep -q "^$SWAP_FILE " /proc/swaps 2>/dev/null; then
    swapoff "$SWAP_FILE" 2>/dev/null || true
  fi
  if [[ -e "$SWAP_FILE" ]]; then
    rm -f "$SWAP_FILE"
    info "Temporary swap removed."
  fi
  SWAP_ACTIVE=0
}

# ---------- Node.js 22.x + npm (always a recent, sufficient version) ----------
# Next.js 16 (used by 9router) requires Node.js >= 20.18.1 (package.json "engines").
# Distros often ship much older versions (e.g. 18.19), and NodeSource's nodejs bundles
# npm while conflicting with the distro npm package. Solution: if the current Node is
# not recent enough, purge any existing nodejs/npm pair and install the LATEST
# Node.js 22.x from NodeSource (version resolved fresh at install time).
node_ok() {
  command -v node >/dev/null && command -v npm >/dev/null \
    && (( $(node -p 'Number(process.versions.node.split(".")[0])') >= 22 ))
}

node_meets_engines() {  # >= 20.18.1
  node -e 'const [a,b,c]=process.versions.node.split(".").map(Number); process.exit((a>20||(a===20&&(b>18||(b===18&&c>=1))))?0:1)'
}

ensure_node22() {
  apt-get update -qq
  apt-get purge -y -qq nodejs npm >/dev/null 2>&1 || true
  apt-get autoremove -y -qq >/dev/null 2>&1 || true
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    || warn "NodeSource setup failed; trying distro packages."
  apt-get install -y -qq nodejs || apt-get install -y -qq nodejs npm
}

ensure_recent_node() {
  if node_ok; then
    info "Node.js $(node -v) + npm $(npm -v) already installed and recent."
  else
    info "Installing/upgrading to the latest Node.js 22.x (required by Next.js 16) ..."
    ensure_node22
  fi
  hash -r
  command -v node >/dev/null || error "Node.js installation failed."
  command -v npm  >/dev/null || error "npm installation failed. Please report the output above."
  node_meets_engines || error "Node.js >= 20.18.1 required by 9router (found: $(node -v))."
  info "Node.js: $(node -v) | npm: $(npm -v)"
}

ensure_pm2() {
  if ! command -v pm2 >/dev/null || ! pm2 -v >/dev/null 2>&1; then
    info "Installing PM2 ..."
    npm install -g pm2
  fi
}

# ---------- Source / build ----------
fetch_source() {
  SOURCE_CHANGED=1
  if [[ -d "$APP_DIR/.git" ]]; then
    local old new
    old="$(git -C "$APP_DIR" rev-parse HEAD 2>/dev/null || true)"
    info "Updating source in $APP_DIR ..."
    # fetch + reset (instead of "pull --ff-only") so a diverged/dirty checkout can
    # never leave the server silently stuck on an old version.
    if git -C "$APP_DIR" fetch --quiet origin HEAD && git -C "$APP_DIR" reset --hard --quiet FETCH_HEAD; then
      new="$(git -C "$APP_DIR" rev-parse HEAD)"
      if [[ -n "$old" && "$old" == "$new" ]]; then SOURCE_CHANGED=0; fi
    else
      warn "Could not fetch upstream; keeping the current version."
      SOURCE_CHANGED=0
    fi
  else
    info "Cloning repository ..."
    rm -rf "$APP_DIR"
    git clone --quiet --depth 1 "$REPO" "$APP_DIR"
  fi
}

build_app() {
  cd "$APP_DIR"
  # IMPORTANT: devDependencies (tailwind/postcss etc.) are required for the
  # build. Make sure NODE_ENV is NOT "production" during install/build.
  unset NODE_ENV
  info "Installing dependencies (npm install) ..."
  npm install --include=dev --no-audit --no-fund
  info "Building project (npm run build) ..."
  export MAKEFLAGS="-j1"
  # Raise V8 heap limit: Next.js builds OOM around ~256MB on low-RAM boxes
  export NODE_OPTIONS="${NODE_OPTIONS:-} --max-old-space-size=2048"
  create_temp_swap
  # Keep the previous build so a failed build can be rolled back (see cleanup)
  if [[ -d .next ]]; then
    rm -rf .next.bak
    mv .next .next.bak
    BUILD_BACKUP=1
  fi
  npm run build
  rm -rf .next.bak
  BUILD_BACKUP=0
  remove_temp_swap
}

# ---------- Config files ----------
write_env() {
  local extra="" key_re tmp="$ENV_FILE.tmp"
  key_re="^($(echo "$MANAGED_ENV_KEYS" | tr ' ' '|'))="
  if [[ -f "$ENV_FILE" ]]; then
    # keep every custom key the user added by hand
    extra="$(grep -Ev '^[[:space:]]*(#|$)' "$ENV_FILE" | grep -Ev "$key_re" || true)"
  fi
  (
    umask 077
    {
      cat <<EOF
JWT_SECRET="$JWT_SECRET"
INITIAL_PASSWORD="$INITIAL_PASSWORD"
DATA_DIR="$DATA_DIR"
PORT="$PORT"
HOSTNAME="0.0.0.0"
NODE_ENV="production"
BASE_URL="$BASE_URL"
CLOUD_URL="$CLOUD_URL"
NEXT_PUBLIC_BASE_URL="$BASE_URL"
NEXT_PUBLIC_CLOUD_URL="$CLOUD_URL"
API_KEY_SECRET="$API_KEY_SECRET"
MACHINE_ID_SALT="$MACHINE_ID_SALT"
EOF
      if [[ -n "$extra" ]]; then
        printf '\n# Custom settings (preserved across updates)\n%s\n' "$extra"
      fi
    } > "$tmp"
  )
  mv "$tmp" "$ENV_FILE"
  chown root:root "$ENV_FILE"
  chmod 600 "$ENV_FILE"
}

# The file is generated by Node (JSON.stringify) so no value can break the JS syntax,
# and it is created 0600 because it contains the secrets.
write_ecosystem() {
  local tmp="$ECO_FILE.tmp"
  (
    umask 077
    ECO_NAME="$APP_NAME" ECO_DIR="$APP_DIR" ECO_PORT="$PORT" ECO_DATA="$DATA_DIR" \
    ECO_JWT="$JWT_SECRET" ECO_PASS="$INITIAL_PASSWORD" ECO_BASE="$BASE_URL" ECO_CLOUD="$CLOUD_URL" \
    ECO_API="$API_KEY_SECRET" ECO_SALT="$MACHINE_ID_SALT" \
    node -e '
      const e = process.env;
      const cfg = { apps: [{
        name: e.ECO_NAME,
        cwd: e.ECO_DIR,
        script: "node",
        args: "custom-server.js --port " + e.ECO_PORT,
        env: {
          NODE_ENV: "production",
          PORT: e.ECO_PORT,
          HOSTNAME: "0.0.0.0",
          DATA_DIR: e.ECO_DATA,
          JWT_SECRET: e.ECO_JWT,
          INITIAL_PASSWORD: e.ECO_PASS,
          BASE_URL: e.ECO_BASE,
          CLOUD_URL: e.ECO_CLOUD,
          NEXT_PUBLIC_BASE_URL: e.ECO_BASE,
          NEXT_PUBLIC_CLOUD_URL: e.ECO_CLOUD,
          API_KEY_SECRET: e.ECO_API,
          MACHINE_ID_SALT: e.ECO_SALT,
        },
      }] };
      process.stdout.write("module.exports = " + JSON.stringify(cfg, null, 2) + ";\n");
    ' > "$tmp"
  )
  mv "$tmp" "$ECO_FILE"
  chown root:root "$ECO_FILE"
  chmod 600 "$ECO_FILE"
}

# ---------- Run ----------
app_online() {
  local pid
  pid="$(pm2 pid "$APP_NAME" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -n "$pid" && "$pid" != "0" ]]
}

start_app() {
  ensure_pm2
  pm2 delete "$APP_NAME" >/dev/null 2>&1 || true
  pm2 start "$ECO_FILE"
  pm2 save
}

# PM2 runs as root, so the boot unit must be for root too. (Registering it for
# $SUDO_USER would resurrect that user's empty PM2 list and the app would not
# come back after a reboot.) Idempotent, so it also repairs older installs.
ensure_pm2_startup() {
  if ! command -v systemctl >/dev/null 2>&1; then
    warn "systemd not found; the app will not auto-start after a reboot."
    return 0
  fi
  if [[ ! -f /etc/systemd/system/pm2-root.service ]]; then
    info "Enabling PM2 auto-start on boot ..."
    pm2 startup systemd -u root --hp /root \
      || warn "pm2 startup failed; the app will not auto-start after a reboot."
    pm2 save >/dev/null 2>&1 || true
  fi
}

verify_port() {  # the first request after start can take a while (Next.js warm-up)
  local code
  for _ in $(seq 1 30); do
    code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$PORT/" || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      info "App is responding on port $PORT (HTTP $code)."
      return 0
    fi
    sleep 2
  done
  warn "App did not respond on port $PORT within ~60s. Check: pm2 logs $APP_NAME"
}

# =============================================================
# INSTALL / UPDATE (one smart flow)
#   - fresh:      ask config, generate secrets, install
#   - existing:   reuse saved .env, no prompts
#       install / menu / --force : always rebuild
#       update (cron)            : rebuild only if upstream has new commits
# =============================================================
main_9router() {
  ensure_prereqs

  if [[ -f "$ENV_FILE" ]]; then
    info "Existing install found; updating with saved config ..."
    PORT="$(get_env PORT)";      PORT="${PORT:-20128}"
    BASE_URL="$(get_env NEXT_PUBLIC_BASE_URL)"
    [[ -n "$BASE_URL" ]] || BASE_URL="$(get_env BASE_URL)"
    BASE_URL="${BASE_URL:-http://localhost:$PORT}"
    JWT_SECRET="$(get_env JWT_SECRET)"
    INITIAL_PASSWORD="$(get_env INITIAL_PASSWORD)"
    API_KEY_SECRET="$(get_env API_KEY_SECRET)"
    MACHINE_ID_SALT="$(get_env MACHINE_ID_SALT)"
    local v
    for v in JWT_SECRET INITIAL_PASSWORD API_KEY_SECRET MACHINE_ID_SALT; do
      [[ -n "${!v}" ]] || error "Saved config in $ENV_FILE has no $v. Restore it, or remove $ENV_FILE and install again."
    done
    IS_UPDATE=1
  else
    # ---------- Fresh install: user input ----------
    local pw2 custom_port custom_url pub_ip default_url

    while true; do
      ask INITIAL_PASSWORD "Admin password (min 8 chars, Enter = auto-generate): " secret
      if [[ -z "$INITIAL_PASSWORD" ]]; then
        INITIAL_PASSWORD="$(gen_password)"; GENERATED_PASSWORD=1; break
      fi
      if ! valid_password "$INITIAL_PASSWORD"; then
        warn "Use 8+ characters from: letters, digits and @ # % ^ & * _ + = . , : ; ! ? ~ / -"
        continue
      fi
      ask pw2 "Repeat password: " secret
      if [[ "$INITIAL_PASSWORD" == "$pw2" ]]; then break; fi
      warn "Passwords do not match."
    done

    while true; do
      ask custom_port "Port to listen on (Enter = 20128): "
      PORT="${custom_port:-20128}"
      if valid_port "$PORT"; then break; fi
      warn "Invalid port (use 1-65535)."
    done
    PORT=$((10#$PORT))

    # Auto-detect public IP so the app is reachable from the internet
    pub_ip="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    [[ "$pub_ip" =~ ^[0-9a-fA-F:.]+$ ]] || pub_ip=""
    [[ "$pub_ip" != *:* ]] || pub_ip="[$pub_ip]"   # IPv6 literal needs brackets in a URL
    default_url="http://${pub_ip:-localhost}:$PORT"
    while true; do
      ask custom_url "Public URL for BASE_URL (Enter = $default_url): "
      BASE_URL="${custom_url:-$default_url}"
      if valid_url "$BASE_URL"; then break; fi
      warn "Invalid URL (expected http(s)://host[:port])."
    done

    # ---------- Auto-generate secure secrets ----------
    JWT_SECRET="$(openssl rand -hex 32)"
    API_KEY_SECRET="$(openssl rand -hex 32)"
    MACHINE_ID_SALT="$(openssl rand -hex 32)"
    IS_UPDATE=0
  fi

  ensure_recent_node
  fetch_source

  if (( IS_UPDATE && ! FORCE && ! SOURCE_CHANGED )) && [[ -f "$APP_DIR/.next/BUILD_ID" ]]; then
    info "Already up to date (no new upstream commits). Use 'update --force' to rebuild anyway."
    if ! app_online; then
      warn "App is not running; starting it ..."
      [[ -f "$ECO_FILE" ]] || write_ecosystem
      start_app
      verify_port
    fi
    return 0
  fi

  build_app

  # ---------- Data directory & saved config ----------
  mkdir -p "$DATA_DIR"
  chown -R root:root "$DATA_DIR"
  chmod 700 "$DATA_DIR"    # holds provider credentials / API keys
  write_env

  # ---------- Start ----------
  write_ecosystem
  if (( IS_UPDATE )); then
    info "Restarting with PM2 on port $PORT ..."
  else
    info "Starting with PM2 on port $PORT ..."
  fi
  start_app
  ensure_pm2_startup

  # ---------- First-time-only extras ----------
  if (( ! IS_UPDATE )); then
    if command -v ufw >/dev/null; then
      ufw allow "$PORT"/tcp >/dev/null 2>&1 || true
      info "Port $PORT opened in ufw."
    else
      warn "ufw not found; make sure port $PORT is reachable."
    fi
  fi

  self_install
  verify_port

  # ---------- Daily auto-update: enabled on first install only ----------
  # (an update must not silently re-enable it after "--no-auto-update")
  if (( ! IS_UPDATE )); then enable_autoupdate; fi

  echo
  if (( IS_UPDATE )); then
    echo -e "${GREEN}================ Update complete ================${NC}"
  else
    echo -e "${GREEN}================ Installation complete ================${NC}"
  fi
  echo "  Public URL:   $BASE_URL"
  echo "  Port:         $PORT (bound on 0.0.0.0)"
  echo "  Data dir:     $DATA_DIR"
  echo "  Secrets file: $ENV_FILE (keep it safe)"
  if (( GENERATED_PASSWORD )); then
    echo "  Admin password (generated, shown once): $INITIAL_PASSWORD"
  fi
  if [[ -f "$CRON_FILE" ]]; then
    echo "  Auto-update:  daily at $(cron_time_human) (log: $UPDATE_LOG)"
  else
    echo "  Auto-update:  disabled (enable: sudo 9router --auto-update)"
  fi
  echo
  echo "  Update now:           sudo 9router update   (add --force to rebuild)"
  echo "  Disable auto-update:  sudo 9router --no-auto-update"
  if (( ! IS_UPDATE )); then
    echo
    echo "NOTE: the dashboard is served over plain HTTP. For internet use, put it behind an"
    echo "HTTPS reverse proxy and set AUTH_COOKIE_SECURE=true in $ENV_FILE."
    echo "If this VPS runs behind a cloud firewall (AWS/GCP/Hetzner/Oracle security group),"
    echo "also open TCP $PORT there."
  fi
}

# =============================================================
# UNINSTALL
# =============================================================
uninstall_9router() {
  [[ -d "$APP_DIR" || -d "$DATA_DIR" ]] || error "9router does not appear to be installed."

  local confirm deldata
  ask confirm "This will STOP and REMOVE 9router. Continue? [y/N]: "
  [[ "$confirm" == "y" || "$confirm" == "Y" ]] || { info "Cancelled."; exit 0; }

  PORT="$(get_env PORT)"

  info "Stopping app ..."
  if command -v pm2 >/dev/null; then
    pm2 delete "$APP_NAME" >/dev/null 2>&1 || true
    pm2 save >/dev/null 2>&1 || true
  fi

  info "Removing app directory ($APP_DIR) ..."
  rm -rf "$APP_DIR"

  ask deldata "Also DELETE all 9router data in $DATA_DIR? [y/N]: "
  if [[ "$deldata" == "y" || "$deldata" == "Y" ]]; then
    rm -rf "$DATA_DIR"
    info "Data directory removed."
  else
    info "Data directory kept at $DATA_DIR"
  fi

  # Close firewall port if we opened it
  if command -v ufw >/dev/null && [[ -n "$PORT" ]]; then
    ufw delete allow "$PORT"/tcp >/dev/null 2>&1 || true
  fi

  # Remove auto-update cron + logrotate + installed copy of this script
  rm -f "$CRON_FILE" "$LOGROTATE_FILE" "$SELF_INSTALL_PATH" "$UPDATE_LOG"
  remove_temp_swap

  echo
  info "9router uninstalled."
}

# =============================================================
# AUTO-UPDATE (daily cron)
# =============================================================
enable_autoupdate() {
  self_install
  ensure_cron
  cat > "$CRON_FILE" <<EOF
# 9router daily auto-update (edit time here if needed)
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
$CRON_TIME * * * root $SELF_INSTALL_PATH update >> $UPDATE_LOG 2>&1
EOF
  chmod 644 "$CRON_FILE"
  if [[ -d /etc/logrotate.d ]]; then
    cat > "$LOGROTATE_FILE" <<EOF
$UPDATE_LOG {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
EOF
    chmod 644 "$LOGROTATE_FILE"
  fi
  info "Daily auto-update enabled ($(cron_time_human)), log: $UPDATE_LOG"
}

disable_autoupdate() {
  if [[ -f "$CRON_FILE" ]]; then
    rm -f "$CRON_FILE"
    info "Auto-update disabled."
  else
    info "Auto-update was not enabled."
  fi
}

usage() {
  cat <<EOF
Usage: sudo 9router [command]

  (no command)        interactive menu
  install             install, or full rebuild of an existing install
  update              pull the latest source; rebuild only if there are new commits
  update --force      rebuild even if nothing changed  (also: --force)
  uninstall           remove 9router
  --auto-update       enable the daily auto-update
  --no-auto-update    disable the daily auto-update
EOF
}

# =============================================================
# MODE SELECTION
# (set NINEROUTER_SOURCE_ONLY=1 to source this file without running anything)
# =============================================================
if [[ "${NINEROUTER_SOURCE_ONLY:-0}" != "1" ]]; then
  MODE=""
  if (( $# == 0 )); then
    FORCE=1
    if [[ -t 0 ]]; then
      echo "=== 9router Manager ==="
      echo "  1) Install / Update (full rebuild)"
      echo "  2) Uninstall"
      read -rp "Select [1-2]: " CHOICE
      case "$CHOICE" in
        1) MODE="main" ;;
        2) MODE="uninstall" ;;
        *) error "Invalid choice." ;;
      esac
    else
      MODE="main"
    fi
  else
    for arg in "$@"; do
      case "$arg" in
        install|-i|--install)           MODE="main"; FORCE=1 ;;
        update|-u|--update)             MODE="main" ;;
        -f|--force|force)               FORCE=1; [[ -n "$MODE" ]] || MODE="main" ;;
        uninstall|remove|-r|--remove)   MODE="uninstall" ;;
        --auto-update)                  MODE="autoupdate" ;;
        --no-auto-update)               MODE="noautoupdate" ;;
        -h|--help|help)                 usage; exit 0 ;;
        *) usage >&2; error "Unknown option: $arg" ;;
      esac
    done
  fi

  case "$MODE" in
    main)         main_9router ;;
    uninstall)    uninstall_9router ;;
    autoupdate)   enable_autoupdate ;;
    noautoupdate) disable_autoupdate ;;
  esac
fi
