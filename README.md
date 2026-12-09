# dharma_robots

One folder per robot: the configuration the Dharma stack launches that robot with. The stack
itself is not here. A robot runs it as released (a clone of the
[Dharma](https://github.com/DarmawanRobotics/Dharma) hub at a release tag, built with colcon),
and the vendor's packages (driver, robot model) build in a workspace of their own.

## A robot config folder

| File           | What it holds                                                                                                                                   |
| -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| `robot.yaml`   | The robot profile: kinematics, the measured footprint and limits, frames, the driver's namespace and topics, the LiDAR and the odometry source. |
| `bringup.yaml` | This robot's defaults of the launch arguments (e.g. `fiducials`, the simulator's docking).                                                      |
| `stack.yaml`   | Per-node overrides of the Dharma package defaults, only what differs on this robot.                                                             |
| `sim.yaml`     | Overrides for the simulator (`sim.launch.py`) only.                                                                                             |
| `sites/`       | The sites the robot works in (maps, routes, tags), one folder per site.                                                                         |

[`example/`](example) is the example folder of the hub (`robots/example`): nothing measured, no
LiDAR or odometry named yet.

## Add a robot

From a Dharma checkout (Python 3.8+ and PyYAML, no ROS needed):

```bash
~/dharma/scripts/new_robot.py m20_unit3 --namespace m20 --out ~/dharma_robots
```

This copies the example with `robot.driver.namespace` set. Then measure the robot and fill in
`robot.yaml` (the braking limits come from `scripts/brake_test.py`), name its LiDAR and its
odometry, and check the folder:

```bash
~/dharma/scripts/check_robot.py ~/dharma_robots/m20_unit3            # exit 0: no problems
~/dharma/scripts/check_robot.py --strict ~/dharma_robots/m20_unit3   # exit 0: ready to launch
```

Exit 0 means the folder has no problems, not that the robot launches: the fields still to fill in
(not measured, no LiDAR topic or frame, the odometry of an external estimator) are listed as
pending, and `robot.launch.py` stops until that list is empty. `--strict` fails on them. With the
stack built and sourced the check is the one of the launch (`dharma_bringup.check`, which also
reads `bringup.yaml` and the node sections of `stack.yaml` and `sim.yaml`); without it, a
structural check: the files parse and `robot.yaml` holds a valid robot block.

## Launch

```bash
source ~/dharma/install/setup.bash
ros2 launch dharma_bringup robot.launch.py config:=$HOME/dharma_robots/m20_unit3
```

`DHARMA_ROBOT_CONFIG` is the default of `config:=`.

## Simulator check

Before the robot moves, run the folder on the simulated robot of `dharma_sim`
(`sim.yaml` applies on top of `stack.yaml`; the measured fields are not needed there):

```bash
ros2 launch dharma_bringup sim.launch.py config:=$HOME/dharma_robots/m20_unit3
```

## Start at boot

On the robot computer, with the Dharma workspace built:

```bash
DHARMA_ROBOT_CONFIG=$HOME/dharma_robots/m20_unit3 \
VENDOR_SETUP=$HOME/vendor_ws/install/setup.bash \
  ~/dharma/scripts/setup.sh install service
```

This writes `/etc/dharma/robot.env` (an absolute `DHARMA_ROBOT_CONFIG`; `VENDOR_SETUP` is sourced
before the stack) and the `dharma.service` unit, which runs
`ros2 launch dharma_bringup robot.launch.py config:=$DHARMA_ROBOT_CONFIG`, the stack sourced last
so its packages win. `scripts/setup.sh check service` names a missing folder or setup file. Logs:
`journalctl -fu dharma`. A robot that ran `robot_bringup.service` gets it disabled, and its
`/etc/robot_bringup/robot.env` values carry over into the new file.

## S10 odometry: FAST-LIO

The S10 runs FAST-LIO inside the stack: `robot.odometry.method: fast_lio` in
[`s10/robot.yaml`](s10/robot.yaml). dharma_odometry starts it behind `wait_still`, which holds
the start (and every respawn) until the IMU is still and level. It reads the vendor's merged
cloud of the two RoboSense Airy (`/LIDAR/POINTS`, frame `lidar_link`, 10 Hz, about 91k points,
each with a float64 absolute timestamp) and the robot's IMU (`/s10/imu`, frame `imu_link`,
200 Hz, the same clock). The `fast_lio` preset writes what FAST-LIO publishes: `/Odometry` at
10 Hz and the TF `camera_init -> body` (mode `bridge`, `body` = `imu_link`), which localization
bridges under `map -> odom`. Its parameters are FAST_LIO's `config/s10_airy.yaml`
(`params_file: fast_lio/config/s10_airy.yaml`): the RoboSense input
(`preprocess.lidar_type: 5`), a 0.5 m blind radius for the robot's own body, the LiDAR-IMU
extrinsic of s10_description, odometry only (no map is saved). s10_driver's `/s10/odom`
(motion-report velocities, IMU heading, no LiDAR) is still published, but it is no longer the
odometry.

Measured on the S10 (2026-12-09): `/Odometry` at 10.0 Hz, FAST-LIO at about 25 % of core 6,
and the pose of the robot lying on its charging pile steady within 1 cm over 45 s, health OK.

**The FAST_LIO it needs.** The RoboSense input and `config/s10_airy.yaml` exist only on the
branch `feat/robosense-airy` of
[DarmawanRobotics/FAST_LIO](https://github.com/DarmawanRobotics/FAST_LIO) (dc16a04) until its
pull request into `dharma` merges. Dharma's `external.repos` pins FAST_LIO 7a70125, which has
neither, until a Dharma pull request moves the pin. Built from 7a70125, FAST_LIO has no
`config/s10_airy.yaml`, and `robot.launch.py` stops, naming `robot.odometry.params_file`. The
S10 builds FAST_LIO without Livox: its workspace has no `livox_ros_driver2` and no Livox-SDK2,
and FAST_LIO then builds without its Livox input. On the robot:

```bash
cd ~/dharma/src/external/FAST_LIO   # FAST_LIO alone, no livox_ros_driver2 next to it
git fetch https://github.com/DarmawanRobotics/FAST_LIO.git feat/robosense-airy
git checkout --detach dc16a04       # after the merge: the commit external.repos pins
cd ~/dharma && source /opt/ros/jazzy/setup.bash
colcon build --packages-select fast_lio --cmake-args -DCMAKE_BUILD_TYPE=Release
```

A workspace without `src/external/FAST_LIO` first clones it there (`git clone --recursive` of the
same URL), then runs the lines above; `scripts/setup.sh install external` would also import
`livox_ros_driver2`, which needs Livox-SDK2. Then restart `dharma` with the robot parked
(`wait_still` and the leveling of `odom` need it still). `dharma-pin.service` gives FAST-LIO
(`fastlio_mapping`) core 6 and spreads its other threads on 5 and 7 (see below); unpinned, it
would run on the A55 cores 0-3 with the driver and the vendor's processes.

**Back to the driver's odometry.** In `s10/robot.yaml`, replace the `robot.odometry` block with
the one this folder had before FAST-LIO (below), then restart `dharma` with the robot parked.
FAST-LIO is then not started, and `dharma-pin.sh` finds no `fastlio_mapping` to pin.
`restart.at_origin` of `odometry_monitor_node` in `stack.yaml` serves both sources. The launch
argument `odometry:=external` alone is not enough: without the driver's `mode`, `topic` and
`rate_hz` in the robot file, the launch stops and names what is missing.

```yaml
/**:
  ros__parameters:
    robot:
      odometry: # replaces the whole odometry block; nothing else changes
        # s10_driver's odom: velocities of the robot's motion report, heading from its IMU; no
        # TF from the driver (publish_tf: false), localization broadcasts odom -> base_link.
        method: external
        params_file: ""
        mode: topic
        topic: /s10/odom
        rate_hz: 50.0
        world_frame: ""
        body_frame: ""
        imu: main
        watch: true
```

## S10 core pinning

The S10 NOS boots with `isolcpus=4,5,6,7` (vendor DTB bootargs): its four Cortex-A76 cores take
no part in load balancing, so a process runs there only when it is pinned.
[`s10/system/dharma-pin.sh`](s10/system/dharma-pin.sh), run by
[`dharma-pin.service`](s10/system/dharma-pin.service), pins the heavy Dharma nodes one core
each: localization and the odometry monitor on 4, the path follower, the mux, the avoidance
node and health on 5, FAST-LIO (`fastlio_mapping`) alone on 6, the LiDAR sector node and the
planner on 7. FAST-LIO's threads are spread: its main thread on 6, every other thread (the
OpenMP workers of its scan matching, its map thread, DDS) in turn on 5 and 7. Pinned whole to
one core, its OpenMP search ran on that core alone and it fell 0.5-0.6 s behind on the road
(2026-12-09), so the safety scan, which levels on its TF, went blind. Every 3 s the script runs
one `pgrep` for all of them, reads each affinity from `/proc/<pid>/status` (per thread for
FAST-LIO) and runs `taskset -apc` (all threads), or `taskset -pc` per FAST-LIO thread, only
where the affinity is wrong, so a new or respawned node or thread is pinned within 3 s. Other processes (bridge, driver,
robot_state_publisher) stay on cores 0-3. Measured on the S10 with 254 processes, a pass takes
about 70 ms of CPU; the previous script, with a `pgrep` per name and a `taskset` and `sed` per
process, took about 570 ms every 3 s. `s10/system/test_dharma_pin.sh` tests it with `pgrep` and
`taskset` stubbed.

Installing it changes a system setting of the robot: do it only with the owner's OK.

```bash
sudo install -m 755 s10/system/dharma-pin.sh /usr/local/bin/dharma-pin.sh
sudo install -m 644 s10/system/dharma-pin.service /etc/systemd/system/dharma-pin.service
sudo systemctl daemon-reload
sudo systemctl enable --now dharma-pin.service   # after an update: sudo systemctl restart dharma-pin
```

Pin a process that runs; do not start one with `taskset -c <core> <command>` on the S10. Its
`/usr/bin/taskset` carries the file capability `cap_sys_nice=ep` (`getcap /usr/bin/taskset`), so
taskset itself runs in secure-execution mode: the dynamic loader removes `LD_LIBRARY_PATH` (and
`LD_PRELOAD`) from its environment, the command inherits that environment, and a ROS program
then fails to load its libraries. `taskset -apc <core> <pid>`, as `dharma-pin.sh` runs it, only
changes the affinity of a process that has loaded them.

## CI

[`check.yml`](.github/workflows/check.yml) checks out Dharma at the release the robots run
(`DHARMA_REF`) and runs `scripts/check_robot.py` on every top-level folder with a `robot.yaml`.
It has no ROS, so the check is structural only: `bringup.yaml` and the node sections are not
checked there, and pending fields pass. Run the full check (`--strict`) with the stack sourced
before a folder goes on a robot.
Raise `DHARMA_REF` when the robots move to a new release. A second job runs shellcheck on the
scripts in `s10/system`, then `test_dharma_pin.sh`.
