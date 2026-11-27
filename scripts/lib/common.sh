# shellcheck shell=bash
# Shared helpers for provision-tenant.sh. Sourced, not executed. Bash 3.2
# compatible (the macOS system bash): no associative arrays, no ${x,,}.

log() { printf '%s\n' "[provision] $*" >&2; }
warn() { printf '%s\n' "[provision] warning: $*" >&2; }
die() {
  printf '%s\n' "[provision] error: $*" >&2
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
  done
}

# Organization slugs name ledger files, compose projects and hostnames.
validate_slug() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,38}[a-z0-9]$ ]] ||
    die "invalid --org '$1': use 2-40 lowercase letters, digits and inner hyphens"
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# UTC date N days from now, on GNU or BSD date.
date_in_days() {
  date -u -d "+$1 days" +%F 2>/dev/null || date -u -v+"$1"d +%F
}

random_hex() { openssl rand -hex "$1"; }

# --- Operator ledger -------------------------------------------------------
# tenants/<slug>.env is KEY=value lines. It is read with grep, never sourced, so
# a hand edit cannot execute code. Values must fit on one line.

ledger_path() { printf '%s/%s.env' "$TENANTS_DIR" "$1"; }

ledger_get() {
  local file=$1 key=$2 line
  line=$(grep -E "^${key}=" "$file" 2>/dev/null | tail -n 1) || true
  printf '%s' "${line#*=}"
}

ledger_require() {
  local file=$1 key=$2 value
  value=$(ledger_get "$file" "$key")
  [ -n "$value" ] || die "ledger $file has no $key"
  printf '%s' "$value"
}

# ledger_set FILE KEY VALUE: replaces KEY or appends it. Keeps mode 600.
ledger_set() {
  local file=$1 key=$2 value=$3 tmp
  case "$value" in *$'\n'*) die "ledger value for $key spans lines" ;; esac
  tmp=$(mktemp "$TENANTS_DIR/.ledger.XXXXXX")
  chmod 600 "$tmp"
  if [ -f "$file" ]; then
    grep -vE "^${key}=" "$file" >"$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv "$tmp" "$file"
}

ensure_tenants_dir() {
  mkdir -p "$TENANTS_DIR/archived"
  chmod 700 "$TENANTS_DIR" "$TENANTS_DIR/archived"
}

# --- Templates ---------------------------------------------------------------

# render_template FILE NAME=VALUE...: replaces @NAME@. Values are plain strings.
render_template() {
  local file=$1 out pair name value
  shift
  out=$(cat "$file")
  for pair in "$@"; do
    name=${pair%%=*}
    value=${pair#*=}
    out=${out//@${name}@/$value}
  done
  case "$out" in *@[A-Z_]*@*) die "unfilled placeholder in $file" ;; esac
  printf '%s\n' "$out"
}

# --- Polling -----------------------------------------------------------------

# wait_for SECONDS DESCRIPTION COMMAND...: retries every 5s until COMMAND succeeds.
wait_for() {
  local timeout=$1 description=$2 waited=0
  shift 2
  until "$@"; do
    [ "$waited" -lt "$timeout" ] || return 1
    sleep 5
    waited=$((waited + 5))
  done
  log "$description after ${waited}s"
}
