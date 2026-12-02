# shellcheck shell=bash
# Remote commands are built from %q-quoted arguments on this side on purpose.
# shellcheck disable=SC2029
# How provision-tenant.sh reaches a tenant's host. Sourced, not executed.
#
# The cloud provider sets TRANSPORT before any remote_* call:
#   ssh    a VM: files go over scp, compose runs over ssh in $REMOTE_DIR.
#          Needs HOST, and optionally ZENTLINK_SSH_USER (root) and ZENTLINK_SSH_KEY.
#   local  a compose project on this machine (cloud-local.sh): files go to
#          $INSTANCE_DIR and compose runs there under project $COMPOSE_PROJECT.
#
# Secrets never travel as command-line arguments: the hub API key reaches the
# daemon container through the environment (local) or ssh stdin (ssh).

REMOTE_DIR=${ZENTLINK_REMOTE_DIR:-/opt/zentlink}

_ssh() {
  local opts=(-o BatchMode=yes -o ConnectTimeout=10
    -o StrictHostKeyChecking=accept-new
    -o "UserKnownHostsFile=$TENANTS_DIR/known_hosts")
  [ -n "${ZENTLINK_SSH_KEY:-}" ] && opts+=(-i "$ZENTLINK_SSH_KEY")
  ssh "${opts[@]}" "${ZENTLINK_SSH_USER:-root}@$HOST" "$@"
}

# Quotes each argument for the remote shell.
_quote_args() {
  local arg out=""
  for arg in "$@"; do out+=$(printf '%q ' "$arg"); done
  printf '%s' "$out"
}

remote_ready() {
  case "$TRANSPORT" in
    ssh) _ssh true 2>/dev/null ;;
    local) [ -d "$INSTANCE_DIR" ] ;;
  esac
}

# remote_put FILE...: copies files into the deployment directory. Retries 3x.
remote_put() {
  local attempt
  case "$TRANSPORT" in
    ssh)
      _ssh "mkdir -p $(_quote_args "$REMOTE_DIR")"
      for attempt in 1 2 3; do
        scp -q -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
          -o "UserKnownHostsFile=$TENANTS_DIR/known_hosts" \
          ${ZENTLINK_SSH_KEY:+-i "$ZENTLINK_SSH_KEY"} \
          "$@" "${ZENTLINK_SSH_USER:-root}@$HOST:$REMOTE_DIR/" && return 0
        warn "copy attempt $attempt failed"
        sleep 3
      done
      return 1
      ;;
    local) cp "$@" "$INSTANCE_DIR/" ;;
  esac
}

# remote_write_env < CONTENT: writes .env with mode 600.
remote_write_env() {
  case "$TRANSPORT" in
    ssh) _ssh "umask 077 && cat > $(_quote_args "$REMOTE_DIR/.env")" ;;
    local) (umask 077 && cat >"$INSTANCE_DIR/.env") ;;
  esac
}

# remote_env_set KEY VALUE: replaces one line of the deployed .env.
remote_env_set() {
  local key=$1 value=$2 script
  # shellcheck disable=SC2016
  script='f=$1; k=$2; v=$3; t=$(mktemp "$f.XXXXXX") && chmod 600 "$t" &&
    { grep -v "^$k=" "$f" || true; printf "%s=%s\n" "$k" "$v"; } > "$t" && mv "$t" "$f"'
  case "$TRANSPORT" in
    ssh) _ssh "sh -c $(_quote_args "$script") sh $(_quote_args "$REMOTE_DIR/.env" "$key" "$value")" ;;
    local) sh -c "$script" sh "$INSTANCE_DIR/.env" "$key" "$value" ;;
  esac
}

# remote_compose ARGS...: docker compose in the deployment directory.
remote_compose() {
  case "$TRANSPORT" in
    ssh) _ssh "cd $(_quote_args "$REMOTE_DIR") && docker compose $(_quote_args "$@")" ;;
    local) (cd "$INSTANCE_DIR" && docker compose -p "$COMPOSE_PROJECT" "$@") ;;
  esac
}

# remote_compose_with_hub_key ARGS...: like remote_compose, with
# ZENTLINK_HUB_API_KEY exported for `docker compose exec -e ZENTLINK_HUB_API_KEY`.
remote_compose_with_hub_key() {
  [ -n "${ZENTLINK_HUB_API_KEY:-}" ] || die "ZENTLINK_HUB_API_KEY is not set"
  case "$TRANSPORT" in
    ssh)
      _ssh "IFS= read -r ZENTLINK_HUB_API_KEY && export ZENTLINK_HUB_API_KEY &&
        cd $(_quote_args "$REMOTE_DIR") && docker compose $(_quote_args "$@")" \
        <<<"$ZENTLINK_HUB_API_KEY"
      ;;
    local) (cd "$INSTANCE_DIR" && docker compose -p "$COMPOSE_PROJECT" "$@") ;;
  esac
}

# The CLI inside the daemon container, as the zentlink user.
daemon_cli() { remote_compose exec -T --user zentlink daemon zentlink "$@"; }

daemon_health() { remote_compose ps --format '{{.Health}}' daemon 2>/dev/null; }

daemon_is_healthy() { [ "$(daemon_health)" = healthy ]; }

# Prints "state permissions" from `zentlink hub status --json`.
hub_state() {
  daemon_cli hub status --json 2>/dev/null |
    jq -r '.[0] | "\(.state // "none") \(.permissions // "")"' 2>/dev/null
}

hub_is_connected_with_execute() {
  local state
  state=$(hub_state) || return 1
  case "$state" in "connected "*hub.execute*) return 0 ;; esac
  return 1
}
