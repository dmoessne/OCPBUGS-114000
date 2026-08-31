#!/usr/bin/env bash
# theory1 reproducer driver (case 04522659).
#
# Repeatedly deletes/recreates the sriov-mismatch-test-0 pod and, each round,
# collects the MATCH/MISMATCH/INCONCLUSIVE verdict each of its 4 containers
# logged (see image/entrypoint.sh) -- including the EXACT own_pci vs
# attached_pci values on every mismatch, which is the "why" data the
# original weekend reproducer never captured.
#
# Does NOT `oc wait --for=condition=Ready`: a container is DESIGNED to crash
# (exit 1) on a mismatch, so Ready is not a meaningful gate here. Instead it
# waits for the pod to reach Running, then polls container logs (current AND
# --previous, to catch a container that already crash-restarted once) until
# all 4 have produced a RESULT= line or a timeout is hit.
#
# Runs forever until Ctrl+C, then prints a final summary including every
# distinct mismatch pattern observed.

set -uo pipefail

LOGFILE="$(pwd)/theory1-reproducer-$(date +%Y%m%d-%H%M%S).log"
MISMATCH_LOGFILE="$(pwd)/theory1-mismatches-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "${LOGFILE}") 2>&1
echo ">>> Logging all output additionally to: ${LOGFILE}"
echo ">>> Every mismatch's exact PCI pairs additionally appended to: ${MISMATCH_LOGFILE}"

NAMESPACE="sriov-mismatch-poc"
POD="sriov-mismatch-test-0"
CONTAINERS=("ctr-net-a" "ctr-net-b" "ctr-net-c" "ctr-net-d")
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
declare -A MISMATCH_PATTERN_COUNT   # e.g. "ctr-net-a:net-a" -> count

print_final_summary() {
  echo ""
  echo "================ FINAL SUMMARY after ${ROUND} rounds ================"
  for c in "${CONTAINERS[@]}"; do
    echo "  ${c}: match=${TOTAL_MATCH[$c]} mismatch=${TOTAL_MISMATCH[$c]} inconclusive=${TOTAL_INCONCLUSIVE[$c]}"
  done
  echo "  Rounds with >=1 mismatch among the 4 containers: ${ROUNDS_WITH_ANY_MISMATCH}/${ROUND}"
  echo "  Rounds where all 4 matched cleanly:               ${ROUNDS_ALL_MATCHED}/${ROUND}"
  echo ""
  echo "  Distinct mismatching containers (count of rounds each was the one that mismatched):"
  for key in "${!MISMATCH_PATTERN_COUNT[@]}"; do
    echo "    ${key}: ${MISMATCH_PATTERN_COUNT[$key]}"
  done
  echo "  Full per-mismatch PCI pairs recorded in: ${MISMATCH_LOGFILE}"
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

echo ">>> Starting endless SR-IOV VF/NAD pairing-ambiguity reproducer against ${NAMESPACE}/${POD}"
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
    oc describe pod "${POD}" -n "${NAMESPACE}" 2>/dev/null | sed -n '/^Events:/,$p' | sed 's/^/    /'
    sleep "${SLEEP_BETWEEN_ROUNDS}"
    continue
  fi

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
        key="${c}:own=${ROUND_OWN_PCI[$c]:-?}"
        MISMATCH_PATTERN_COUNT["${c}"]=$(( ${MISMATCH_PATTERN_COUNT[${c}]:-0} + 1 ))
        echo "  [${c}] MISMATCH own_pci=${ROUND_OWN_PCI[$c]:-?} attached_pci=${ROUND_ATTACHED_PCI[$c]:-?}"
        printf '%s round=%s container=%s own_pci=%s attached_pci=%s\n' \
          "${ROUND_START}" "${ROUND}" "${c}" "${ROUND_OWN_PCI[$c]:-?}" "${ROUND_ATTACHED_PCI[$c]:-?}" \
          >>"${MISMATCH_LOGFILE}"
        ;;
      INCONCLUSIVE)
        TOTAL_INCONCLUSIVE["$c"]=$((TOTAL_INCONCLUSIVE["$c"] + 1))
        echo "  [${c}] INCONCLUSIVE (see pod logs for reason)"
        ;;
      *)
        TOTAL_INCONCLUSIVE["$c"]=$((TOTAL_INCONCLUSIVE["$c"] + 1))
        echo "  [${c}] TIMEOUT waiting for a RESULT= line within ${RESULT_POLL_TIMEOUT}s"
        ;;
    esac
  done

  if [ "${round_had_mismatch}" = "true" ]; then
    ROUNDS_WITH_ANY_MISMATCH=$((ROUNDS_WITH_ANY_MISMATCH + 1))
  else
    ROUNDS_ALL_MATCHED=$((ROUNDS_ALL_MATCHED + 1))
  fi

  unset ROUND_RESULT ROUND_OWN_PCI ROUND_ATTACHED_PCI
  sleep "${SLEEP_BETWEEN_ROUNDS}"
done
