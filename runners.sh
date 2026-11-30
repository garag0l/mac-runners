#!/usr/bin/env bash
# Ephemeral self-hosted GitHub Actions runners on a Mac, inside a colima Linux VM.
#
# Each slot is a container from GitHub's official image (ghcr.io/actions/actions-runner)
# that registers with --ephemeral, takes exactly one job, and is then removed. The
# supervisor loop below starts a fresh one in its place, so no state carries from job
# to job. Registration tokens come from the `gh` CLI on the Mac (they expire in an
# hour and can only register a runner); no long-lived token is stored anywhere.
#
#   runners.sh up        run the supervisor in the foreground (launchd runs this)
#   runners.sh status    list slots and the runners GitHub sees
#   runners.sh down      stop the slots and remove their registrations
#
# Settings (env): RUNNER_REPO (owner/name), RUNNER_SLOTS (default 3),
# RUNNER_LABELS (default self-hosted,linux,ARM64,mac-colima), COLIMA_PROFILE (default runners),
# RUNNER_VERSION (default pinned below).
set -euo pipefail

REPO=${RUNNER_REPO:?set RUNNER_REPO=owner/name}
SLOTS=${RUNNER_SLOTS:-3}
LABELS=${RUNNER_LABELS:-self-hosted,linux,ARM64,mac-colima}
PROFILE=${COLIMA_PROFILE:-runners}
VERSION=${RUNNER_VERSION:-2.338.2}
IMAGE=ghcr.io/actions/actions-runner:$VERSION
PREFIX=gha-$(echo "$REPO" | tr '/' '-')
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
D() { docker --context "colima-$PROFILE" "$@"; }
log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

ensure_vm() {
  if ! colima status -p "$PROFILE" >/dev/null 2>&1; then
    log "starting colima profile $PROFILE"
    # colima start makes its VM the default docker context; keep whatever the user had.
    local prev; prev=$(docker context show 2>/dev/null || true)
    colima start "$PROFILE" >/dev/null
    [ -n "$prev" ] && docker context use "$prev" >/dev/null 2>&1 || true
  fi
  # Job containers (services:, docker actions) see the work dir by its VM path, so it must exist there.
  colima ssh -p "$PROFILE" -- sudo install -d -o 1001 -g 1001 /opt/gha >/dev/null
}

token() { gh api -X POST "repos/$REPO/actions/runners/registration-token" --jq .token; }

start_slot() {
  local n=$1 name work tok sockgid
  name="$PREFIX-$n-$(date +%s)"
  work="/opt/gha/$PREFIX-$n"
  tok=$(token)
  sockgid=$(colima ssh -p "$PROFILE" -- stat -c %g /var/run/docker.sock)
  # --network host: service containers publish ports on the VM, and job steps reach them on localhost
  # just as on GitHub's own machines. Same work path inside and out, for the same reason.
  D run -d --rm --name "$PREFIX-$n" --label "gha.slot=$n" --network host \
    --group-add "$sockgid" -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$work:$work" -e RUNNER_TOKEN="$tok" -e WORK="$work" \
    "$IMAGE" bash -c '
      sudo install -d -o runner -g runner "$WORK" 2>/dev/null || true
      ./config.sh --unattended --ephemeral --replace --disableupdate \
        --url "https://github.com/'"$REPO"'" --token "$RUNNER_TOKEN" \
        --name "'"$name"'" --labels "'"$LABELS"'" --work "$WORK" >/dev/null
      unset RUNNER_TOKEN
      exec ./run.sh' >/dev/null
  log "slot $n: started $name"
}

up() {
  ensure_vm
  D pull -q "$IMAGE" >/dev/null
  trap 'log "supervisor stopping"; exit 0' INT TERM
  log "supervising $SLOTS slot(s) for $REPO ($LABELS)"
  while :; do
    for n in $(seq 1 "$SLOTS"); do
      if ! D ps -q --filter "name=^$PREFIX-$n\$" | grep -q .; then
        start_slot "$n" || log "slot $n: start failed, retrying"
      fi
    done
    sleep 10
  done
}

status() {
  D ps --filter "name=^$PREFIX-" --format '{{.Names}}  {{.Status}}'
  gh api "repos/$REPO/actions/runners" --jq '.runners[] | "\(.name)  \(.status)  busy=\(.busy)"'
}

down() {
  D ps -q --filter "name=^$PREFIX-" | xargs -r docker --context "colima-$PROFILE" rm -f >/dev/null
  # Offline ephemeral registrations GitHub still lists.
  gh api "repos/$REPO/actions/runners" --jq ".runners[] | select(.name | startswith(\"$PREFIX-\")) | .id" |
    while read -r id; do gh api -X DELETE "repos/$REPO/actions/runners/$id" >/dev/null; done
  log "stopped"
}

case "${1:-}" in up) up ;; status) status ;; down) down ;; *) sed -n '2,15p' "$0"; exit 1 ;; esac
