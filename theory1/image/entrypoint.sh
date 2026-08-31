#!/usr/bin/env bash
# theory1 comparison container (case 04522659).
#
# Compares two independently-sourced PCI addresses for the SAME logical
# interface name on THIS pod:
#
#   "front desk B" (device plugin)  -- this container's own PCIDEVICE_* env
#     var, injected by kubelet because of THIS container's own
#     resources.requests/limits entry for the shared resourceName.
#
#   "front desk A" (Multus)         -- fetched live from this pod's own
#     k8s.v1.cni.cncf.io/network-status annotation via the API server,
#     filtered to TARGET_IFACE -- i.e. the VF Multus actually attached into
#     the pod's shared network namespace under that interface name.
#
# If they don't match, this container is holding cgroup/RDMA-device access
# to a different VF than the one that's actually plugged in under its name
# -- which is the exact "No such device" / "EAL: Bus (pci) probe failed"
# signature from the customer's vl1/l2rt logs. On mismatch this exits
# non-zero (kubelet restarts it) to mirror the real crash-loop behavior.
#
# Required env vars (set per-container in the StatefulSet):
#   CTR_NAME       - label used in log lines, e.g. ctr-net-a
#   TARGET_IFACE   - the interface name (from k8s.v1.cni.cncf.io/networks)
#                    this container is meant to use, e.g. net-a
#   PCI_ENV_VAR    - name of this container's own PCIDEVICE_OPENSHIFT_IO_*
#                    env var
#   POD_NAME / POD_NAMESPACE - via fieldRef, standard downward API

set -uo pipefail

: "${CTR_NAME:?must set CTR_NAME}"
: "${TARGET_IFACE:?must set TARGET_IFACE}"
: "${PCI_ENV_VAR:?must set PCI_ENV_VAR}"
: "${POD_NAME:?must set POD_NAME}"
: "${POD_NAMESPACE:?must set POD_NAMESPACE}"

TOKEN_FILE=/var/run/secrets/kubernetes.io/serviceaccount/token
CA_FILE=/var/run/secrets/kubernetes.io/serviceaccount/ca.crt
API="https://${KUBERNETES_SERVICE_HOST}:${KUBERNETES_SERVICE_PORT}"

log() { echo "[$(date -Iseconds)] [${CTR_NAME}] $*"; }

log "starting, target interface=${TARGET_IFACE}"

# Front desk B: what THIS container's own device-plugin allocation gave us.
OWN_PCI="$(eval echo "\${${PCI_ENV_VAR}:-}" | cut -d, -f1)"
log "front-desk-B (own ${PCI_ENV_VAR}): ${OWN_PCI:-<empty>}"

if [ -z "${OWN_PCI}" ]; then
  log "RESULT=INCONCLUSIVE reason=no_pcidevice_env"
  sleep infinity
fi

TOKEN="$(cat "${TOKEN_FILE}")"

# Front desk A: ask the API server what Multus actually attached, for THIS
# pod, live -- not cached, not assumed. Retry briefly since network-status
# is written by multus-daemon a moment after pod creation.
ATTACHED_PCI=""
RAW_NETSTATUS=""
for attempt in $(seq 1 30); do
  RESP="$(curl -sSf --cacert "${CA_FILE}" -H "Authorization: Bearer ${TOKEN}" \
    "${API}/api/v1/namespaces/${POD_NAMESPACE}/pods/${POD_NAME}" 2>/dev/null)"
  if [ -n "${RESP}" ]; then
    RAW_NETSTATUS="$(echo "${RESP}" | jq -r '.metadata.annotations["k8s.v1.cni.cncf.io/network-status"] // empty')"
    if [ -n "${RAW_NETSTATUS}" ]; then
      ATTACHED_PCI="$(echo "${RAW_NETSTATUS}" | jq -r --arg iface "${TARGET_IFACE}" \
        '.[] | select(.interface==$iface) | ."device-info".pci."pci-address" // empty' 2>/dev/null)"
      [ -n "${ATTACHED_PCI}" ] && break
    fi
  fi
  log "waiting for network-status to include interface=${TARGET_IFACE} (attempt ${attempt}/30)"
  sleep 1
done

log "front-desk-A (network-status for ${TARGET_IFACE}): ${ATTACHED_PCI:-<empty>}"

if [ -z "${ATTACHED_PCI}" ]; then
  log "RESULT=INCONCLUSIVE reason=network_status_never_populated own_pci=${OWN_PCI}"
  log "raw network-status was: ${RAW_NETSTATUS:-<empty>}"
  sleep infinity
fi

if [ "${OWN_PCI}" = "${ATTACHED_PCI}" ]; then
  log "RESULT=MATCH iface=${TARGET_IFACE} pci=${OWN_PCI}"
  log "entering steady state"
  sleep infinity
else
  log "RESULT=MISMATCH iface=${TARGET_IFACE} own_pci=${OWN_PCI} attached_pci=${ATTACHED_PCI}"
  log "Failed to retrieve port by PCI address! port_pci=${OWN_PCI} error=No such device"
  log "raw network-status was: ${RAW_NETSTATUS}"
  exit 1
fi
