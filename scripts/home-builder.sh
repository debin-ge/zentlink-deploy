#!/usr/bin/env bash
# Builds the website from zentlink-home and publishes its dist/ for Caddy to
# serve. Runs inside the home-builder container (compose.yml, profile "home");
# see README.md, "官网".
#
# Every HOME_BUILD_INTERVAL seconds it fetches HOME_REF and builds only when the
# commit differs from the published one. Each build lands in its own
# releases/<time>-<commit> directory, and the "current" symlink Caddy serves
# switches to it in one rename. A build that fails leaves the previous site in
# place.
set -euo pipefail

repo=${HOME_REPO:?HOME_REPO is not set}
ref=${HOME_REF:-main}
interval=${HOME_BUILD_INTERVAL:-600}
src=/work/src
site=/srv/home
keep=3

log() { printf '[home-builder] %s\n' "$*" >&2; }

build_once() {
  if [ ! -d "$src/.git" ]; then
    # $src is a volume mount point: empty it rather than removing it.
    find "$src" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    git clone --quiet --branch "$ref" -- "$repo" "$src"
  fi
  git -C "$src" fetch --quiet origin "$ref"
  git -C "$src" reset --quiet --hard FETCH_HEAD
  local commit
  commit=$(git -C "$src" rev-parse --short=12 HEAD)

  # The published release name ends in its commit.
  local published
  published=$(readlink "$site/current" 2>/dev/null || true)
  if [ "${published##*-}" = "$commit" ]; then
    log "$commit is already published"
    return
  fi

  git -C "$src" clean -qfdx
  log "building $commit"
  # The site's own dependencies come from its lockfile. Install scripts are
  # skipped: the build needs none of them.
  (cd "$src" && npm ci --ignore-scripts --no-audit --no-fund --loglevel=error && npm run build)

  local release
  release="releases/$(date -u +%Y%m%dT%H%M%SZ)-$commit"
  mkdir -p "$site/releases"
  cp -a "$src/dist" "$site/$release"
  ln -sfn "$release" "$site/current.tmp"
  mv -Tf "$site/current.tmp" "$site/current"
  log "published $release"

  # Keep the newest few releases for a manual rollback.
  find "$site/releases" -mindepth 1 -maxdepth 1 -type d | sort | head -n "-$keep" | xargs -r rm -rf
}

# One build in its own process, so errexit applies to every step of it.
if [ "${1:-}" = once ]; then
  build_once
  exit
fi

while true; do
  if ! "$0" once; then
    log "build failed; keeping the previous site"
  fi
  log "next check in ${interval}s"
  sleep "$interval"
done
