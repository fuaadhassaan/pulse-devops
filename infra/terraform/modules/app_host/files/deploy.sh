#!/usr/bin/env bash
#
# /opt/pulse/deploy.sh - roll the app container to a new image, with automatic rollback.
#
#   deploy.sh <image-ref>   deploy that image (e.g. ghcr.io/fuaadhassaan/pulse:sha-1a2b3c4)
#   deploy.sh rollback      go back to the previously healthy image
#   deploy.sh status        print current and previous image
#
# Invoked by CI through SSM Run Command, and by cloud-init on first boot.
# The last two healthy images are recorded in /opt/pulse/state.
#
# Exit codes: 0 deployed and healthy | 1 new image unhealthy, rolled back |
#             2 usage or pull error, nothing changed | 3 rollback also failed
set -euo pipefail

readonly STATE_DIR=/opt/pulse/state
readonly ENV_FILE=/etc/pulse/app.env
readonly CONFIG_FILE=/etc/pulse/deploy.env
readonly CONTAINER=pulse
readonly HEALTH_URL=http://127.0.0.1/health
readonly HEALTH_TIMEOUT_SECONDS=60

# shellcheck source=/dev/null
source "${CONFIG_FILE}" # AWS_REGION, LOG_GROUP

log() { printf '%s deploy: %s\n' "$(date -u +%FT%TZ)" "$*"; }

run_container() {
  local image="$1"
  # Replace the running container. On a single host this is a few seconds of
  # downtime; see README "Deployment & Rollback Strategy" for the zero-downtime path.
  docker stop --time 15 "${CONTAINER}" >/dev/null 2>&1 || true
  docker container rm "${CONTAINER}" >/dev/null 2>&1 || true
  docker run -d \
    --name "${CONTAINER}" \
    --restart unless-stopped \
    --publish 80:8080 \
    --env-file "${ENV_FILE}" \
    --read-only --tmpfs /tmp:rw,noexec,nosuid,size=16m \
    --cap-drop ALL --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.75 --pids-limit 256 \
    --stop-timeout 15 \
    --log-driver awslogs \
    --log-opt awslogs-region="${AWS_REGION}" \
    --log-opt awslogs-group="${LOG_GROUP}" \
    --log-opt awslogs-stream="${CONTAINER}-$(date -u +%Y%m%dT%H%M%S)" \
    --log-opt mode=non-blocking --log-opt max-buffer-size=4m \
    "${image}" >/dev/null
}

wait_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT_SECONDS))
  while ((SECONDS < deadline)); do
    if curl -fsS --max-time 2 "${HEALTH_URL}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

current_image() { cat "${STATE_DIR}/current" 2>/dev/null || true; }
previous_image() { cat "${STATE_DIR}/previous" 2>/dev/null || true; }

deploy() {
  local image="$1" current
  current="$(current_image)"
  log "deploying ${image} (current: ${current:-none})"

  if ! docker pull --quiet "${image}"; then
    log "ERROR: cannot pull ${image}; nothing changed"
    exit 2
  fi

  run_container "${image}"
  if wait_healthy; then
    if [[ "${image}" != "${current}" ]]; then
      if [[ -n "${current}" ]]; then printf '%s\n' "${current}" >"${STATE_DIR}/previous"; fi
      printf '%s\n' "${image}" >"${STATE_DIR}/current"
    fi
    log "OK: ${image} is healthy"
    # Keep recent images for fast rollback; drop anything older than a week.
    docker image prune -af --filter "until=168h" >/dev/null 2>&1 || true
    return 0
  fi

  log "ERROR: ${image} failed its health check within ${HEALTH_TIMEOUT_SECONDS}s; last logs:"
  docker logs --tail 30 "${CONTAINER}" 2>&1 || true
  if [[ -z "${current}" ]]; then
    log "no previous image to roll back to"
    exit 3
  fi
  log "rolling back to ${current}"
  run_container "${current}"
  if wait_healthy; then
    log "rolled back to ${current}"
    exit 1
  fi
  log "CRITICAL: rollback image ${current} is unhealthy too"
  exit 3
}

main() {
  mkdir -p "${STATE_DIR}"
  case "${1:-}" in
    "" | -h | --help)
      sed -n '3,13p' "$0"
      exit 2
      ;;
    status)
      printf 'current:  %s\nprevious: %s\n' "$(current_image)" "$(previous_image)"
      docker ps --filter "name=^${CONTAINER}$" --format 'running:  {{.Image}} ({{.Status}})'
      ;;
    rollback)
      local previous
      previous="$(previous_image)"
      if [[ -z "${previous}" ]]; then
        log "no previous image recorded"
        exit 2
      fi
      deploy "${previous}"
      ;;
    *)
      deploy "$1"
      ;;
  esac
}

main "$@"
