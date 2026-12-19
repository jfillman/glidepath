#!/usr/bin/env bash
# Starts the glidepath-relay image as the chart runs it (non-root, read-only root filesystem, no capabilities) and
# checks that it answers /healthz. Usage: smoke-relay.sh <image> [platform] [pull-policy]
#
# The relay cannot reach a cluster here, so this is the strongest check that needs none: main() builds its client from
# the in-cluster config, which needs KUBERNETES_SERVICE_HOST/PORT and a readable service-account token file and does
# not connect (the CA file is only logged when missing), then listens on :8080. A fake token file and a dead address
# are enough to get that far. /healthz never calls the Kubernetes API, so this proves the binary starts, runs as the
# image's non-root user and serves HTTP on this architecture. It does NOT prove it can read a release record or reach
# the broker; those need a cluster.
set -euo pipefail
image="${1:?usage: smoke-relay.sh <image> [platform] [pull-policy]}"
platform="${2:-}"
pull="${3:-missing}"

work="$(mktemp -d)"
cid=""
cleanup() {
  [ -z "${cid}" ] || docker rm -f "${cid}" >/dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT

printf 'smoke-test-token' > "${work}/token"
chmod 0644 "${work}/token"

args=(run -d --pull "${pull}" --read-only --cap-drop ALL --security-opt no-new-privileges
  -e KUBERNETES_SERVICE_HOST=127.0.0.1 -e KUBERNETES_SERVICE_PORT=443
  -e CDEVENTS_BROKER_URL=http://127.0.0.1:9/ -e FACTS_MODE=shadow
  -v "${work}/token:/var/run/secrets/kubernetes.io/serviceaccount/token:ro"
  -p 127.0.0.1::8080)
[ -z "${platform}" ] || args+=(--platform "${platform}")
cid="$(docker "${args[@]}" "${image}")"

# The image's own user, as the running container reports it.
user="$(docker inspect --format '{{.Config.User}}' "${cid}")"
case "${user}" in
  nonroot:nonroot | 65532 | 65532:65532) echo "image user: ${user}" ;;
  *) echo "image user is '${user}', expected nonroot:nonroot"; exit 1 ;;
esac

port="$(docker port "${cid}" 8080/tcp | head -n1 | sed 's/.*://')"
[[ "${port}" =~ ^[0-9]+$ ]] || { echo "no published port for ${image}"; docker logs "${cid}" || true; exit 1; }

ok=""
for _ in $(seq 1 30); do
  if [ "$(docker inspect --format '{{.State.Running}}' "${cid}")" != true ]; then
    echo "the relay exited before answering:"; docker logs "${cid}" || true; exit 1
  fi
  if [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" || true)" = 200 ]; then ok=1; break; fi
  sleep 1
done
[ -n "${ok}" ] || { echo "/healthz did not answer 200 in 30s:"; docker logs "${cid}" || true; exit 1; }

# The running process's uid, read on the host (best effort: a runner without host PID visibility prints nothing).
pid="$(docker inspect --format '{{.State.Pid}}' "${cid}")"
uid="$(ps -o uid= -p "${pid}" 2>/dev/null | tr -d ' ' || true)"
if [ -n "${uid}" ] && [ "${uid}" != 65532 ]; then echo "the relay runs as uid ${uid}, expected 65532"; exit 1; fi
echo "relay answered /healthz 200 as uid ${uid:-unknown} (${image}${platform:+ on ${platform}})"
