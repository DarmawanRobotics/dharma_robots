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
(`fastlio_mapping`) core 6 and spreads its other threads on 4, 7 and 5 (see below); unpinned, it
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

## S10 blind zones

The two RoboSense Airy face ahead and behind (`front_lidar_link`, `back_lidar_link` of
s10_description; optical centres at x ±0.268 m, hemispheres, nothing within the driver's
`min_distance` 0.2 m). The slab beside the body (|x| < 0.267 m) is never observed, and the
black U tube guards, the upper guard bars and the hip actuators beside each head, all inside
the minimum range (they give no points), hide about 40 % of the downward beams. Until the trial
of 2026-12-10 the scan read all of that as free and the robot slid and turned into it. With
Dharma's visibility model and known-free rule (`s10/stack.yaml`, the head of the file):

- `lidar_sector_node` models each head's view (`visibility.*`) with the measured masks of
  [`s10/visibility/`](s10/visibility) and publishes `perception/safety_unseen`; heights near
  the body are measured from a fitted floor from 5 cm (feet, a lying cylinder);
- the mux and the follower (`known_free.*`) drive at most 0.3 m/s in a direction whose braking
  sweep enters space no head sees (ISO 3691-4:2023 4.8.2.1 e) i)), turn at most 0.25 rad/s
  while the body could drift into it, and path shift never slides into it; the follower also
  guards the measured motion (creep, drift, coasting) and an emergency holds every motion;
- the guard bars are body parts (`robot.body.boxes`): self filter, visibility occluders and
  collision geometry (the field reaches x ±0.53 m). The lower U bar box is an estimate from the
  masks (no points, not taped): tape it and correct the box.

Needs Dharma with `robot.body.boxes`, `visibility.*` and `known_free.*`
(an older Dharma stops the launch on the unknown robot parameters). The masks are named
`~/dharma_robots/s10/visibility/*.npz`: the robot's clone of this repository.

**Measuring the masks again** (after any change to the guards, the body or the LiDAR mounts).
Stand the robot still in a room, walls within about 10 m all around, nobody within 3 m. Record
10-30 s of `/LIDAR/POINTS` (`ros2 bag record /LIDAR/POINTS`), then on a computer with Dharma:

```bash
ros2 run dharma_perception visibility_mask --bag BAG --topic /LIDAR/POINTS \
  --head front_lidar_link 0.22417 0 0.0007 0 -1.5707963 -3.14159265 \
  --head back_lidar_link -0.22417 0 0.0007 0 -1.5707963 0 \
  --elevation 0 90 --range-min 0.2 --offset 0 0 0.044 \
  --footprint 0.42 0.42 0.23 --base-height 0.29 \
  --boxes 0.44 0.53 -0.07 0.07 0.30 0.40 -0.53 -0.44 -0.07 0.07 0.30 0.40 \
  --out s10/visibility/
```

The masks here come from the 12 clouds of 2026-12-10 07:10 (`--npz` instead of `--bag`):
78 % of the bins open, 39.7 % / 39.9 % of the downward bins closed (front / rear), 44 / 57 lone
bins opened as sampling noise, 14 / 30 ring-gap bins opened (Dharma's `--close-gaps-deg`, 2° by
default: dead Airy channels and the bins round each head's axis; the rear axis had read unseen
0.6-0.9 m behind the robot). A new mask should give about the same; a much larger closed share
means something stood near the robot.

**Acceptance tests** (ISO 3691-4:2023 5.2; before driving among people, after any change to
`visibility.*`, `known_free.*`, the boxes or the masks, and on each site's floor). Test piece A:
a black cylinder of 200 mm diameter, about 600 mm long, lying on the floor across the path.
Test piece B: a black cylinder of 70 mm diameter, 400 mm high, standing. Someone at the e-stop,
the robot in AUTO on a straight route, then in REMOTE:

1. Ahead and behind: place A, then B, on the path's centre line and at its left and right
   edges (the body's edge ±0.23 m), 2 m away; drive toward it at cruise (0.5 m/s) and at the
   highest speed the site uses. Pass: the robot stops before contact, every time (10 runs
   each). Measure the gap left; note any contact.
2. Sideways (the blind slab): B standing 0.15 m beside the body at x 0, -0.2 and +0.2 m, left
   and right, placed while the robot stands (unseen, not remembered). Command a slide (REMOTE
   vy) and a path-shift pass toward it. Pass: no contact; a slide toward the unseen side goes at
   most 0.3 m/s and stops before B (the head turns to it, or it waits).
3. Turning in place with B 0.10 m from a front corner, then beside the slab at x 0: command a
   turn (REMOTE wz, then a route corner). Pass: no contact; the turn goes at most 0.25 rad/s
   while B is unseen. Repeat after the robot has stood still 2 s (nothing remembered as free).
4. Coasting: drive at 0.7 m/s and release (zero command) with B 1.0 m ahead. Pass: it stops
   before B (the measured coast is 0.3-0.4 m).
5. A covered head: cover the front head with a cloth. Pass: health shows the LiDAR blind or the
   front side unseen; the robot does not drive ahead faster than 0.3 m/s.

Write the results (date, site, floor, the runs and gaps) in the site notes. A failure: keep the
robot away from people and report it with a bag of `/LIDAR/POINTS`, `perception/safety_scan`,
`perception/safety_unseen`, `cmd_vel` and the odometry.

**Left over** (not covered by software): the mux does not model coasting (the follower's
measured check does, AUTO only); a turn may still carry the body up to 0.12 m into unseen space
at 0.25 rad/s; an obstacle does not shadow what lies behind it in the visibility model; the
lower U bar is estimated. Side sensors (ToF or ultrasonics per side) are the real fix.

## S10 making room

The S10 does not pivot: turning in place it walks forward (`robot.yaml` `limits.turn_forward_*`),
and its legs swing beyond the modelled body. `s10/stack.yaml` (`/**/path_follower_node`) turns on
Dharma's making room (dharma_navigation `make_room.*`, off on other robots):

- a turn in place the guard refuses (no room for the creep): it backs up straight by the
  distance the turn model needs plus 0.05 m (at most 0.7 m, 2 attempts per place), then turns;
- a turn in place of 30° or more that the guard lets go, with a seen obstacle within 0.30 m beside
  or ahead of the body: it backs up 0.10 m first, even when the model lets it turn, when that
  gives the turn more room (owner 2026-12-10: the legs hit when it turns at once; 32 of the
  trial's 109 near-obstacle turns ended with a gap below 3 cm). It turns at once in open space
  (the never-seen slab beside the body does not count), beside something (backing up straight
  brings it toward the front corners' sweep) and where 0.10 m does not help: the turn model
  already keeps 0.12 m drift and 0.12 m ahead, so most turns close to something are refused on
  the way and back up as above, at least 0.10 m. Once per place, only into space known free
  behind; at a goal it stays within twice `approach.position_tolerance`;
- an `EMERGENCY` does not back up for the turn (only the retreat below and backtrack move
  under it).

The status shows `making room to turn -90 deg: backing up 0.04 / 0.10 m first (legs: ...)`.
Needs Dharma with `make_room.pre_turn_*` (`dharma_navigation` [Unreleased]); an older Dharma
warns about those two lines and turns without backing up first.

**Switching it off** on the robot, without a restart (the node name as `ros2 node list` shows it):

```bash
ros2 param set /path_follower_node make_room.pre_turn_distance 0.0  # only the back-up first
ros2 param set /path_follower_node make_room.enabled false          # all of making room
```

It applies on the next control tick; a back-up going on stops at once (with
`pre_turn_distance` 0.0 only a back-up before a turn, the status then says
`making room: switched off (make_room.pre_turn_distance 0), stopped`). To keep it across
restarts, put the same in the robot's tuning file `~/.dharma/tuning.yaml` (read at every start,
after this folder; the app's `field_size` keeps other sections), then restart Dharma:

```yaml
/**/path_follower_node:
  ros__parameters:
    make_room.enabled: false
```

Delete those lines (or the file) to go back to this profile.

## S10 retreat

Owner 2026-12-10 (a mall with many children; "this robot is a bit dangerous"): with something
in front the robot may back up, or slide, but the slide may go somewhat backwards, diagonally
back if nobody is there; not with a yaw. `s10/stack.yaml` (`/**/path_follower_node`) turns on
Dharma's retreat (dharma_navigation `retreat.*`, off on other robots), with its defaults:

- an `EMERGENCY` (something in the emergency cone ahead) seen for 1.0 s (`retreat.after_sec`;
  someone passing makes no motion) backs the robot 0.3 m away (`retreat.distance`) at 0.15 m/s
  (`retreat.speed`), **translating only**: no yaw at all, because a turn walks the S10 forward
  into what is there (`robot.yaml` `limits.turn_forward_*`);
- straight back or up to 60° off it (`retreat.max_angle_deg`), away from the obstacle: one ahead
  on the right goes rear-left, one on the left rear-right, one dead ahead straight back (or the
  freer diagonal when straight back has no room). Never purely sideways: the sideways slide of
  the trial went into the slab beside the body no head sees (`path_shift.emergency_slide` stays
  false);
- it steers against the forward creep of a slide (about 0.08 m/s on the S10; the measured
  motion, `safety.check_measured`) and stops when it still drifts more than 70° off straight
  back or 0.02 m forward;
- only with the known-free rule (`known_free.enabled`, on here) and only into space known free
  for the whole distance (the rear head, the stop margin and the braking distance; not at all
  while `perception/safety_unseen` is stale), checked every tick: someone stepping in behind
  holds it. It ends on its distance, never because the obstacle is no longer seen; then the
  route, making room and backtrack go on;
- 2 attempts (`retreat.attempts`) until the robot gets 0.5 m on along the route (a replan keeps
  the count), then no more retreats there. It does not then hold for ever: backtrack still backs
  up 1 m straight along the driven path once stuck 5 s (`backtrack.after_sec`), 3 times
  (`backtrack.max_attempts`), so a child following the robot pushes it back at most
  2 x 0.3 m + 3 x 1.0 m. The control mux checks every retreat command with its protective field
  as any other.

The status shows `EMERGENCY: obstacle in the emergency cone | retreat in 0.4 s` (only while a
retreat can follow), then `EMERGENCY: retreating 0.12 / 0.30 m rear-left 60 deg (attempt 1/2)`;
holding: `... | no retreat: nothing known free 0.30 m behind` or
`... | retreated 2 times here, no more retreats`.
Needs Dharma with `retreat.*` (`dharma_navigation` [Unreleased]); an older Dharma warns about
the line and holds every motion as before.

**Residual risk**: a child crouching at a rear-side corner inside the slab no head sees
(|x| < 0.267 m beside the body) and never seen from further away is not known; a diagonal
retreat sweeps that corner first. Someone at the e-stop for the first tries.

**Switching it off** on the robot, without a restart:

```bash
ros2 param set /path_follower_node retreat.enabled false
```

A retreat going on stops at once (zero command, status
`EMERGENCY: retreat switched off (retreat.enabled false), stopped`) and an emergency holds every
motion again. To keep it across restarts put `retreat.enabled: false` under
`/**/path_follower_node` `ros__parameters` in `~/.dharma/tuning.yaml`, as for making room above.

## S10 core pinning

The S10 NOS boots with `isolcpus=4,5,6,7` (vendor DTB bootargs): its four Cortex-A76 cores take
no part in load balancing, so a process runs there only when it is pinned.
[`s10/system/dharma-pin.sh`](s10/system/dharma-pin.sh), run by
[`dharma-pin.service`](s10/system/dharma-pin.service), pins the heavy Dharma nodes one core
each: localization and the tag detector (`aruco_detector_node`, S10 tags below) on 4, the path
follower, the mux, the avoidance node and health on 5, FAST-LIO (`fastlio_mapping`) and the
odometry monitor on 6, the LiDAR sector node and the planner on 7. FAST-LIO's threads are
spread: its main thread and its DDS threads (`dds.*`) on 6 at nice -10, every other thread (the
OpenMP workers of its surface search, built with `MP_EN` on ARM since 2026-12-11, its map and
rclcpp threads) in turn on 4, 7 and 5, newest first, at nice 0. Pinned whole to one core, its
OpenMP search ran on that core alone and it fell 0.5-0.6 s behind on the road (2026-12-09), so
the safety scan, which levels on its TF, went blind. With the workers at nice -10 (2026-12-09 to
12-11) they took the cores from the safety chain and the mux saw no fresh safety scan 40-60 times
a minute in AUTO; the LiDAR sector node, the mux and the follower now run at nice -5, above the
workers. Every 3 s the script runs one `pgrep` for all of them, reads each affinity from
`/proc/<pid>/status` (per thread for FAST-LIO) and runs `taskset -apc` (all threads), or
`taskset -pc` per FAST-LIO thread, only where the affinity is wrong, and `renice` only where a
nice value is wrong, so a new or respawned node or thread is pinned within 3 s. Other processes
(bridge, driver, robot_state_publisher) stay on cores 0-3. Measured on the S10 with 254
processes, a pass takes about 70 ms of CPU; the previous script, with a `pgrep` per name and a
`taskset` and `sed` per process, took about 570 ms every 3 s. `s10/system/test_dharma_pin.sh`
tests it with `pgrep`, `taskset` and `renice` stubbed.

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

## S10 system stats

[`s10/system/dharma_sysmon.py`](s10/system/dharma_sysmon.py), run by
[`dharma-sysmon.service`](s10/system/dharma-sysmon.service), publishes the robot's CPU, thread
placement, temperatures and memory on `/system/stats` once a second, a `std_msgs/String` of JSON
(its fields: the script's docstring), so a trial bag shows what each core and node did. Per core
the busy % and `isolated`; load, memory, swap and every thermal zone; the top 15 processes by CPU
and always the watched ones (the LiDAR sector node, path follower, avoidance, FAST-LIO, the S10
driver, each camera's gscam by its node name, the tag detector, the bridge, `ros2 bag record`,
sidecam), each with its CPU %, RSS, nice and last core, and for a watched one its top 5 threads
with their cores. Processes are named by their program, never by their command line (a camera URL can
carry credentials). It reads `/proc` and `/sys` only, its stat files kept open. Measured on the
S10 (2026-12-10, cores 0-3 at about 100%, load about 20) it takes about 6% of one little core:
2.8% its Python thread (the sampling alone 2.2%) and 3.2% its DDS threads, which any participant
on this graph pays (the idle `ros2` daemon about 5%, an idle stack node about 2.5%).
`s10/system/test_dharma_sysmon.py` tests the parsing on a fake `/proc` tree.

```bash
sudo install -m 644 s10/system/dharma-sysmon.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now dharma-sysmon
ros2 topic echo --once /system/stats    # with the CLI environment of the checks below
```

## S10 tags (front camera)

Owner decision (2026-12-09): the S10 sees tags with its front camera only, and AprilTag
`tag36h11` only. `bringup.yaml` turns `fiducials` on with Dharma's own detector
(`aruco_detector_node`). It looks only for the tags the active site declares (its `tags.json`,
read live from `site/tags`, every entry `"family": "tag36h11"`), so a tag declared or recorded
from the app is seen at once, without a restart.

The images come from [`s10-front-camera.service`](s10/system/s10-front-camera.service), which runs
[`s10-front-camera.sh`](s10/system/s10-front-camera.sh): gscam reads the front camera from
MediaMTX on the AOS (`rtsp://10.21.33.103:8554/video4`, H.264 1024x576 at 30 fps, no
credentials, the path the app's video plays too), decodes it on the RK3588's hardware decoder,
keeps 3 images a second, cuts 64 px off each side and publishes the 896x576 rest as mono8 on
`/s10/front_camera/image_raw` and `/s10/front_camera/camera_info`, frame
`front_camera_optical_frame` ([`camera/front_gscam.yaml`](s10/camera/front_gscam.yaml)). Cropped,
an image (516 KB) fits Fast DDS's default shared memory segment (512 KiB). The full image
(590 KB) did not: 0 to 2 in 50 reached a subscriber, and the throttle's copy for the detector
was lost as well (measured on the PC, Fast DDS 2.14). The throttle passes every image
(`rate_hz: 0.0` in `stack.yaml`), `dharma-pin.sh` puts the detector on core 4 beside
localization, and localization uses and records tags only within 2.5 m (`tag.max_distance_m`),
recording for 3 s (`tag.record_duration_sec`, about 9 images for the 5 detections it needs).
3 images a second are enough: localization fuses a tag at most every 0.5 s
(`tag.min_interval_sec`), and each image costs the detector about 20 ms on the PC, an estimated
70-80 ms on an A76 core.

Safe without the camera: until the service runs, `apriltag_throttle` and `aruco_detector_node`
start, wait and warn `no camera_info: markers cannot be located` every 30 s. Health sees both
nodes running, and nothing else changes. The service itself does not start (exit 78, no
restart; `journalctl -u s10-front-camera` says why) without gscam or without a usable
calibration: uncalibrated, gscam would publish a camera_info with a zero camera matrix.

**The calibration** is `/home/user/.dharma/camera/front_camera.yaml` on the robot: the
camera_info YAML of the 1024x576 stream, exactly as the PC tool `calibrate_front.py` writes it
(`camera_name: front_camera`, `plumb_bob`). At each start the script checks it (1024x576,
`plumb_bob` or `rational_polynomial`, a camera matrix), crops it like the image (cx minus 64,
width 896) into `/run/s10-front-camera/front_camera.yaml`, and gives gscam
`camera_info_url: file:///run/s10-front-camera/front_camera.yaml`. Never a fisheye
(`equidistant`) model: the detector hands the coefficients to `cv2.solvePnP`.

### S10 tags: owner steps

None of these is done by an agent; each needs the owner's OK. In this order:

1. **The optical frame.** s10_ros2 #6 (merged) adds `front_camera_optical_frame`; the robot still
   runs s10_ros2 c1262bd. From an ssh session with the GitHub forwarding, the robot parked:

   ```bash
   cd ~/vendor_ws/src/s10_ros2 && git pull --ff-only   # 52d1f71 or later
   cd ~/vendor_ws && source /opt/ros/jazzy/setup.bash
   colcon build --packages-select s10_description
   sudo systemctl restart s10-driver
   ```

   `ros2 run tf2_ros tf2_echo base_link front_camera_optical_frame` then shows the translation
   0.271 0.000 0.047 and the rotation (quaternion) -0.5 0.5 -0.5 0.5. Without the frame,
   localization skips every detection (`no URDF base_link->front_camera_optical_frame`).

2. **gscam.** The robot's apt refuses any install: vendor packages already have unmet
   dependencies (`libdrm-dev`, the `grid_map` debug symbols). Never run
   `apt --fix-broken install` there: it would change the vendor's libdrm and grid_map. Install
   the three missing packages alone (their other dependencies are installed), through the PC's
   proxy (`python3 -I ~/robotics/work/tools/robot_http_proxy.py 8888` on the PC, an ssh session
   with its RemoteForward 8888):

   ```bash
   mkdir -p /tmp/gscam && cd /tmp/gscam
   P='-o Acquire::http::Proxy=http://127.0.0.1:8888 -o Acquire::https::Proxy=http://127.0.0.1:8888'
   apt-get $P download ros-jazzy-camera-calibration-parsers ros-jazzy-camera-info-manager ros-jazzy-gscam
   sudo dpkg -i ./*.deb
   ```

   A 404 from `download`: `sudo apt-get $P update` first. The root is overlayroot with its upper
   layer on disk: the packages survive a reboot, not a vendor reset of the overlay.

3. **The decoder, once.** `user` is not in the group `video`; the unit adds it:

   ```bash
   sudo -u user -g video timeout -s INT 10 gst-launch-1.0 -v rtspsrc location=rtsp://10.21.33.103:8554/video4 protocols=tcp latency=0 ! rtph264depay ! h264parse ! mppvideodec ! videorate drop-only=true ! video/x-raw,framerate=3/1 ! videocrop left=64 right=64 ! videoconvert ! video/x-raw,format=GRAY8 ! fakesink silent=false >/tmp/front-camera.log 2>&1
   grep -c 'fakesink0: last-message = chain' /tmp/front-camera.log   # about 27, each "516096 bytes"
   ```

   If `mppvideodec` fails, a pull request replaces `h264parse ! mppvideodec` by `avdec_h264` in
   `camera/front_gscam.yaml` (software decoding, about 40% of an A55 core all the time).

4. **Calibrate, on the PC.** A printed chessboard glued flat, one square measured:

   ```bash
   python3 ~/robotics/work/tools/s10-calib/calibrate_front.py --square 0.030 --out ~/front_camera.yaml
   ssh robot 'mkdir -p ~/.dharma/camera'
   scp ~/front_camera.yaml robot:.dharma/camera/front_camera.yaml
   ```

   `--cols` and `--rows` are the inner corners (9 and 6 by default), `--square` the measured edge
   in metres. 25 views or more (the tool takes a view when the board is held still in a new
   place) over the whole image, its corners too; RMS below 0.5 px. Keep the 1024x576 file as it
   is: the script crops it.

5. **The profile and the service**, once this folder's tags change is merged, the robot parked:

   ```bash
   cd ~/dharma_robots && git checkout main && git pull --ff-only
   sudo install -m 755 s10/system/dharma-pin.sh /usr/local/bin/dharma-pin.sh
   sudo systemctl restart dharma-pin
   sudo install -m 644 s10/system/s10-front-camera.service /etc/systemd/system/
   sudo systemctl daemon-reload && sudo systemctl enable --now s10-front-camera
   sudo systemctl restart dharma dharma-bridge
   ```

   dharma-pin first: unpinned, the detector would run on the A55 cores beside the bridge. A
   calibration copied later needs `sudo systemctl restart s10-front-camera` (exit 78 does not
   restart).

6. **Checks**, with the robot's CLI:

   ```bash
   export FASTDDS_BUILTIN_TRANSPORTS=UDPv4
   source /opt/ros/jazzy/setup.bash && source ~/dharma/install/setup.bash
   systemctl status s10-front-camera --no-pager
   ros2 topic hz /s10/front_camera/camera_info                          # about 3 Hz
   ros2 topic echo --once /s10/front_camera/camera_info --field width   # 896
   ros2 topic echo --once /s10/front_camera/camera_info --field k       # the calibration, cx - 64
   journalctl -u dharma --since -10min | grep -E 'aruco ready|site tags|marker seen|no camera_info'
   ```

   Not `hz` on the image: over the CLI's UDPv4 the 516 KB images arrive only now and then, while
   the stack takes them by shared memory. A declared tag in view logs `marker seen`.

7. **The mount's rotation.** The manual gives none: `front_camera_link` is taken as rpy 0 0 0. The
   robot standing on a flat floor, a tag on a wall about 1.5 m straight ahead, its centre
   measured: `ros2 run tf2_ros tf2_echo base_link <tag frame>` shows x about 0.27 + the
   distance, y about 0, z about the tag's height minus 0.29 (base_height). Again turned by about
   20 degrees each way. Off by more than about 1 degree: correct the rpy in s10_ros2.

8. **CPU.** While the site declares tags, `aruco_detector_` should take about 20-25% of core 4
   (estimated, `top -H -p "$(pgrep -x aruco_detector_)"`), and core 4 stay below about 85% in all.
   Above: `[aruco_detector_]=5` in `dharma-pin.sh`, or a Dharma option for the detector's
   decimation (a code change).

### S10 tags: recording them from the app

- The family is always `tag36h11` (the app sends none); the size is the edge of the black square
  in metres (a "15 cm" print may be 15 cm with its white border: measure the black square).
- A tag is declared first (id, size): the detector looks only for declared tags.
- Recording needs the robot localized (on the pile at the start of the day) and standing still,
  the tag 1-2 m ahead of the front camera and facing it within 60 degrees. It averages 3 s,
  needs 5 detections and refuses noise above 5 cm or 3 degrees.
- 0.15 m tags hold to about 2-2.5 m; 0.20-0.25 m tags reach further (`tag.max_distance_m` back
  to 4.0). The camera sits about 0.34 m above the floor: tags about 0.3-1.0 m high, facing where
  the robot comes from. Tags beside or behind the robot are never seen.

### S10 tags: limits

- The images are stamped on arrival, after the stream's delay (not measured, typically
  0.1-0.3 s). Standing still (recording) it does not matter. Driving at 0.8 m/s, 0.2 s is 16 cm,
  turning at 0.5 rad/s about 6 degrees: corrections while moving may be refused by
  localization's gate or pull a little. Watch a recorded tag while the robot turns slowly; if
  the pose jumps, set `tag.auto_correct: false` (tags then localize only while not localized).
- gscam waits forever, publishing nothing, on a stream that is not there; the script starts it
  only once MediaMTX answers. A stream lost later (an AOS restart) likely leaves it waiting too:
  if camera_info stops, `sudo systemctl restart s10-front-camera`.
- A new resolution of `video4` (vendor update) is refused by the script (1024x576 only):
  calibrate again and change the script and the pipeline together.
- MediaMTX needs no credentials today. If it ever does, they never go into
  `camera/front_gscam.yaml`: gscam logs its pipeline at start.

## CI

[`check.yml`](.github/workflows/check.yml) checks out Dharma at the release the robots run
(`DHARMA_REF`) and runs `scripts/check_robot.py` on every top-level folder with a `robot.yaml`.
It has no ROS, so the check is structural only: `bringup.yaml` and the node sections are not
checked there, and pending fields pass. Run the full check (`--strict`) with the stack sourced
before a folder goes on a robot.
Raise `DHARMA_REF` when the robots move to a new release. A second job runs shellcheck on the
scripts in `s10/system`, then `test_dharma_pin.sh`, `test_s10_front_camera.sh` and
`test_dharma_sysmon.py`.
