#!/bin/bash
# Pin the heavy Dharma nodes onto the Cortex-A76 cores 4-7 of the S10 NOS (RK3588).
# The kernel boots with isolcpus=4,5,6,7 (vendor DTB bootargs). Isolated cores take no part in
# load balancing, so without this every Dharma process runs on the four A55 cores (0-3), which
# then sit at 100% busy while 4-7 idle. One core per process: inside isolcpus a multi-core mask
# is not balanced either. The vendor real-time threads (imu_node RR99, rslidar RR45) keep their
# priority over these SCHED_OTHER tasks. Processes not listed (bridge, s10 driver,
# robot_state_publisher, light nodes) stay on 0-3.
#
# Every PERIOD_SEC one pass: a single pgrep for all the names, each affinity read from
# /proc/<pid>/status with bash builtins, and taskset (all threads) only for a process on the
# wrong core: a new or respawned one. Installed as /usr/local/bin/dharma-pin.sh, run by
# dharma-pin.service; see the README (installing it needs the owner's OK).
# Tests: PROC_ROOT is the proc tree to read (default /proc), DHARMA_PIN_ONCE=1 runs one pass.

declare -A CPU=(
  [localization_no]=4 [odometry_monito]=4
  [path_follower_n]=5 [control_mux_nod]=5 [obstacle_avoida]=5 [health_monitor_]=5
  [fastlio_mapping]=6
  [lidar_sector_no]=7 [planner_node]=7
)
# Processes whose threads are spread: the main thread on its CPU core above, every other thread
# (FAST-LIO's OpenMP workers and map thread, DDS) round-robin on these cores. FAST-LIO pinned to
# one core ran its OpenMP search on that core alone and fell 0.5-0.6 s behind on the road
# (2026-12-09): the safety scan, which levels on its TF, went blind. Core 6 is FAST-LIO's own.
declare -A SPREAD=(
  [fastlio_mapping]='5 7'
)
PROC_ROOT=${PROC_ROOT:-/proc}
PERIOD_SEC=${PERIOD_SEC:-3}

# The process names (15 characters, as the kernel keeps them) as one pgrep -x alternation
PATTERN=''
for comm in "${!CPU[@]}"; do
  PATTERN+="${PATTERN:+|}$comm"
done

# Set REPLY to the Cpus_allowed_list of pid $1 without a fork; fail when the process is gone.
allowed() {
  local status=''
  read -r -d '' status 2>/dev/null <"$PROC_ROOT/$1/status"
  [[ $status =~ Cpus_allowed_list:[[:space:]]*([0-9,-]+) ]] || return 1
  REPLY=${BASH_REMATCH[1]}
}

# Pin the threads of pid $1: the main thread on core $2, the others round-robin on cores $3.
pin_threads() {
  local pid=$1 main=$2 i=0 tid want task
  local -a cores
  read -r -a cores <<<"$3"
  for task in "$PROC_ROOT/$pid/task"/*; do
    tid=${task##*/}
    [[ $tid =~ ^[0-9]+$ ]] || continue # no task directory: the process exited
    if [ "$tid" = "$pid" ]; then
      want=$main
    else
      want=${cores[i % ${#cores[@]}]}
      i=$((i + 1))
    fi
    if allowed "$pid/task/$tid" && [ "$REPLY" != "$want" ]; then
      taskset -pc "$want" "$tid" >/dev/null 2>&1
    fi
  done
}

# One pass: pin every listed process whose affinity is not its core.
pin_pass() {
  local pid comm want
  while read -r pid comm; do
    want=${CPU[$comm]:-}
    if [ -n "$want" ] && [ -n "${SPREAD[$comm]:-}" ]; then
      pin_threads "$pid" "$want" "${SPREAD[$comm]}"
      continue
    fi
    if [ -z "$want" ] || ! allowed "$pid"; then
      continue # not a listed name, or it exited meanwhile
    fi
    if [ "$REPLY" != "$want" ]; then
      taskset -apc "$want" "$pid" >/dev/null 2>&1
    fi
  done < <(pgrep -l -x "$PATTERN")
}

pin_pass
while [ "${DHARMA_PIN_ONCE:-0}" != 1 ]; do
  sleep "$PERIOD_SEC"
  pin_pass
done
