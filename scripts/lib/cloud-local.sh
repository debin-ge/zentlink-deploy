# shellcheck shell=bash
# Assignments here are the provider interface's outputs, read by the caller.
# shellcheck disable=SC2034
# Cloud provider "local": a tenant VM is a compose project on this machine.
# Sourced by provision-tenant.sh. Use it to run the whole flow before a cloud
# vendor is chosen; it needs the workstation stack (relay + hub) from
# compose.local.yml running, see README.md "本机运行".
#
# Every provider file implements this interface. provision-tenant.sh calls only
# these functions, so a vendor (cloud-aliyun.sh, ...) is one file of the same
# shape. Globals in: ORG, LEDGER, TENANTS_DIR, DEPLOY_DIR. Globals out are named
# per function.
#
#   cloud_init              Set TRANSPORT and its variables (remote.sh), from
#                           the ledger when it exists.
#   cloud_preflight         Fail early when the provider cannot work.
#   cloud_create_instance SIZE
#                           Create the host. Out: INSTANCE_ID, HOST. On failure
#                           remove anything half made, then return non-zero.
#   cloud_wait_ready        Wait until remote_ready succeeds.
#   cloud_endpoints         Out: RELAY_ENDPOINT, RELAY_USE_TLS, RELAY_DOMAIN,
#                           HUB_ORIGIN. Real VMs keep the public defaults.
#   cloud_compose_files     Print the compose files to upload besides
#                           compose.yml, compose.build.yml and Dockerfile.agents,
#                           in the order compose layers them.
#   cloud_tenant_env        Print extra .env lines.
#   cloud_ledger            Print extra ledger KEY=value lines.
#   cloud_instance_status   Print the host's state in one word.
#   cloud_snapshot DIR      Keep the tenant's data; print where it went.
#   cloud_delete_instance   Delete the host and everything on it.

LOCAL_INSTANCES_DIR=${ZENTLINK_LOCAL_INSTANCES_DIR:-$TENANTS_DIR/.instances}
LOCAL_STACK_NETWORK=${ZENTLINK_LOCAL_STACK_NETWORK:-zentlink_default}
LOCAL_HUB_PORT=${ZENTLINK_LOCAL_HUB_PORT:-3001}
LOCAL_RELAY_PORT=${ZENTLINK_LOCAL_RELAY_PORT:-4000}

cloud_init() {
  TRANSPORT=local
  INSTANCE_DIR="$LOCAL_INSTANCES_DIR/$ORG"
  COMPOSE_PROJECT="zentlink-tenant-$ORG"
  # Pin compose to the active Docker context: Docker Desktop's compose otherwise
  # sometimes picks "default", which points at a socket that does not exist.
  export DOCKER_CONTEXT="${DOCKER_CONTEXT:-$(docker context show 2>/dev/null)}"
  if [ -f "$LEDGER" ]; then
    LOCAL_DAEMON_HTTP_PORT=$(ledger_get "$LEDGER" LOCAL_DAEMON_HTTP_PORT)
  fi
}

cloud_preflight() {
  require_cmd docker lsof
  docker network inspect "$LOCAL_STACK_NETWORK" >/dev/null 2>&1 ||
    die "network $LOCAL_STACK_NETWORK not found: start the workstation stack first (README.md, 本机运行)"
  local service
  for service in relay hub; do
    docker ps --filter "network=$LOCAL_STACK_NETWORK" \
      --filter "label=com.docker.compose.service=$service" --format '{{.Names}}' | grep -q . ||
      die "the workstation $service is not running on $LOCAL_STACK_NETWORK"
  done
}

# The first loopback port from 6801 that nothing listens on and no ledger holds.
_free_daemon_port() {
  local port=6801
  while lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 ||
    grep -qsE "^LOCAL_DAEMON_HTTP_PORT=$port$" "$TENANTS_DIR"/*.env; do
    port=$((port + 1))
  done
  printf '%s' "$port"
}

cloud_create_instance() {
  # SIZE has no meaning here.
  [ ! -e "$INSTANCE_DIR" ] || die "$INSTANCE_DIR already exists: a previous create was interrupted; remove it and retry"
  mkdir -p "$INSTANCE_DIR/workspace"
  chmod 700 "$INSTANCE_DIR"
  LOCAL_DAEMON_HTTP_PORT=$(_free_daemon_port)
  INSTANCE_ID="local-$ORG"
  HOST=localhost
}

cloud_wait_ready() { remote_ready; }

cloud_endpoints() {
  RELAY_ENDPOINT=relay:4000
  RELAY_USE_TLS=false
  RELAY_DOMAIN=localhost
  # The origin the forwarder in compose.local.yml serves inside the daemon.
  HUB_ORIGIN="http://localhost:$LOCAL_HUB_PORT"
}

cloud_compose_files() {
  printf '%s\n' "$DEPLOY_DIR/compose.local.yml" "$DEPLOY_DIR/compose.tenant-local.yml"
}

cloud_tenant_env() {
  cat <<EOF

# Local provider: the workstation stack stands in for relay.<domain> and hub.<domain>.
LOCAL_STACK_NETWORK=$LOCAL_STACK_NETWORK
LOCAL_HUB_PORT=$LOCAL_HUB_PORT
LOCAL_RELAY_PORT=$LOCAL_RELAY_PORT
DAEMON_HTTP_PORT=$LOCAL_DAEMON_HTTP_PORT
EOF
}

cloud_ledger() {
  printf 'LOCAL_INSTANCE_DIR=%s\n' "$INSTANCE_DIR"
  printf 'LOCAL_COMPOSE_PROJECT=%s\n' "$COMPOSE_PROJECT"
  printf 'LOCAL_DAEMON_HTTP_PORT=%s\n' "$LOCAL_DAEMON_HTTP_PORT"
}

cloud_instance_status() {
  if [ ! -d "$INSTANCE_DIR" ]; then
    echo missing
  elif docker ps --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" --format '{{.Names}}' | grep -q .; then
    echo running
  else
    echo stopped
  fi
}

# Archives the daemon home volume and the workspace into DIR.
cloud_snapshot() {
  local dir=$1 image
  mkdir -p "$dir"
  image=$(ledger_get "$LEDGER" DAEMON_IMAGE)
  docker volume inspect "${COMPOSE_PROJECT}_daemon_home" >/dev/null 2>&1 ||
    die "volume ${COMPOSE_PROJECT}_daemon_home not found"
  docker run --rm --entrypoint tar \
    -v "${COMPOSE_PROJECT}_daemon_home:/data:ro" -v "$dir:/out" \
    "$image" czf /out/daemon_home.tar.gz -C /data . >&2 || {
    rm -rf "$dir"
    die "snapshot of daemon_home failed"
  }
  tar czf "$dir/workspace.tar.gz" -C "$INSTANCE_DIR" workspace || {
    rm -rf "$dir"
    die "snapshot of the workspace failed"
  }
  chmod 600 "$dir"/*.tar.gz
  printf '%s' "$dir"
}

cloud_delete_instance() {
  if [ -d "$INSTANCE_DIR" ]; then
    remote_compose down --volumes --remove-orphans >&2 || warn "compose down failed; removing the directory anyway"
  fi
  rm -rf "$INSTANCE_DIR"
}
