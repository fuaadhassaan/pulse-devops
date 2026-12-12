#!/usr/bin/env bash
#
# Zero-downtime rolling update + rollback demo on a local k3d cluster.
#
#   1. create a k3d cluster (Traefik ingress and metrics-server are built in)
#   2. build two image versions (1.0.0 and 1.1.0) and import them into the cluster
#   3. deploy 1.0.0 with `kubectl apply -k k8s/overlays/local`
#   4. roll out 1.1.0 while a client hammers the ingress, counting every non-200
#   5. `kubectl rollout undo` back to 1.0.0, again under load
#
# Requires: docker, k3d, kubectl, curl. Run from the repository root:
#   bash k8s/demo/rollout-demo.sh            # keep the cluster afterwards
#   CLEANUP=1 bash k8s/demo/rollout-demo.sh  # delete it at the end
set -euo pipefail

readonly CLUSTER=pulse
readonly NS=pulse
readonly HOST_PORT=8081
readonly URL="http://localhost:${HOST_PORT}/"
readonly HOST_HEADER="Host: pulse.localhost"
WORK="$(mktemp -d)"
readonly WORK

cleanup() {
  if [[ -n "${LOAD_PID:-}" ]]; then kill "${LOAD_PID}" 2>/dev/null || true; fi
  rm -rf "${WORK}"
  if [[ "${CLEANUP:-0}" == 1 ]]; then k3d cluster delete "${CLUSTER}" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT

section() { printf '\n==== %s ====\n' "$*"; }
# run CMD...: print the command like a terminal session, then run it
run() {
  printf '$ %s\n' "$*"
  "$@"
}

served_version() {
  curl -fsS --max-time 2 -H "${HOST_HEADER}" "${URL}" | sed -E 's/.*"version":"([^"]+)".*/\1/'
}

# Background client: one request after another until stopped, one status code per line.
start_load() {
  local out="$1"
  : >"${out}"
  (
    while [[ ! -f "${WORK}/stop" ]]; do
      curl -s -o /dev/null -w '%{http_code}\n' --max-time 2 -H "${HOST_HEADER}" "${URL}" >>"${out}" || echo "000" >>"${out}"
    done
  ) &
  LOAD_PID=$!
}

stop_load() {
  local out="$1" total failed
  touch "${WORK}/stop"
  wait "${LOAD_PID}" 2>/dev/null || true
  rm -f "${WORK}/stop"
  LOAD_PID=""
  total=$(wc -l <"${out}")
  failed=$(grep -vc '^200$' "${out}" || true)
  printf 'requests during rollout: %d, non-200 responses: %d\n' "${total}" "${failed}"
  if ((failed > 0)); then
    printf 'status codes seen:\n'
    sort "${out}" | uniq -c
    return 1
  fi
}

section "Cluster"
if ! k3d cluster list "${CLUSTER}" >/dev/null 2>&1; then
  run k3d cluster create "${CLUSTER}" --agents 2 --port "${HOST_PORT}:80@loadbalancer" --wait
fi
run kubectl get nodes -o wide

section "Build and import two versions"
for v in 1.0.0 1.1.0; do
  run docker build --quiet --build-arg APP_VERSION="${v}" -t "pulse:${v}" .
done
run k3d image import pulse:1.0.0 pulse:1.1.0 --cluster "${CLUSTER}"

section "Deploy 1.0.0"
if [[ ! -f k8s/overlays/local/secret.env ]]; then
  # Secret value generated locally, never committed (secret.env is git-ignored).
  printf 'CHAOS_TOKEN=%s\n' "$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')" >k8s/overlays/local/secret.env
fi
run kubectl apply -k k8s/overlays/local
run kubectl -n "${NS}" annotate deployment/pulse kubernetes.io/change-cause="deploy 1.0.0" --overwrite
run kubectl -n "${NS}" rollout status deployment/pulse --timeout=180s
for _ in $(seq 1 60); do served_version >/dev/null 2>&1 && break; sleep 2; done
printf 'ingress serves version: %s\n' "$(served_version)"
run kubectl -n "${NS}" get deploy,rs,pods,svc,ingress,hpa,pdb -o wide

section "Rolling update 1.0.0 -> 1.1.0 under load"
start_load "${WORK}/update.log"
sleep 2
run kubectl -n "${NS}" set image deployment/pulse pulse=pulse:1.1.0
run kubectl -n "${NS}" annotate deployment/pulse kubernetes.io/change-cause="update to 1.1.0" --overwrite
run kubectl -n "${NS}" rollout status deployment/pulse --timeout=180s
sleep 5
stop_load "${WORK}/update.log"
printf 'ingress serves version: %s\n' "$(served_version)"
run kubectl -n "${NS}" rollout history deployment/pulse

section "Rollback with kubectl rollout undo under load"
start_load "${WORK}/undo.log"
sleep 2
run kubectl -n "${NS}" rollout undo deployment/pulse
run kubectl -n "${NS}" rollout status deployment/pulse --timeout=180s
sleep 5
stop_load "${WORK}/undo.log"
printf 'ingress serves version: %s\n' "$(served_version)"
run kubectl -n "${NS}" rollout history deployment/pulse

section "Final state"
run kubectl -n "${NS}" get pods -o custom-columns='POD:.metadata.name,IMAGE:.spec.containers[0].image,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount'
run kubectl -n "${NS}" get hpa pulse
printf '\nDone. Zero failed requests during both the update and the rollback.\n'
