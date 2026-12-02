#!/usr/bin/env bash
# One VM per customer: create, inspect, re-pair, upgrade and destroy the daemon
# host of one organization. See docs in README.md, "客户开通".
#
#   provision-tenant.sh create  --org <slug> --provider <name> [--size <size>] [--image <ref>]
#   provision-tenant.sh status  --org <slug>
#   provision-tenant.sh pair    --org <slug>
#   provision-tenant.sh upgrade --org <slug> --image <ref>
#   provision-tenant.sh destroy --org <slug> [--yes] [--force]
#
# Environment:
#   ZENTLINK_HUB_API_KEY        create: organization API key with daemons:enroll.
#                             Read from the environment only, never a flag.
#   ZENTLINK_CLOUD              default for --provider.
#   ZENTLINK_DAEMON_BASE_IMAGE  default for --image (a pinned tag, not :latest).
#   ZENTLINK_BRAND_DOMAIN       zentic.sh; relay.<it>:443 and https://hub.<it>.
#   ZENTLINK_RELAY_HOST, ZENTLINK_HUB_ORIGIN  override those two.
#   ZENTLINK_TENANTS_DIR        the operator ledger, default ./tenants.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DEPLOY_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
TENANTS_DIR=${ZENTLINK_TENANTS_DIR:-$DEPLOY_DIR/tenants}

# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/remote.sh
. "$SCRIPT_DIR/lib/remote.sh"

usage() {
  sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit "${1:-1}"
}

# --- Arguments ---------------------------------------------------------------

COMMAND=${1:-}
[ -n "$COMMAND" ] || usage
shift
ORG="" PROVIDER=${ZENTLINK_CLOUD:-} SIZE="" IMAGE=${ZENTLINK_DAEMON_BASE_IMAGE:-} YES=0 FORCE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --org) ORG=${2:-}; shift 2 ;;
    --provider) PROVIDER=${2:-}; shift 2 ;;
    --size) SIZE=${2:-}; shift 2 ;;
    --image) IMAGE=${2:-}; shift 2 ;;
    --yes) YES=1; shift ;;
    --force) FORCE=1; shift ;;
    -h | --help) usage 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$ORG" ] || die "--org is required"
validate_slug "$ORG"
LEDGER=$(ledger_path "$ORG")

load_provider() {
  [[ "$PROVIDER" =~ ^[a-z0-9-]+$ ]] || die "invalid provider '$PROVIDER'"
  local file="$SCRIPT_DIR/lib/cloud-$PROVIDER.sh"
  [ -f "$file" ] || die "unknown provider '$PROVIDER': no $file"
  # shellcheck source=lib/cloud-local.sh
  . "$file"
  cloud_init
}

# For every command but create: the ledger names the provider and the host.
load_tenant() {
  [ -f "$LEDGER" ] || die "no ledger for '$ORG' at $LEDGER"
  PROVIDER=$(ledger_require "$LEDGER" PROVIDER)
  HOST=$(ledger_get "$LEDGER" HOST)
  INSTANCE_ID=$(ledger_get "$LEDGER" INSTANCE_ID)
  load_provider
}

print_daemon_logs() {
  warn "last daemon log lines:"
  remote_compose logs --tail 40 daemon >&2 || true
}

pairing_url() {
  local out
  out=$(daemon_cli daemon pair --relay --json) || return 1
  if [ -t 2 ]; then printf '%s\n' "$out" | jq -r '.qr // empty' >&2; fi
  printf '%s\n' "$out" | jq -er '.url'
}

# --- create ------------------------------------------------------------------

cmd_create() {
  require_cmd openssl jq
  ensure_tenants_dir
  # 1. One ledger per organization: a second create would double-bill a VM.
  [ ! -e "$LEDGER" ] || die "'$ORG' is already provisioned ($LEDGER); use status, upgrade or destroy"
  [ -n "$PROVIDER" ] || die "--provider (or ZENTLINK_CLOUD) is required"
  [ -n "${ZENTLINK_HUB_API_KEY:-}" ] || die "export ZENTLINK_HUB_API_KEY (organization key with daemons:enroll) first"
  load_provider
  cloud_preflight
  IMAGE=${IMAGE:-${DEFAULT_DAEMON_BASE_IMAGE:-}}
  [ -n "$IMAGE" ] || die "--image (or ZENTLINK_DAEMON_BASE_IMAGE) is required, e.g. ghcr.io/debin-ge/zentlink:0.16.0-beta.2"

  local brand=${ZENTLINK_BRAND_DOMAIN:-zentic.sh}
  RELAY_DOMAIN=${ZENTLINK_RELAY_HOST:-relay.$brand}
  RELAY_ENDPOINT="$RELAY_DOMAIN:443"
  RELAY_USE_TLS=true
  HUB_ORIGIN=${ZENTLINK_HUB_ORIGIN:-https://hub.$brand}
  cloud_endpoints

  local created_at password hostname daemon_image
  created_at=$(now_utc)
  password=$(random_hex 24)
  hostname="zentlink-$ORG"
  daemon_image="zentlink-daemon:$ORG"

  # 2-3. The host. A half-made host is removed before giving up.
  log "creating host for $ORG ($PROVIDER${SIZE:+, $SIZE})"
  cloud_create_instance "$SIZE" || die "could not create the host"
  if ! wait_for 120 "host reachable" cloud_wait_ready; then
    cloud_delete_instance || warn "remove $INSTANCE_ID by hand"
    die "host $INSTANCE_ID did not become reachable in 120s"
  fi

  # From here a host exists. Record it first, so a later failure leaves a
  # ledger that status and destroy can act on.
  {
    printf 'ORG=%s\nPROVIDER=%s\nSTATE=creating\nINSTANCE_ID=%s\nHOST=%s\n' \
      "$ORG" "$PROVIDER" "$INSTANCE_ID" "$HOST"
    printf 'SIZE=%s\nCREATED_AT=%s\n' "$SIZE" "$created_at"
    printf 'DAEMON_BASE_IMAGE=%s\nDAEMON_IMAGE=%s\nDAEMON_HOSTNAME=%s\nDAEMON_PASSWORD=%s\n' \
      "$IMAGE" "$daemon_image" "$hostname" "$password"
    printf 'HUB_ORIGIN=%s\nRELAY_ENDPOINT=%s\n' "$HUB_ORIGIN" "$RELAY_ENDPOINT"
    cloud_ledger
  } >"$LEDGER"
  chmod 600 "$LEDGER"

  # 4-5. Files and settings. Caddyfile stays behind: a tenant host runs no proxy.
  log "copying deployment files"
  # A tenant host builds its daemon image from --image (compose.build.yml), so
  # upgrade can roll back by base image. COMPOSE_FILE layers every compose file
  # sent, in order.
  local files=("$DEPLOY_DIR/compose.yml" "$DEPLOY_DIR/compose.build.yml" "$DEPLOY_DIR/Dockerfile.agents")
  local compose_file="compose.yml:compose.build.yml"
  local extra
  while IFS= read -r extra; do
    [ -n "$extra" ] || continue
    files+=("$extra")
    compose_file+=":$(basename "$extra")"
  done < <(cloud_compose_files)
  remote_put "${files[@]}" || die "could not copy files to $HOST (host kept, see $LEDGER)"
  {
    render_template "$SCRIPT_DIR/templates/tenant.env.tmpl" \
      "ORG=$ORG" "CREATED_AT=$created_at" "COMPOSE_FILE=$compose_file" "DAEMON_BASE_IMAGE=$IMAGE" \
      "DAEMON_IMAGE=$daemon_image" "DAEMON_HOSTNAME=$hostname" "DAEMON_PASSWORD=$password" \
      "RELAY_ENDPOINT=$RELAY_ENDPOINT" "RELAY_USE_TLS=$RELAY_USE_TLS" "RELAY_DOMAIN=$RELAY_DOMAIN"
    cloud_tenant_env
  } | remote_write_env

  # 6. Start the daemon.
  log "starting the daemon"
  remote_compose up -d --build >&2 || { print_daemon_logs; die "compose up failed (host kept)"; }
  if ! wait_for 180 "daemon healthy" daemon_is_healthy; then
    print_daemon_logs
    die "daemon not healthy after 180s (host kept for inspection, see $LEDGER)"
  fi

  # 7. Agent configuration (task 3: opencode and Chinese models) goes here.

  # 8. Enroll with the Hub. hub.execute is the one permission dispatch needs.
  log "enrolling with $HUB_ORIGIN"
  local connect
  if ! connect=$(remote_compose_with_hub_key exec -T -e ZENTLINK_HUB_API_KEY --user zentlink daemon \
    zentlink hub connect "$HUB_ORIGIN" --permission hub.execute --json 2>&1); then
    printf '%s\n' "$connect" >&2
    die "hub enrollment failed (host kept); the hub's reason is above"
  fi
  if ! wait_for 90 "hub connected" hub_is_connected_with_execute; then
    daemon_cli hub status >&2 || true
    die "daemon did not reach state connected with hub.execute in 90s (host kept)"
  fi
  local daemon_id
  daemon_id=$(daemon_cli hub status --json | jq -r '.[0].daemonId')

  # 9. Pairing link for the customer's phone.
  local url
  url=$(pairing_url) || die "could not create a pairing link; run: $0 pair --org $ORG"

  # 10. Ledger.
  ledger_set "$LEDGER" HUB_DAEMON_ID "$daemon_id"
  ledger_set "$LEDGER" STATE active

  # 11. What to send the customer.
  log "done: $ORG is provisioned"
  printf 'org:           %s\n' "$ORG"
  printf 'hub daemon:    %s (%s)\n' "$hostname" "$daemon_id"
  printf 'pairing link:  %s\n' "$url"
}

# --- status ------------------------------------------------------------------

cmd_status() {
  require_cmd jq
  load_tenant
  printf 'org:       %s\n' "$ORG"
  printf 'ledger:    %s\n' "$(ledger_get "$LEDGER" STATE)"
  printf 'provider:  %s %s %s\n' "$PROVIDER" "$INSTANCE_ID" "$HOST"
  local host_state
  host_state=$(cloud_instance_status)
  printf 'host:      %s\n' "$host_state"
  [ "$host_state" = running ] || return 0
  printf 'image:     %s\n' "$(ledger_get "$LEDGER" DAEMON_BASE_IMAGE)"
  printf 'daemon:    %s\n' "$(daemon_health || echo unknown)"
  printf 'hub:       %s\n' "$(hub_state || echo unknown)"
}

# --- pair --------------------------------------------------------------------

cmd_pair() {
  require_cmd jq
  load_tenant
  pairing_url
}

# --- upgrade -----------------------------------------------------------------

cmd_upgrade() {
  require_cmd jq
  [ -n "$IMAGE" ] || die "--image is required"
  load_tenant
  local previous
  previous=$(ledger_get "$LEDGER" DAEMON_BASE_IMAGE)
  log "upgrading $ORG: $previous -> $IMAGE"
  remote_env_set DAEMON_BASE_IMAGE "$IMAGE"
  # A failed build or pull happens before compose replaces the container, so
  # the old daemon keeps running; put .env back so it matches the ledger.
  if ! remote_compose up -d --build >&2; then
    remote_env_set DAEMON_BASE_IMAGE "$previous"
    die "could not build or start $IMAGE; .env restored, the daemon still runs $previous"
  fi
  if ! wait_for 180 "daemon healthy" daemon_is_healthy; then
    print_daemon_logs
    die "daemon not healthy on $IMAGE; roll back with: $0 upgrade --org $ORG --image $previous"
  fi
  ledger_set "$LEDGER" DAEMON_BASE_IMAGE "$IMAGE"
  ledger_set "$LEDGER" UPGRADED_AT "$(now_utc)"
  wait_for 90 "hub connected" hub_is_connected_with_execute ||
    warn "daemon is healthy but not connected to the hub yet; check: $0 status --org $ORG"
}

# --- destroy -----------------------------------------------------------------

cmd_destroy() {
  require_cmd jq
  load_tenant
  if [ "$YES" -ne 1 ]; then
    local answer
    printf 'Destroy %s (%s)? This deletes the host after a snapshot. Type the org slug: ' \
      "$ORG" "$INSTANCE_ID" >/dev/tty
    IFS= read -r answer </dev/tty
    [ "$answer" = "$ORG" ] || die "aborted"
  fi

  # 1. Leave the Hub first. A non-forced disconnect notifies the Hub, which
  #    revokes the daemon there and frees its quota.
  if [ "$(cloud_instance_status)" = running ] && daemon_is_healthy; then
    log "disconnecting from the hub"
    if ! daemon_cli hub disconnect --json >&2; then
      [ "$FORCE" -eq 1 ] || die "hub disconnect failed; fix it or rerun with --force and revoke the daemon in the hub console"
      warn "hub disconnect failed: revoke $(ledger_get "$LEDGER" HUB_DAEMON_ID) in the hub console"
    fi
  else
    [ "$FORCE" -eq 1 ] || die "the daemon is not running, so it cannot leave the hub; rerun with --force and revoke it in the hub console"
    warn "daemon not running: revoke $(ledger_get "$LEDGER" HUB_DAEMON_ID) in the hub console"
  fi

  # 2. Snapshot, kept 7 days. Stop the daemon first so the data is consistent.
  local stamp archive snapshot delete_after
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  archive="$TENANTS_DIR/archived/$ORG-$stamp"
  delete_after=$(date_in_days 7)
  if [ "$(cloud_instance_status)" = running ]; then
    log "stopping the daemon"
    remote_compose stop >&2 || warn "compose stop failed; snapshotting a running daemon"
  fi
  log "snapshotting data"
  snapshot=$(cloud_snapshot "$archive") || die "snapshot failed; nothing was deleted (start it again with compose up -d)"

  # 3. The host.
  log "deleting host $INSTANCE_ID"
  cloud_delete_instance

  # 4. Ledger moves to archived/.
  ledger_set "$LEDGER" STATE destroyed
  ledger_set "$LEDGER" DESTROYED_AT "$(now_utc)"
  ledger_set "$LEDGER" SNAPSHOT "$snapshot"
  ledger_set "$LEDGER" SNAPSHOT_DELETE_AFTER "$delete_after"
  mv "$LEDGER" "$archive.env"
  log "done: $ORG destroyed; ledger at $archive.env"
  printf 'snapshot: %s\ndelete the snapshot after %s\n' "$snapshot" "$delete_after"
}

case "$COMMAND" in
  create) cmd_create ;;
  status) cmd_status ;;
  pair) cmd_pair ;;
  upgrade) cmd_upgrade ;;
  destroy) cmd_destroy ;;
  -h | --help | help) usage 0 ;;
  *) die "unknown command: $COMMAND" ;;
esac
