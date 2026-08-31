#!/usr/bin/env bash
# theory1 reproducer driver - 2-containers variant (case 04522659).
#
# Same mechanism as run-theory1-reproducer.sh, but drives the 2-container
# sriov-mismatch-test-2-containers StatefulSet (manifests/21-statefulset-2-containers.yaml)
# instead of the 4-container one, to mimic Nokia's actual 2-attachment
# po-uprt-0 layout and measure how often the net-a/net-b swap actually
# happens in practice (with only 2 attachments, every mismatch round is a
# straight swap -- there's no other wrong outcome possible).
#
# Does NOT `oc wait --for=condition=Ready`: a container is DESIGNED to crash
# (exit 1) on a mismatch, so Ready is not a meaningful gate here. Instead it
# waits for the pod to reach Running, then polls container logs (current AND
# --previous, to catch a container that already crash-restarted once) until
# both containers have produced a RESULT= line or a timeout is hit.
#
# For every round that is NOT a clean double-MATCH (i.e. MISMATCH,
# INCONCLUSIVE, or TIMEOUT), saves a full evidence bundle attachable as-is to
# a case or bug: pod.yaml, pod describe (incl. Events), node name, and the
# FULL current+previous logs of both containers (not just the RESULT= line).
# Clean MATCH/MATCH rounds are still counted in the tallies but don't get a
# bundle, to avoid burying the interesting rounds under hundreds of
# do-nothing directories on a long run.
#
# Runs forever until Ctrl+C, then prints a final summary including every
# distinct mismatch pattern observed and a running failure-rate counter
# (rounds-with-a-mismatch / total-rounds) after every round.

set -uo pipefail

RUN_STAMP="$(date +%Y%m%d-%H%M%S)"
LOGFILE="$(pwd)/theory1-reproducer-2-containers-${RUN_STAMP}.log"
MISMATCH_LOGFILE="$(pwd)/theory1-mismatches-2-containers-${RUN_STAMP}.log"
ARTIFACT_DIR="$(pwd)/theory1-artifacts-2-containers-${RUN_STAMP}"
mkdir -p "${ARTIFACT_DIR}"
exec > >(tee -a "${LOGFILE}") 2>&1
echo ">>> Logging all output additionally to: ${LOGFILE}"
echo ">>> Every mismatch's exact PCI pairs additionally appended to: ${MISMATCH_LOGFILE}"
echo ">>> Full evidence bundle (pod yaml/describe/node/full logs) for every non-clean round saved under: ${ARTIFACT_DIR}/round-<N>-<result>/"

NAMESPACE="sriov-mismatch-poc"
POD="sriov-mismatch-test-2-containers-0"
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
declare -A MISMATCH_PATTERN_COUNT   # e.g. "ctr-net-a" -> count

print_final_summary() {
  echo ""
  echo "================ FINAL SUMMARY after ${ROUND} rounds ================"
  for c in "${CONTAINERS[@]}"; do
    echo "  ${c}: match=${TOTAL_MATCH[$c]} mismatch=${TOTAL_MISMATCH[$c]} inconclusive=${TOTAL_INCONCLUSIVE[$c]}"
  done
  echo "  Rounds with >=1 mismatch among the 2 containers: ${ROUNDS_WITH_ANY_MISMATCH}/${ROUND}"
  echo "  Rounds where both matched cleanly:                ${ROUNDS_ALL_MATCHED}/${ROUND}"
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

# Saves a full evidence bundle for the current pod state into
# ${ARTIFACT_DIR}/round-<N>-<result_tag>/ -- everything needed to attach this
# single round to a case or bug without re-running anything.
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

echo ">>> Starting endless SR-IOV VF/NAD pairing-ambiguity reproducer (2-containers variant) against ${NAMESPACE}/${POD}"
echo ">>> Ctrl+C for a final summary at any time."

while true; do
  ROUND=$((ROUND + 1))
  ROUND_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo ""
  echo "----- Round ${ROUND} starting at ${ROUND_START} -----"

  oc delete pod "${POD}" -n "${NAMESPACE}" --wait=true --ignore-not-found >/dev/null 2>&1

  # Wait for the pod to exist and reach Running -- NOT Ready, since a
  # mismatched container is expected to crash by design.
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

  # Poll until every container has logged a RESULT= line, or time out.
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

  if [ "${round_had_mismatch}" = "true" ]; then
    ROUNDS_WITH_ANY_MISMATCH=$((ROUNDS_WITH_ANY_MISMATCH + 1))
    save_evidence_bundle "mismatch"
  elif [ "${round_had_inconclusive_or_timeout}" = "true" ]; then
    save_evidence_bundle "inconclusive-or-timeout"
    ROUNDS_ALL_MATCHED=$((ROUNDS_ALL_MATCHED + 1))
  else
    ROUNDS_ALL_MATCHED=$((ROUNDS_ALL_MATCHED + 1))
  fi

  echo "  Running tally: $(awk -v m="${ROUNDS_WITH_ANY_MISMATCH}" -v r="${ROUND}" 'BEGIN{printf "%.1f%%", (m/r)*100}') mismatch rate (${ROUNDS_WITH_ANY_MISMATCH}/${ROUND} retries so far)"

  unset ROUND_RESULT ROUND_OWN_PCI ROUND_ATTACHED_PCI
  sleep "${SLEEP_BETWEEN_ROUNDS}"
done
