#!/bin/bash
# Test dharma-pin.sh with pgrep and taskset stubbed on PATH and a fake proc tree: no real process
# is touched. taskset runs only for a listed process on the wrong core, once per pass.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/proc"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# A process pgrep lists: pid, name, Cpus_allowed_list ('': it exited, no /proc entry)
process() {
  printf '%s %s\n' "$1" "$2" >>"$work/pgrep.out"
  if [ -n "$3" ]; then
    mkdir -p "$work/proc/$1"
    printf 'Name:\t%s\nCpus_allowed:\tff\nCpus_allowed_list:\t%s\nMems_allowed_list:\t0\n' \
      "$2" "$3" >"$work/proc/$1/status"
  fi
}

cat >"$work/bin/pgrep" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$work/pgrep.calls"
cat "$work/pgrep.out"
EOF
cat >"$work/bin/taskset" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$work/taskset.calls"
EOF
cat >"$work/bin/renice" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >>"$work/renice.calls"
EOF
chmod +x "$work/bin/pgrep" "$work/bin/taskset" "$work/bin/renice"

# One pass of dharma-pin.sh over the fake processes; it must say nothing
pass() {
  rm -f "$work/pgrep.calls" "$work/taskset.calls" "$work/renice.calls"
  touch "$work/pgrep.calls" "$work/taskset.calls" "$work/renice.calls"
  PATH="$work/bin:$PATH" PROC_ROOT="$work/proc" DHARMA_PIN_ONCE=1 \
    timeout 10 bash "$here/dharma-pin.sh" 2>"$work/stderr" || fail "exit status $?"
  [ ! -s "$work/stderr" ] || fail "stderr: $(<"$work/stderr")"
}

# A thread of pid $1: tid $2, Cpus_allowed_list $3, nice value $4 (default 0), name $5 (default
# fastlio_mapping)
thread() {
  mkdir -p "$work/proc/$1/task/$2"
  printf 'Name:\t%s\nCpus_allowed_list:\t%s\n' "${5:-fastlio_mapping}" "$3" \
    >"$work/proc/$1/task/$2/status"
  printf '%s\n' "${5:-fastlio_mapping}" >"$work/proc/$1/task/$2/comm"
  # /proc stat: the name in parentheses (spaces allowed), nice is field 19
  printf '%s (fastlio map) S 1 1 1 0 -1 0 0 0 0 0 1 2 0 0 20 %s 4 0 9\n' "$2" "${4:-0}" \
    >"$work/proc/$1/task/$2/stat"
}

process 101 localization_no 4 # pinned
process 102 planner_node 0-3  # respawned on the A55 cores: core 7
process 103 path_follower_n 5 # pinned; its threads go to nice -5
process 104 lidar_sector_no '' # exited between pgrep and the read
process 105 some_other_nod 0-3 # not a listed name
process 106 fastlio_mapping 6 # spread: main and DDS threads on 6, the others on 4, 7, 5
process 110 aruco_detector_ 0-3 # the tag detector, started on the A55 cores: core 4
thread 103 1031 5                # a follower thread at nice 0: wants -5
thread 103 1032 5 -5             # one at -5 already
thread 106 106 6                 # the main thread: pinned, wants nice -10
thread 106 107 5 0 dds.ev.0      # a DDS thread: wants core 6 and nice -10
thread 106 108 7 -10             # the oldest other thread: wants 5, and nice 0 (was -10)
thread 106 109 7                 # the second newest: 7, pinned
thread 106 111 0-3               # the newest (an OpenMP worker): wants 4
pass
expected_calls=$'-apc 7 102\n-pc 4 111\n-pc 5 108\n-pc 6 107\n-apc 4 110'
[ "$(<"$work/taskset.calls")" = "$expected_calls" ] || fail "taskset: $(<"$work/taskset.calls")"
expected_nice=$'-5 -p 1031\n0 -p 108\n-10 -p 107\n-10 -p 106'
[ "$(<"$work/renice.calls")" = "$expected_nice" ] || fail "renice: $(<"$work/renice.calls")"
mapfile -t calls <"$work/pgrep.calls"
[ "${#calls[@]}" = 1 ] || fail "pgrep ran ${#calls[@]} times in a pass"
pattern=${calls[0]#-l -x }
[ "$pattern" != "${calls[0]}" ] || fail "pgrep arguments: ${calls[0]}"
names=$(tr '|' '\n' <<<"$pattern" | sort | tr '\n' ' ')
expected='aruco_detector_ control_mux_nod fastlio_mapping health_monitor_ lidar_sector_no '
expected+='localization_no obstacle_avoida odometry_monito path_follower_n planner_node '
[ "$names" = "$expected" ] || fail "pgrep pattern: $pattern"

printf 'Name:\tplanner_node\nCpus_allowed_list:\t7\n' >"$work/proc/102/status" # pinned now
printf 'Name:\taruco_detector_\nCpus_allowed_list:\t4\n' >"$work/proc/110/status"
thread 103 1031 5 -5
thread 106 106 6 -10
thread 106 107 6 -10 dds.ev.0
thread 106 108 5
thread 106 109 7
thread 106 111 4
pass
[ ! -s "$work/taskset.calls" ] || fail "taskset for pinned processes: $(<"$work/taskset.calls")"
[ ! -s "$work/renice.calls" ] || fail "renice at the nice value: $(<"$work/renice.calls")"

# Tids across a digit boundary (numeric, not lexical, order) and more threads than spread cores
# (the round-robin wraps): FAST-LIO's 5 other threads on 4, 7, 5, 4, 7, newest first; the
# odometry monitor goes to FAST-LIO's core 6.
rm -rf "$work/proc" "$work/pgrep.out"
mkdir -p "$work/proc"
process 997 fastlio_mapping 0-3
process 112 odometry_monito 4
thread 997 997 0-3               # the main thread: 6, nice -10
thread 997 998 0-3               # the oldest other thread: 7 (fifth in turn)
thread 997 999 0-3 0 dds.ev.0    # a DDS thread: 6, nice -10
thread 997 1000 0-3              # 4 (the turn wraps)
thread 997 1001 0-3              # 5
thread 997 1002 0-3              # 7
thread 997 1003 0-3              # the newest: 4
pass
expected_calls=$'-pc 4 1003\n-pc 7 1002\n-pc 5 1001\n-pc 4 1000\n-pc 6 999\n-pc 7 998\n-pc 6 997'
expected_calls+=$'\n-apc 6 112'
[ "$(<"$work/taskset.calls")" = "$expected_calls" ] || fail "taskset: $(<"$work/taskset.calls")"
expected_nice=$'-10 -p 999\n-10 -p 997'
[ "$(<"$work/renice.calls")" = "$expected_nice" ] || fail "renice: $(<"$work/renice.calls")"

echo 'dharma-pin.sh: ok'
