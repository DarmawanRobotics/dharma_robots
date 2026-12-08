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
~/dharma/scripts/check_robot.py ~/dharma_robots/m20_unit3            # problems: exit 1
~/dharma/scripts/check_robot.py --strict ~/dharma_robots/m20_unit3   # pending fields count too
```

With the stack built and sourced the check is the one of the launch (`dharma_bringup.check`);
without it, a plain Python check of the files and the robot block. Fields still to fill in are
listed as pending; `--strict` fails on them.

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
`ros2 launch dharma_bringup robot.launch.py config:=$DHARMA_ROBOT_CONFIG`.
`scripts/setup.sh check service` names a missing folder. Logs: `journalctl -fu dharma`.

## CI

[`check.yml`](.github/workflows/check.yml) checks out Dharma at the release the robots run
(`DHARMA_REF`) and runs `scripts/check_robot.py` on every top-level folder with a `robot.yaml`.
Raise `DHARMA_REF` when the robots move to a new release.
