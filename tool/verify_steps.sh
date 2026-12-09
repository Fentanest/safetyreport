# Step ledger for tool/verify_refactoring.sh (sourced, not run).
#
# Why: a failed step must fail the whole verification and must not look like a pass. `set -e` alone did not do that:
# the flutter tool exits 0 when it is sent SIGTERM while tests are still running (reproduced 2026-11-17), so a hung
# `flutter test` cut off by SIGTERM let verify go on to the next steps and the last exit code hid the failure.
#
# - verify_steps_declare <name>...   every step of the run, in order (so steps that never ran print as NOT_RUN)
# - run_step <name> <command...>     runs the command in a subshell with `set -e` in force; any non-zero exit or
#                                    signal records FAIL and ends verify with that code (fail-fast, as before)
# - run_parallel_lanes <dir> <functions...>
#                                    runs independent sequences of run_step calls. After a failure, active
#                                    steps can finish cleanup, and queued steps stay NOT_RUN.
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
#                                    The folder is recorded in that row as soon as it is created, so a watcher stopped
#                                    while it is still collecting still leaves STALL_DUMPED and the table matches disk.
#                                    A dump that was cut off before its last collection step has no complete.txt; the
#                                    row then says STALL_DUMPED(<folder>:incomplete) and the folder gets incomplete.txt.
#                                    Stopping the watcher also stops the collectors it started (by its own PID
#                                    lineage), so no python3/tail/ps/jstack child outlives the step.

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
verify_parallel_dir=""
verify_lane_dir=""
declare -A verify_lane_jobs=()

verify_steps_declare() {
  verify_step_names=("$@")
  verify_step_result=()
  verify_step_code=()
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
  if [[ -n "$verify_lane_dir" && -e "$verify_parallel_dir/stop" ]]; then exit 0; fi
  [[ -n "${verify_step_result[$name]+x}" ]] || { echo "verify: undeclared step $name" >&2; exit 2; }
  verify_current_step=$name
  verify_step_result[$name]=RUNNING
  verify_lane_record "$name"
  local started=$SECONDS owner=$BASHPID
  echo "== [verify step] $name"
  if [[ -n "${verify_watch_file:-}" ]]; then
    if [[ -n "$verify_lane_dir" ]]; then
      verify_stall_marks="$verify_lane_dir/$name.stalls"
    else
      verify_stall_marks=$(mktemp -t verify-stall-marks-XXXXXX)
    fi
    verify_stall_watch "$name" "$verify_watch_file" "$owner" &
    verify_watch_pid=$!
    verify_watch_file=""
  fi
  local code=0
  # Not in an `||`/`if` context: bash would switch `set -e` off inside the step. The subshell keeps it on.
  set +e
  ( set -e; "$@" )
  code=$?
  set -e
  if (( code != 0 )) && [[ -n "$verify_lane_dir" ]]; then : > "$verify_parallel_dir/stop"; fi
  verify_stall_stop "$name"
  verify_step_secs[$name]=$((SECONDS - started))
  verify_step_code[$name]=$(verify_describe_exit "$code")
  if (( code != 0 )); then
    verify_step_result[$name]=FAIL
    verify_lane_record "$name"
    verify_current_step=""
    exit "$code"
  fi
  verify_step_result[$name]=PASS
  verify_lane_record "$name"
  verify_current_step=""
}

# The owner prints the ledger and proof. Rename keeps a killed lane from
# publishing half a row, including while it replaces RUNNING with PASS.
verify_lane_record() {
  local step=$1
  [[ -n "$verify_lane_dir" ]] || return 0
  local target="$verify_lane_dir/$step"
  printf '%s\n' "${verify_step_result[$step]}" "${verify_step_code[$step]}" \
    "${verify_step_secs[$step]:-}" "${verify_step_stall[$step]:-}" > "$target.tmp"
  mv -- "$target.tmp" "$target"
}

verify_lane_collect() {
  local pid=$1 code=$2 step
  local dir=${verify_lane_jobs[$pid]}
  local row=()
  for step in "${verify_step_names[@]}"; do
    [[ -f "$dir/$step" ]] || continue
    mapfile -t row < "$dir/$step"
    verify_step_result[$step]=${row[0]}
    verify_step_code[$step]=${row[1]}
    verify_step_secs[$step]=${row[2]}
    verify_step_stall[$step]=${row[3]}
    if [[ "${row[0]}" == RUNNING ]]; then
      verify_step_result[$step]=FAIL
      verify_step_code[$step]=$(verify_describe_exit "$((code == 0 ? 1 : code))")
    fi
  done
  unset 'verify_lane_jobs[$pid]'
}

run_parallel_lanes() {
  verify_parallel_dir=$1
  shift
  mkdir -- "$verify_parallel_dir"
  local lane dir pid lane_code final_code=0
  # Give each lane a process group. A dead lane can leave descendants behind.
  set -m
  for lane in "$@"; do
    dir="$verify_parallel_dir/$lane"
    mkdir -- "$dir"
    (
      set +m
      verify_lane_dir=$dir
      "$lane"
    ) &
    verify_lane_jobs[$!]=$dir
  done
  set +m
  while (( ${#verify_lane_jobs[@]} )); do
    lane_code=0
    wait -n -p pid "${!verify_lane_jobs[@]}" || lane_code=$?
    if [[ -z "${pid:-}" ]]; then
      # Bash can finish a fast job before wait -n sees it.
      local remaining=("${!verify_lane_jobs[@]}")
      pid=${remaining[0]}
      lane_code=0
      wait "$pid" || lane_code=$?
    fi
    if (( lane_code != 0 )); then
      : > "$verify_parallel_dir/stop"
      if (( final_code == 0 )); then final_code=$lane_code; fi
      if (( lane_code > 128 )); then kill -TERM -- "-$pid" 2>/dev/null || true; fi
    fi
    verify_lane_collect "$pid" "$lane_code"
  done
  return "$final_code"
}

verify_cancel_lanes() {
  local code=$1 pid lane_code
  (( ${#verify_lane_jobs[@]} )) || return 0
  : > "$verify_parallel_dir/stop"
  for pid in "${!verify_lane_jobs[@]}"; do
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  for pid in "${!verify_lane_jobs[@]}"; do
    lane_code=$code
    wait "$pid" || lane_code=$?
    verify_lane_collect "$pid" "$lane_code"
  done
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
  # Record the folder before collecting (collection takes seconds). verify_stall_stop kills this watcher the
  # moment the step ends; a kill during collection used to leave the folder on disk with no STALL_DUMPED row
  # (CI 47516946602: stalls/middle-...-1 existed, the middle row had no mark), so the table and disk disagreed.
  echo "$d" >> "$verify_stall_marks"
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
  if [[ "$name" == gradle-attestation ]]; then
    # Gradle test JVMs run under the daemon: take the ones working inside this checkout.
    for j in $(pgrep -f GradleWorkerMain 2>/dev/null); do
      [[ "$(readlink "/proc/$j/cwd" 2>/dev/null)" == "$verify_steps_root"/* ]] || continue
      ps -o pid,etime,time,stat,args -p "$j" > "$d/ps-gradle-$j.txt" 2>&1
      if [[ -x "${JAVA_HOME:-}/bin/jstack" ]]; then "$JAVA_HOME/bin/jstack" "$j" > "$d/jstack-gradle-$j.txt" 2>&1; else echo "jstack unavailable" > "$d/jstack-gradle-$j.txt"; fi
    done
  fi
  # Last line of a finished dump. verify_stall_stop marks the folder and the row incomplete when this is absent,
  # i.e. when the step ended while the dump was still collecting.
  : > "$d/complete.txt"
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

verify_stall_kill_watcher() {
  # Stops the watcher and every process it started, by PID lineage only (never pkill -f/killall: other agents and
  # CI lanes share this PC). The watcher is frozen first so it cannot start a new collector while the list is
  # taken; then watcher and descendants get TERM together. The step's own processes run under verify ($owner),
  # not under the watcher, so this only stops evidence collectors. Returns only after they are gone.
  local pid=$1 kids p alive i
  kill -STOP "$pid" 2>/dev/null || true
  kids=$(verify_stall_descendants "$pid")
  kill -TERM "$pid" $kids 2>/dev/null || true
  kill -CONT "$pid" $kids 2>/dev/null || true
  # Its own status (143 after the kill) is not the step's. Without `|| true`, `set -e` ended verify here with 143
  # and the EXIT trap printed a FAIL row for a step that had passed.
  wait "$pid" 2>/dev/null || true
  for ((i = 0; i < 20; i++)); do
    alive=0
    for p in $kids; do
      if kill -0 "$p" 2>/dev/null; then alive=1; break; fi
    done
    (( alive )) || return 0
    sleep 0.05
  done
  # A collector that ignored TERM must still not outlive the step.
  kill -KILL $kids 2>/dev/null || true
  return 0
}

verify_stall_stop() {
  # Stops the watcher of the step that just ended and records STALL_DUMPED(folders) if it wrote any. A folder
  # without complete.txt was cut off mid-collection: it gets incomplete.txt and `:incomplete` in the row, so a
  # half dump never looks like a finished one.
  local name=$1
  [[ -n "$verify_watch_pid" ]] || return 0
  verify_stall_kill_watcher "$verify_watch_pid"
  verify_watch_pid=""
  if [[ -s "$verify_stall_marks" ]]; then
    local line folders=() joined
    while IFS= read -r line; do
      [[ -n "$line" ]] || continue
      if [[ -e "$line/complete.txt" ]]; then
        folders+=("$line")
      else
        echo "the step ended while this dump was still collecting" > "$line/incomplete.txt" 2>/dev/null || true
        folders+=("$line:incomplete")
      fi
    done < "$verify_stall_marks"
    joined=$(IFS=,; echo "${folders[*]}")
    verify_step_stall[$name]="STALL_DUMPED($joined)"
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
  local result_args=()
  if [[ "${1:-}" == --suite-list ]]; then
    result_args=("$1" "$2")
    shift 2
  fi
  rm -f -- "$json"
  local code=0
  "$flutter_cli" test "$@" --file-reporter "json:$json" || code=$?
  # Judge the JSON even when the exit code is 0: a SIGTERM'd flutter tool exits 0 without finishing.
  python3 tool/check_flutter_test_result.py "$json" "flutter test $*" "${result_args[@]}" || { (( code != 0 )) || code=1; }
  # Issue 168: a tester died with SIGBUS (-7) while every reported test passed and no core or
  # kernel record was kept. Save the JSON and the host facts next time, without changing the verdict.
  if (( code != 0 )); then
    verify_collect_flutter_failure "$json" "flutter test $*" "$code"
  fi
  return "$code"
}

# Best effort: the collector always exits 0 and this call is ignored, so a collection
# failure never replaces the step's own exit code. Off unless the workflow sets the directory.
verify_collect_flutter_failure() {
  local json=$1 label=$2 code=$3
  [[ -n "${VERIFY_EVIDENCE_DIR:-}" ]] || return 0
  python3 tool/ci_runner/collect_test_failure.py \
    --json "$json" --label "$label" --exit-code "$code" --output "$VERIFY_EVIDENCE_DIR" || true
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

verify_steps_proof_rows() {
  local name
  for name in "${verify_step_names[@]}"; do
    printf '%s\t%s\t%s\n' "$name" "${verify_step_result[$name]}" "${verify_step_code[$name]}" || return 1
  done
}

verify_steps_finish() {
  local code=$1 name all_pass=true
  verify_cancel_lanes "$code"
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
        verify_steps_proof_rows || return 1
      } > "$VERIFY_REUSE_PROOF" || return 1
    fi
    if [[ -n "${verify_lane:-}" ]]; then
      echo "== verify lane $verify_lane: PASS (all ${#verify_step_names[@]} lane steps ran and passed)"
    else
      echo "== verify: PASS (all ${#verify_step_names[@]} steps ran and passed)"
    fi
    return 0
  fi
  echo "== verify: FAIL (exit $code)"
  (( code != 0 )) || code=1
  return "$code"
}
