#!/usr/bin/env bash
# theory1-420-diff reproducer driver - 2-containers, DIFFERENT-policy variant
# (case 04522659).
#
# Drives sriov-420-diff-test-2-containers (manifests/21-statefulset-2-containers.yaml):
# ctr-net-a on pool A (sriov_netdevice_enp66s0f0np0, 32 VFs) and ctr-net-b on
# pool B (sriov_netdevice_enp66s0f1np1, 3 VFs) -- two DISJOINT pools, so a
# multus-cni sort-order VF swap between these two containers is not possible.
# This isolates whether a failure still occurs without that precondition
# (matching the real ctr-l2rt/ctr-l1hi po-uprt-0 layout from the
# "notWorking"/NUMA-suspect environment), on a 4.20 cluster where the
# original same-pool theory1 reproducer ran clean for 1200+ restarts.
#
# Same mechanics as ../../theory1/reproducer/run-theory1-reproducer-2-containers.sh:
# deletes/recreates the pod each round, waits for Running (not Ready -- a
# mismatched/failed container is expected to crash by design), polls
# container logs (current + --previous) for a RESULT= line, tallies
# MATCH/MISMATCH/INCONCLUSIVE per container, and saves a full evidence bundle
# (pod.yaml, pod describe, node name, full container logs) for every
# non-clean round under theory1-420-diff-artifacts-2-containers-<timestamp>/.
#
# Runs forever until Ctrl+C, then prints a final summary.

set -uo pipefail

RUN_STAMP="$(date +%Y%m%d-%H%M%S)"
LOGFILE="$(pwd)/theory1-420-diff-reproducer-2-containers-${RUN_STAMP}.log"
MISMATCH_LOGFILE="$(pwd)/theory1-420-diff-mismatches-2-containers-${RUN_STAMP}.log"
ARTIFACT_DIR="$(pwd)/theory1-420-diff-artifacts-2-containers-${RUN_STAMP}"
mkdir -p "${ARTIFACT_DIR}"
exec > >(tee -a "${LOGFILE}") 2>&1
echo ">>> Logging all output additionally to: ${LOGFILE}"
echo ">>> Every mismatch's exact PCI pairs additionally appended to: ${MISMATCH_LOGFILE}"
echo ">>> Full evidence bundle (pod yaml/describe/node/full logs) for every non-clean round saved under: ${ARTIFACT_DIR}/round-<N>-<result>/"

NAMESPACE="sriov-420-diff-poc"
POD="sriov-420-diff-test-2-containers-0"
CONTAINERS=("ctr-net-a" "ctr-net-b")
RUNNING_TIMEOUT=60
RESULT_POLL_TIMEOUT=40
RESULT_POLL_INTERVAL=2
SLEEP_BETWEEN_ROUNDS=3

declare -A TOTAL_MATCH TOTAL_MISMATCH TOTAL_INCONCLUSIVE
for c in "${CONTAINERS[@]}"; do
  TOTAL_MATCH["$c"]=0
  TOTAL_MISMATCH["$c"]=0
  TOTAL_INCONCLUSIVE["$c"]=0
done
ROUND=0
ROUNDS_WITH_ANY_MISMATCH=0
ROUNDS_ALL_MATCHED=0
ROUNDS_SUCCESS=0
ROUNDS_FAILED=0
declare -A MISMATCH_PATTERN_COUNT

print_final_summary() {
  echo ""
  echo "================ FINAL SUMMARY after ${ROUND} rounds ================"
  for c in "${CONTAINERS[@]}"; do
    echo "  ${c}: match=${TOTAL_MATCH[$c]} mismatch=${TOTAL_MISMATCH[$c]} inconclusive=${TOTAL_INCONCLUSIVE[$c]}"
  done
  echo "  Rounds with >=1 mismatch among the 2 containers: ${ROUNDS_WITH_ANY_MISMATCH}/${ROUND}"
  echo "  Rounds where both matched cleanly:                ${ROUNDS_ALL_MATCHED}/${ROUND}"
  echo "  Successful retries (both cleanly matched):        ${ROUNDS_SUCCESS}/${ROUND}"
  echo "  Failed retries (mismatch OR inconclusive/timeout): ${ROUNDS_FAILED}/${ROUND}"
  if [ "${ROUND}" -gt 0 ]; then
    echo "  Overall failure rate: $(awk -v m="${ROUNDS_WITH_ANY_MISMATCH}" -v r="${ROUND}" 'BEGIN{printf "%.1f%%", (m/r)*100}') (${ROUNDS_WITH_ANY_MISMATCH}/${ROUND} retries)"
  fi
  echo ""
  echo "  Distinct mismatching containers (count of rounds each was the one that mismatched):"
  for key in "${!MISMATCH_PATTERN_COUNT[@]}"; do
    echo "    ${key}: ${MISMATCH_PATTERN_COUNT[$key]}"
  done
  echo "  Full per-mismatch PCI pairs recorded in: ${MISMATCH_LOGFILE}"
  echo "  Full evidence bundles (pod yaml/describe/node/full logs) under:  ${ARTIFACT_DIR}/"
  echo "======================================================================"
}
trap 'print_final_summary; exit 0' INT TERM

get_logs() {
  local c="$1"
  local cur prev
  cur="$(oc logs "${POD}" -c "${c}" -n "${NAMESPACE}" 2>/dev/null)"
  prev="$(oc logs "${POD}" -c "${c}" -n "${NAMESPACE}" --previous 2>/dev/null)"
  printf '%s\n%s\n' "${prev}" "${cur}"
}

save_evidence_bundle() {
  local result_tag="$1"
  local dir="${ARTIFACT_DIR}/round-${ROUND}-${result_tag}"
  mkdir -p "${dir}"
  oc get pod "${POD}" -n "${NAMESPACE}" -o yaml >"${dir}/pod.yaml" 2>/dev/null
  oc describe pod "${POD}" -n "${NAMESPACE}" >"${dir}/pod-describe.txt" 2>/dev/null
  oc get pod "${POD}" -n "${NAMESPACE}" -o jsonpath='{.spec.nodeName}' >"${dir}/node.txt" 2>/dev/null
  echo "" >>"${dir}/node.txt"
  for c in "${CONTAINERS[@]}"; do
    get_logs "${c}" >"${dir}/logs-${c}.txt" 2>/dev/null
  done
  echo "  (evidence bundle saved: ${dir})"
}

echo ">>> Starting endless SR-IOV diff-policy reproducer (2-containers variant) against ${NAMESPACE}/${POD}"
echo ">>> Ctrl+C for a final summary at any time."

while true; do
  ROUND=$((ROUND + 1))
  ROUND_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo ""
  echo "----- Round ${ROUND} starting at ${ROUND_START} -----"

  oc delete pod "${POD}" -n "${NAMESPACE}" --wait=true --ignore-not-found >/dev/null 2>&1

  PHASE=""
  for i in $(seq 1 "${RUNNING_TIMEOUT}"); do
    PHASE="$(oc get pod "${POD}" -n "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null)"
    [ "${PHASE}" = "Running" ] && break
    sleep 1
  done
  if [ "${PHASE}" != "Running" ]; then
    echo "  !!! Pod did not reach Running within ${RUNNING_TIMEOUT}s (phase=${PHASE:-<none>}) -- skipping round"
    save_evidence_bundle "pod-not-running"
    ROUNDS_WITH_ANY_MISMATCH=$((ROUNDS_WITH_ANY_MISMATCH + 1))
    sleep "${SLEEP_BETWEEN_ROUNDS}"
    continue
  fi

  NODE_NAME="$(oc get pod "${POD}" -n "${NAMESPACE}" -o jsonpath='{.spec.nodeName}' 2>/dev/null)"
  echo "  node: ${NODE_NAME:-<unknown>}"

  declare -A ROUND_RESULT ROUND_OWN_PCI ROUND_ATTACHED_PCI
  elapsed=0
  while [ "${elapsed}" -lt "${RESULT_POLL_TIMEOUT}" ]; do
    all_done="true"
    for c in "${CONTAINERS[@]}"; do
      [ -n "${ROUND_RESULT[$c]:-}" ] && continue
      LOGS="$(get_logs "${c}")"
      LINE="$(echo "${LOGS}" | grep -o 'RESULT=[A-Z]*.*' | tail -n1)"
      if [ -n "${LINE}" ]; then
        ROUND_RESULT["$c"]="$(echo "${LINE}" | grep -oE 'RESULT=[A-Z]+' | cut -d= -f2)"
        ROUND_OWN_PCI["$c"]="$(echo "${LINE}" | grep -oE 'own_pci=[^ ]*' | cut -d= -f2)"
        ROUND_ATTACHED_PCI["$c"]="$(echo "${LINE}" | grep -oE 'attached_pci=[^ ]*' | cut -d= -f2)"
      else
        all_done="false"
      fi
    done
    [ "${all_done}" = "true" ] && break
    sleep "${RESULT_POLL_INTERVAL}"
    elapsed=$((elapsed + RESULT_POLL_INTERVAL))
  done

  round_had_mismatch="false"
  round_had_inconclusive_or_timeout="false"
  for c in "${CONTAINERS[@]}"; do
    RESULT="${ROUND_RESULT[$c]:-TIMEOUT}"
    case "${RESULT}" in
      MATCH)
        TOTAL_MATCH["$c"]=$((TOTAL_MATCH["$c"] + 1))
        echo "  [${c}] MATCH"
        ;;
      MISMATCH)
        TOTAL_MISMATCH["$c"]=$((TOTAL_MISMATCH["$c"] + 1))
        round_had_mismatch="true"
        MISMATCH_PATTERN_COUNT["${c}"]=$(( ${MISMATCH_PATTERN_COUNT[${c}]:-0} + 1 ))
        echo "  [${c}] MISMATCH own_pci=${ROUND_OWN_PCI[$c]:-?} attached_pci=${ROUND_ATTACHED_PCI[$c]:-?}"
        printf '%s round=%s node=%s container=%s own_pci=%s attached_pci=%s\n' \
          "${ROUND_START}" "${ROUND}" "${NODE_NAME:-?}" "${c}" "${ROUND_OWN_PCI[$c]:-?}" "${ROUND_ATTACHED_PCI[$c]:-?}" \
          >>"${MISMATCH_LOGFILE}"
        ;;
      INCONCLUSIVE)
        TOTAL_INCONCLUSIVE["$c"]=$((TOTAL_INCONCLUSIVE["$c"] + 1))
        round_had_inconclusive_or_timeout="true"
        echo "  [${c}] INCONCLUSIVE (see evidence bundle for reason)"
        ;;
      *)
        TOTAL_INCONCLUSIVE["$c"]=$((TOTAL_INCONCLUSIVE["$c"] + 1))
        round_had_inconclusive_or_timeout="true"
        echo "  [${c}] TIMEOUT waiting for a RESULT= line within ${RESULT_POLL_TIMEOUT}s"
        ;;
    esac
  done

  # A round only counts as a SUCCESS if every container cleanly MATCHed.
  # Any mismatch OR any inconclusive/timeout result counts as FAILED --
  # neither is a clean pass, and both still get an evidence bundle.
  if [ "${round_had_mismatch}" = "true" ]; then
    ROUNDS_WITH_ANY_MISMATCH=$((ROUNDS_WITH_ANY_MISMATCH + 1))
    ROUNDS_FAILED=$((ROUNDS_FAILED + 1))
    save_evidence_bundle "mismatch"
  elif [ "${round_had_inconclusive_or_timeout}" = "true" ]; then
    ROUNDS_FAILED=$((ROUNDS_FAILED + 1))
    save_evidence_bundle "inconclusive-or-timeout"
  else
    ROUNDS_ALL_MATCHED=$((ROUNDS_ALL_MATCHED + 1))
    ROUNDS_SUCCESS=$((ROUNDS_SUCCESS + 1))
  fi

  echo "  Running tally: $(awk -v m="${ROUNDS_WITH_ANY_MISMATCH}" -v r="${ROUND}" 'BEGIN{printf "%.1f%%", (m/r)*100}') mismatch rate (${ROUNDS_WITH_ANY_MISMATCH}/${ROUND} retries so far)"
  echo "  >>> ROUND ${ROUND} | successful=${ROUNDS_SUCCESS} failed=${ROUNDS_FAILED} <<<"

  unset ROUND_RESULT ROUND_OWN_PCI ROUND_ATTACHED_PCI
  sleep "${SLEEP_BETWEEN_ROUNDS}"
done
