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
# - run_step_watched <name> <file> <command...>
#                                    run_step plus a stall watcher (TEST-LOAD-5): if <file> (the step's JSON reporter
#                                    file) does not grow for VERIFY_STALL_SECONDS (300), it records the started-but-
#                                    unfinished tests, the last JSON lines, load, and for every flutter_tester under
#                                    verify its ps, open files, thread states and child JVM jstack into a folder under
#                                    VERIFY_STALL_DIR (.agent-runs/verify-stalls), again every VERIFY_STALL_SECONDS while
#                                    it stays stalled, at most 3 times. It never kills anything (a SIGQUIT to the tester
#                                    loses the evidence and ends it with -3) and never changes the step's exit code or
#                                    PASS/FAIL; the table only adds STALL_DUMPED(<folder>) next to that step.

verify_step_names=()
declare -A verify_step_result=()
declare -A verify_step_code=()
declare -A verify_step_stall=()
declare -A verify_step_secs=()
verify_current_step=""
verify_watch_pid=""
verify_watch_file=""
verify_stall_marks=""
verify_steps_root=${verify_steps_root:-$PWD}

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
  local started=$SECONDS
  echo "== [verify step] $name"
  if [[ -n "${verify_watch_file:-}" ]]; then
    verify_stall_marks=$(mktemp -t verify-stall-marks-XXXXXX)
    verify_stall_watch "$name" "$verify_watch_file" "$$" &
    verify_watch_pid=$!
    verify_watch_file=""
  fi
  local code=0
  # Not in an `||`/`if` context: bash would switch `set -e` off inside the step. The subshell keeps it on.
  set +e
  ( set -e; "$@" )
  code=$?
  set -e
  verify_stall_stop "$name"
  verify_step_secs[$name]=$((SECONDS - started))
  verify_step_code[$name]=$(verify_describe_exit "$code")
  if (( code != 0 )); then
    verify_step_result[$name]=FAIL
    verify_current_step=""
    exit "$code"
  fi
  verify_step_result[$name]=PASS
  verify_current_step=""
}

verify_stall_descendants() {
  # Every process under [root] (pid list), from /proc ppid links.
  local root=$1
  ps -e -o pid=,ppid= | awk -v root="$root" '
    { parent[$1] = $2 }
    END { for (p in parent) { q = p; while (q in parent && q != root && q > 1) q = parent[q]; if (q == root && p != root) print p } }'
}

verify_stall_dump() {
  local name=$1 file=$2 owner=$3 n=$4 d
  d="${VERIFY_STALL_DIR:-$verify_steps_root/.agent-runs/verify-stalls}/$name-$(date +%Y%m%d-%H%M%S)-$n"
  mkdir -p "$d" || return 0
  cat /proc/loadavg > "$d/load.txt" 2>/dev/null
  date > "$d/at.txt"
  echo "$file" > "$d/watched-file.txt"
  tail -n 40 "$file" > "$d/last.txt" 2>/dev/null
  python3 "$verify_steps_root/tool/verify_open_tests.py" "$file" > "$d/open-tests.txt" 2>&1
  local p j t
  for p in $(verify_stall_descendants "$owner"); do
    [[ "$(cat /proc/$p/comm 2>/dev/null)" == flutter_tester ]] || continue
    ps -o pid,etime,time,stat,args -p "$p" > "$d/ps-$p.txt" 2>&1
    ls -l "/proc/$p/fd" > "$d/fd-$p.txt" 2>&1
    for t in /proc/$p/task/*; do
      echo "$(basename "$t") $(cat "$t/comm" 2>/dev/null) $(awk '{print $3}' "$t/stat" 2>/dev/null) $(cat "$t/wchan" 2>/dev/null)"
    done > "$d/threads-$p.txt"
    for j in $(pgrep -P "$p" java 2>/dev/null); do
      if [[ -x "${JAVA_HOME:-}/bin/jstack" ]]; then "$JAVA_HOME/bin/jstack" "$j" > "$d/jstack-$j.txt" 2>&1; else echo "jstack unavailable" > "$d/jstack-$j.txt"; fi
    done
  done
  # Gradle test JVMs run under the Gradle daemon, not under verify: take the ones working inside this checkout.
  for j in $(pgrep -f GradleWorkerMain 2>/dev/null); do
    [[ "$(readlink "/proc/$j/cwd" 2>/dev/null)" == "$verify_steps_root"/* ]] || continue
    ps -o pid,etime,time,stat,args -p "$j" > "$d/ps-gradle-$j.txt" 2>&1
    if [[ -x "${JAVA_HOME:-}/bin/jstack" ]]; then "$JAVA_HOME/bin/jstack" "$j" > "$d/jstack-gradle-$j.txt" 2>&1; else echo "jstack unavailable" > "$d/jstack-gradle-$j.txt"; fi
  done
  echo "$d" >> "$verify_stall_marks"
}

verify_stall_watch() {
  # Background loop; never kills, never exits verify. Ends when verify ($owner) is gone or it is killed.
  # Bash resets caught traps in an asynchronous subshell, so this copy does not run verify's TERM/EXIT traps
  # when it is stopped (checked on bash 5.3.9); its 143 exit status is ignored by verify_stall_stop.
  set +e
  local name=$1 file=$2 owner=$3
  local limit=${VERIFY_STALL_SECONDS:-300} poll=${VERIFY_STALL_POLL:-5} size last dumps=0 since
  last=$(stat -c %s "$file" 2>/dev/null || echo 0)
  since=$SECONDS
  while kill -0 "$owner" 2>/dev/null && (( dumps < 3 )); do
    sleep "$poll"
    size=$(stat -c %s "$file" 2>/dev/null || echo 0)
    if [[ "$size" != "$last" ]]; then last=$size; since=$SECONDS; continue; fi
    if (( SECONDS - since >= limit )); then
      dumps=$((dumps + 1))
      verify_stall_dump "$name" "$file" "$owner" "$dumps"
      since=$SECONDS
    fi
  done
}

verify_stall_stop() {
  # Stops the watcher of the step that just ended and records STALL_DUMPED(folders) if it wrote any.
  local name=$1
  [[ -n "$verify_watch_pid" ]] || return 0
  kill "$verify_watch_pid" 2>/dev/null || true
  # Its own status (143 after the kill) is not the step's. Without `|| true`, `set -e` ended verify here with 143
  # and the EXIT trap printed a FAIL row for a step that had passed.
  wait "$verify_watch_pid" 2>/dev/null || true
  verify_watch_pid=""
  if [[ -s "$verify_stall_marks" ]]; then
    verify_step_stall[$name]="STALL_DUMPED($(paste -sd, "$verify_stall_marks"))"
  fi
  rm -f -- "$verify_stall_marks"
}

run_step_watched() {
  verify_watch_file=$2
  run_step "$1" "${@:3}"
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
  [[ -n "$verify_current_step" ]] && verify_stall_stop "$verify_current_step"
  if [[ -n "$verify_current_step" ]]; then
    verify_step_result[$verify_current_step]=FAIL
    verify_step_code[$verify_current_step]="$code (verify received $signal)"
  fi
  exit "$code"
}

verify_steps_finish() {
  local code=$1 name all_pass=true
  [[ -n "$verify_current_step" ]] && verify_stall_stop "$verify_current_step"
  if [[ -n "$verify_current_step" && "${verify_step_result[$verify_current_step]}" == RUNNING ]]; then
    verify_step_result[$verify_current_step]=FAIL
    verify_step_code[$verify_current_step]=$(verify_describe_exit "$code")
  fi
  echo
  echo "== verify step results (NOT_RUN is not a pass)"
  printf '%-28s %-8s %-7s %s\n' step result time exit
  for name in "${verify_step_names[@]}"; do
    printf '%-28s %-8s %-7s %s%s\n' "$name" "${verify_step_result[$name]}" \
      "${verify_step_secs[$name]:+${verify_step_secs[$name]}s}" "${verify_step_code[$name]}" \
      "${verify_step_stall[$name]:+  ${verify_step_stall[$name]}}"
    [[ "${verify_step_result[$name]}" == PASS ]] || all_pass=false
  done
  if [[ "$all_pass" == true && "$code" == 0 ]]; then
    if [[ -n "${VERIFY_REUSE_PROOF:-}" ]]; then
      {
        printf 'verify-reuse-v1\t%s\t%s\t%s\t%s\t%s\n' \
          "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_SHA" \
          "$VERIFY_STAGING_CONTRACTS" || return 1
        for name in "${verify_step_names[@]}"; do
          printf '%s\t%s\t%s\n' "$name" "${verify_step_result[$name]}" \
            "${verify_step_code[$name]}" || return 1
        done
      } > "$VERIFY_REUSE_PROOF" || return 1
    fi
    echo "== verify: PASS (all ${#verify_step_names[@]} steps ran and passed)"
    return 0
  fi
  echo "== verify: FAIL (exit $code)"
  (( code != 0 )) || code=1
  return "$code"
}
