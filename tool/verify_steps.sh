# Step ledger for tool/verify_refactoring.sh (sourced, not run).
#
# Why: a failed step must fail the whole verification and must not look like a pass. `set -e` alone did not do that:
# the flutter tool exits 0 when it is sent SIGTERM while tests are still running (reproduced 2026-11-17), so a hung
# `flutter test` cut off by SIGTERM let verify go on to the next steps and the last exit code hid the failure.
#
# - verify_steps_declare <name>...   every step of the run, in order (so steps that never ran print as NOT_RUN)
# - run_step <name> <command...>     runs the command in a subshell with `set -e` in force; any non-zero exit or
#                                    signal records FAIL and ends verify with that code (fail-fast, as before)
# - flutter_test_checked <json> <flutter test args...>
#                                    `flutter test` with a JSON reporter, then tool/check_flutter_test_result.py:
#                                    the run passes only if the JSON says it finished and every test passed
# - the EXIT trap (verify_steps_finish) prints one table: step, result (PASS / FAIL / NOT_RUN), exit code; verify
#   exits 0 only when every declared step is PASS. SIGTERM/SIGINT to verify itself records the running step as FAIL.

verify_step_names=()
declare -A verify_step_result=()
declare -A verify_step_code=()
verify_current_step=""

verify_steps_declare() {
  verify_step_names=("$@")
  local name
  for name in "$@"; do
    verify_step_result[$name]=NOT_RUN
    verify_step_code[$name]=-
  done
}

verify_describe_exit() {
  local code=$1
  if (( code > 128 && code < 160 )); then
    local signal
    signal=$(kill -l $((code - 128)) 2>/dev/null || echo "?")
    echo "$code (signal $((code - 128)) $signal)"
  else
    echo "$code"
  fi
}

run_step() {
  local name=$1
  shift
  [[ -n "${verify_step_result[$name]+x}" ]] || { echo "verify: undeclared step $name" >&2; exit 2; }
  verify_current_step=$name
  verify_step_result[$name]=RUNNING
  echo "== [verify step] $name"
  local code=0
  # Not in an `||`/`if` context: bash would switch `set -e` off inside the step. The subshell keeps it on.
  set +e
  ( set -e; "$@" )
  code=$?
  set -e
  verify_step_code[$name]=$(verify_describe_exit "$code")
  if (( code != 0 )); then
    verify_step_result[$name]=FAIL
    verify_current_step=""
    exit "$code"
  fi
  verify_step_result[$name]=PASS
  verify_current_step=""
}

flutter_test_checked() {
  local json=$1
  shift
  rm -f -- "$json"
  local code=0
  "$flutter_cli" test "$@" --file-reporter "json:$json" || code=$?
  # Judge the JSON even when the exit code is 0: a SIGTERM'd flutter tool exits 0 without finishing.
  python3 tool/check_flutter_test_result.py "$json" "flutter test $*" || { (( code != 0 )) || code=1; }
  return "$code"
}

verify_steps_on_signal() {
  local signal=$1 code=$2
  if [[ -n "$verify_current_step" ]]; then
    verify_step_result[$verify_current_step]=FAIL
    verify_step_code[$verify_current_step]="$code (verify received $signal)"
  fi
  exit "$code"
}

verify_steps_finish() {
  local code=$1 name all_pass=true
  if [[ -n "$verify_current_step" && "${verify_step_result[$verify_current_step]}" == RUNNING ]]; then
    verify_step_result[$verify_current_step]=FAIL
    verify_step_code[$verify_current_step]=$(verify_describe_exit "$code")
  fi
  echo
  echo "== verify step results (NOT_RUN is not a pass)"
  printf '%-28s %-8s %s\n' step result exit
  for name in "${verify_step_names[@]}"; do
    printf '%-28s %-8s %s\n' "$name" "${verify_step_result[$name]}" "${verify_step_code[$name]}"
    [[ "${verify_step_result[$name]}" == PASS ]] || all_pass=false
  done
  if [[ "$all_pass" == true && "$code" == 0 ]]; then
    echo "== verify: PASS (all ${#verify_step_names[@]} steps ran and passed)"
    return 0
  fi
  echo "== verify: FAIL (exit $code)"
  (( code != 0 )) || code=1
  return "$code"
}
