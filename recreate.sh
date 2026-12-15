#!/usr/bin/env bash
# recreate.sh — apply staged compose/.env changes to the codex stack.
#
# A detached sibling survives replacement of this container.
set -euo pipefail

force_recreate=0
case "$#:${1-}" in
  0:) ;;
  1:--force-recreate) force_recreate=1 ;;
  1:--help)
    echo 'Usage: recreate.sh [--force-recreate]'
    echo 'Requires every loaded Codex thread and descendant to be idle.'
    exit 0 ;;
  *) echo 'Usage: recreate.sh [--force-recreate]' >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Ignore HOST_STACK_DIR inherited from a different stack.
HOST_STACK_DIR="${SCRIPT_DIR}"

in_self() { [[ -f /.dockerenv && "$(cat /etc/hostname 2>/dev/null)" == "$(docker inspect codex --format '{{.Config.Hostname}}' 2>/dev/null)" ]]; }

codex_identity() {
  docker inspect codex --format '{{.Id}} {{.State.StartedAt}}'
}

require_codex_identity() {
  local observed
  observed="$(codex_identity)" || return 1
  if [[ "$observed" != "$1 $2" ]]; then
    echo 'Cannot recreate Codex: container identity/start time changed; obtain fresh readiness.' >&2
    return 1
  fi
}

codex_image() {
  local image
  image="$(docker inspect "$1" --format '{{.Image}}')" || return 1
  [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo 'Cannot recreate Codex: exact running image ID is unavailable.' >&2
    return 1
  }
  printf '%s' "$image"
}

# Check after the sibling delay, even when forcing an update. Earlier images
# silently ignored unknown options and exited zero for a connected bridge.
guarded_codex_up() {
  local expected_id="$1" expected_started="$2" force="$3"
  local -a compose_args=(up -d --remove-orphans)
  [[ "$force" != 1 ]] || compose_args+=(--force-recreate)
  docker compose config -q
  require_codex_identity "$expected_id" "$expected_started"
  local proof
  if ! proof="$(docker exec "$expected_id" /usr/local/bin/codex-rc-status --require-idle)" ||
      [[ "$proof" != codex-idle-v1 ]]; then
    echo 'Cannot recreate Codex: idle check failed or running image lacks support.' >&2
    return 1
  fi
  require_codex_identity "$expected_id" "$expected_started"
  docker compose "${compose_args[@]}"
}

expected_identity="$(codex_identity)"
read -r expected_id expected_started extra <<< "$expected_identity"
if [[ ! "$expected_id" =~ ^[0-9a-f]{64}$ || -z "$expected_started" || -n "${extra:-}" ]]; then
  echo 'Cannot recreate Codex: exact container ID/start time is unavailable.' >&2
  exit 1
fi

# Validate before removing a stale sibling or starting any container. Validate
# again in the sibling in case the config changes during the handoff delay.
( cd "${HOST_STACK_DIR}" && docker compose config -q )

sibling_status="$(docker inspect codex-recreate --format '{{.State.Status}}' 2>/dev/null || true)"
case "${sibling_status}" in
  ''|exited|dead) ;;
  *)
    echo "Cannot recreate Codex: codex-recreate is ${sibling_status}; let it finish and inspect docker logs codex-recreate." >&2
    exit 1
    ;;
esac

if in_self; then
  image="$(codex_image "$expected_id")"
  echo "THIS container will be recreated: the paired ChatGPT host drops and"
  echo "reconnects automatically in ~30-60s."
  # Keep the sibling around after it exits: with --rm a failed recreate
  # deletes its own logs and leaves nothing to look at.
  if [[ -n "${sibling_status}" ]]; then
    # Without --force Docker also protects a job that restarted after inspect.
    docker rm codex-recreate >/dev/null
  fi
  # Pass the reviewed function body and fixed arguments into the sibling;
  # no public skip-guard/internal-direct flag can bypass the handoff contract.
  sibling_command="$(declare -f codex_identity require_codex_identity guarded_codex_up)
set -euo pipefail
sleep 2
guarded_codex_up \"\$1\" \"\$2\" \"\$3\""
  docker run -d \
    --name codex-recreate \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${HOST_STACK_DIR}:${HOST_STACK_DIR}" \
    -w "${HOST_STACK_DIR}" \
    --entrypoint bash \
    "${image}" \
    -c "$sibling_command" codex-recreate "$expected_id" "$expected_started" "$force_recreate" >/dev/null
  echo "Sibling launched (codex-recreate). If the stack does not come back:"
  echo "  docker logs codex-recreate"
else
  ( cd "${SCRIPT_DIR}" && guarded_codex_up "$expected_id" "$expected_started" "$force_recreate" )
fi
