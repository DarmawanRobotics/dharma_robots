#!/bin/bash
# Pin the heavy Dharma nodes onto the Cortex-A76 cores 4-7 of the S10 NOS (RK3588).
# The kernel boots with isolcpus=4,5,6,7 (vendor DTB bootargs). Isolated cores take no part in
# load balancing, so without this every Dharma process runs on the four A55 cores (0-3), which
# then sit at 100% busy while 4-7 idle. One core per process: inside isolcpus a multi-core mask
# is not balanced either. The vendor real-time threads (imu_node RR99, rslidar RR45) keep their
# priority over these SCHED_OTHER tasks. Processes not listed (bridge, s10 driver,
# robot_state_publisher, light nodes, the front camera's gscam and the image throttle) stay on 0-3.
# aruco_detector_node (the front camera's tags, 3 images a second) shares core 4 with localization,
# which uses its tags: about 20-25% of an A76 while the site declares tags, about half an A55 core
# beside the bridge and its video unpinned (estimated from 20 ms an image on the PC).
#
# Every PERIOD_SEC one pass: a single pgrep for all the names, each affinity read from
# /proc/<pid>/status with bash builtins, and taskset (all threads) only for a process on the
# wrong core: a new or respawned one. Installed as /usr/local/bin/dharma-pin.sh, run by
# dharma-pin.service; see the README (installing it needs the owner's OK).
# Tests: PROC_ROOT is the proc tree to read (default /proc), DHARMA_PIN_ONCE=1 runs one pass.

declare -A CPU=(
  [localization_no]=4 [aruco_detector_]=4
  [path_follower_n]=5 [control_mux_nod]=5 [obstacle_avoida]=5 [health_monitor_]=5
  [fastlio_mapping]=6 [odometry_monito]=6
  [lidar_sector_no]=7 [planner_node]=7
)
# Processes whose threads are spread. The main thread and the DDS threads (dds.*, the input of
# the clouds and the IMU) stay on its CPU core above, at its MAIN_NICE. Every other thread (the
# OpenMP workers of FAST-LIO's surface search, built with MP_EN since 2026-12-11, its map and
# rclcpp threads) goes round-robin on these cores, newest first, so the workers (created last)
# get one core each, at its WORKER_NICE. FAST-LIO took about 80% of a core in AUTO on the S10
# (2026-12-11: main 36%, two workers about 20% each, DDS 3%).
declare -A SPREAD=(
  [fastlio_mapping]='4 7 5'
)
declare -A MAIN_NICE=(
  [fastlio_mapping]=-10
)
# The workers share their cores with localization (4), lidar_sector (7) and the follower and mux
# (5). At nice -10 (2026-12-09 to 12-11) they took the cores from the safety chain: the mux saw no
# fresh safety scan 40-60 times a minute in AUTO (FIELD STALE, a stop each). At 0 they take a
# fair share below the nodes at -5. The surface search hands out its chunks dynamically, so a
# worker that starts late does not keep a fixed share of the work, but the main thread still
# waits for every worker at the end of each parallel region: a worker preempted on its core
# delays FAST-LIO by up to a time slice of the node that preempted it.
declare -A WORKER_NICE=(
  [fastlio_mapping]=0
)
# Nice value of every thread of a process that is not spread: the safety chain (the safety scan,
# the mux that gates every command on it, the follower) runs before anything else on its core.
declare -A NICE=(
  [lidar_sector_no]=-5 [control_mux_nod]=-5 [path_follower_n]=-5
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

# Set REPLY to the nice value of task $1 (pid/task/tid) without a fork; fail when it is gone.
niceness() {
  local stat=''
  local -a fields
  read -r stat 2>/dev/null <"$PROC_ROOT/$1/stat" || return 1
  read -r -a fields <<<"${stat##*) }" # field 19, nice, is the 17th after the name
  REPLY=${fields[16]:-}
  [ -n "$REPLY" ]
}

# Set the nice value of task $1 (pid/task/tid) to $2 unless it has it ('' : leave it).
set_nice() {
  if [ -n "$2" ] && niceness "$1" && [ "$REPLY" != "$2" ]; then
    renice "$2" -p "${1##*/}" >/dev/null 2>&1
  fi
}

# Pin the threads of pid $1: the main thread and the DDS threads on core $2 at nice $4, the
# others round-robin on cores $3, newest (highest tid) first, at nice $5.
pin_threads() {
  local pid=$1 main=$2 main_nice=${4:-} worker_nice=${5:-} i=0 tid want nice comm task
  local -a cores tids
  read -r -a cores <<<"$3"
  for task in "$PROC_ROOT/$pid/task"/*; do
    tid=${task##*/}
    [[ $tid =~ ^[0-9]+$ ]] && tids+=("$tid") # no task directory: the process exited
  done
  [ "${#tids[@]}" -gt 0 ] || return 0
  mapfile -t tids < <(printf '%s\n' "${tids[@]}" | sort -rn)
  for tid in "${tids[@]}"; do
    comm=''
    read -r comm 2>/dev/null <"$PROC_ROOT/$pid/task/$tid/comm"
    if [ "$tid" = "$pid" ] || [[ $comm == dds.* ]]; then
      want=$main nice=$main_nice
    else
      want=${cores[i % ${#cores[@]}]} nice=$worker_nice
      i=$((i + 1))
    fi
    if allowed "$pid/task/$tid" && [ "$REPLY" != "$want" ]; then
      taskset -pc "$want" "$tid" >/dev/null 2>&1
    fi
    set_nice "$pid/task/$tid" "$nice"
  done
}

# Set the nice value of every thread of pid $1 to $2.
nice_threads() {
  local task
  for task in "$PROC_ROOT/$1/task"/*; do
    [[ ${task##*/} =~ ^[0-9]+$ ]] || continue
    set_nice "$1/task/${task##*/}" "$2"
  done
}

# One pass: pin every listed process whose affinity is not its core.
pin_pass() {
  local pid comm want
  while read -r pid comm; do
    want=${CPU[$comm]:-}
    if [ -n "$want" ] && [ -n "${SPREAD[$comm]:-}" ]; then
      pin_threads "$pid" "$want" "${SPREAD[$comm]}" "${MAIN_NICE[$comm]:-}" \
        "${WORKER_NICE[$comm]:-}"
      continue
    fi
    if [ -z "$want" ] || ! allowed "$pid"; then
      continue # not a listed name, or it exited meanwhile
    fi
    if [ "$REPLY" != "$want" ]; then
      taskset -apc "$want" "$pid" >/dev/null 2>&1
    fi
    if [ -n "${NICE[$comm]:-}" ]; then
      nice_threads "$pid" "${NICE[$comm]}"
    fi
  done < <(pgrep -l -x "$PATTERN")
}

pin_pass
while [ "${DHARMA_PIN_ONCE:-0}" != 1 ]; do
  sleep "$PERIOD_SEC"
  pin_pass
done
