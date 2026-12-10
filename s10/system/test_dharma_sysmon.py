#!/usr/bin/env python3
"""Test dharma_sysmon.py's /proc and /sys parsing on a fake tree (no ROS): two samples one second
apart, the CPU shares from the tick deltas, the names (never an argument), the watched processes
and their threads. Run: python3 s10/system/test_dharma_sysmon.py
"""

import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dharma_sysmon as sysmon  # noqa: E402

SECRET = 'rtsp://admin:hunter2@10.0.0.1:554/live'
STAT_TAIL = b'intr 123456 0 0 7 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\nctxt 999\nbtime 1700000000\n'
MEMINFO = b'''MemTotal:        7966736 kB
MemFree:          812344 kB
MemAvailable:    4194304 kB
Buffers:           12345 kB
SwapCached:            0 kB
SwapTotal:       1048576 kB
SwapFree:         524288 kB
'''


class FakeTree:
    def __init__(self, root):
        self.proc = os.path.join(root, 'proc')
        self.sys = os.path.join(root, 'sys')
        os.makedirs(self.proc)

    def write(self, path, data):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as f:
            f.write(data if isinstance(data, bytes) else data.encode())

    @staticmethod
    def stat(pid, comm, ticks, start=1000, nice=0, rss=2560, core=0):
        """A /proc stat line: field N (proc(5)) is fields[N - 3]; ticks split into utime, stime."""
        fields = ['0'] * 50
        fields[0] = 'S'
        fields[11], fields[12] = str(ticks - ticks // 3), str(ticks // 3)
        fields[16], fields[19], fields[21], fields[36] = str(nice), str(start), str(rss), str(core)
        return f'{pid} ({comm}) {" ".join(fields)}\n'

    def process(self, pid, comm, argv, ticks, threads=None, **kw):
        base = os.path.join(self.proc, str(pid))
        self.write(os.path.join(base, 'stat'), self.stat(pid, comm, ticks, **kw))
        self.write(os.path.join(base, 'cmdline'), ''.join(a + '\0' for a in argv))
        for tid, (name, thread_ticks, core) in (threads or {}).items():
            self.write(os.path.join(base, 'task', str(tid), 'stat'),
                       self.stat(tid, name, thread_ticks, core=core))
            self.write(os.path.join(base, 'task', str(tid), 'comm'), name + '\n')

    def system(self, cpu0, cpu1, load, uptime):
        """cpu0, cpu1: (busy, idle) jiffies; busy as user, idle as idle + iowait; uptime ticks."""
        lines = []
        for name, (busy, idle) in (('cpu', (cpu0[0] + cpu1[0], cpu0[1] + cpu1[1])),
                                   ('cpu0', cpu0), ('cpu1', cpu1)):
            lines.append(f'{name} {busy} 0 0 {idle - idle // 4} {idle // 4} 0 0 0 0 0\n')
        self.write(os.path.join(self.proc, 'stat'), ''.join(lines).encode() + STAT_TAIL)
        self.write(os.path.join(self.proc, 'loadavg'), f'{load} 1.50 1.25 3/412 4242\n')
        self.write(os.path.join(self.proc, 'meminfo'), MEMINFO)
        self.write(os.path.join(self.proc, 'uptime'), f'{uptime / sysmon.HZ:.2f} 1234.56\n')


BRIDGE = ['/usr/bin/python3', '/home/user/dharma/install/dharma_bridge/lib/dharma_bridge/'
          'bridge_node', '--ros-args', '--params-file', '/x/bridge_params.yaml']
LIDAR = ['/usr/bin/python3', '/home/user/dharma/install/dharma_perception/lib/dharma_perception/'
         'lidar_sector_node', '--ros-args', '--log-level', 'info']


class SamplerTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.tree = t = FakeTree(self.tmp.name)
        t.write(os.path.join(t.sys, 'devices/system/cpu/isolated'), '4-7\n')
        for zone, kind, temp in ((0, 'soc-thermal', '49923'), (1, 'bigcore0-thermal', '50846'),
                                 (10, 'soc-thermal', '51000')):
            t.write(os.path.join(t.sys, f'class/thermal/thermal_zone{zone}/type'), kind + '\n')
            t.write(os.path.join(t.sys, f'class/thermal/thermal_zone{zone}/temp'), temp + '\n')
        t.write(os.path.join(t.sys, 'class/thermal/thermal_zone2/type'), 'gpu-thermal\n')  # no temp

    def tearDown(self):
        self.tmp.cleanup()

    def populate(self, second):
        """The fake system at sample 0 or 1; between them each busy one runs its share."""
        t = self.tree
        t.system(cpu0=(1000 + 50 * second, 3000 + 50 * second),
                 cpu1=(500 + 25 * second, 4000 + 75 * second), load='2.00',
                 uptime=5000 + 100 * second)  # ticks: each task below started before
        # 20 busy unwatched processes, 61-80 % each: the top 15 are 66-80 %
        for i in range(20):
            t.process(2000 + i, f'busy{i}', [f'/usr/bin/busy{i}'], 1000 + (61 + i) * second)
        # Watched ones at low CPU still listed, with their threads
        t.process(100, 'lidar_sector_no', LIDAR, 1000 + 50 * second, nice=0, rss=25600, core=7,
                  threads={100: ('lidar_sector_no', 500, 7),
                           101: ('lidar_sector_no', 300 + 30 * second, 7),
                           102: ('ROS2 dds) (rcv', 200 + 20 * second, 1)})
        t.process(200, 'gscam_node', ['/opt/ros/jazzy/lib/gscam/gscam_node', '--ros-args', '-r',
                                      '__ns:=/s10/front_camera', '-r', '__node:=front_camera', '-p',
                                      f'gscam_config:=rtspsrc location={SECRET} ! decodebin'],
                  400 + 12 * second, threads={200: ('gscam_node', 400 + 12 * second, 2)})
        t.process(300, 'ros2', ['/usr/bin/python3', '/opt/ros/jazzy/bin/ros2', 'bag', 'record',
                                '-o', '/home/user/trial-logs/x', '/system/stats'],
                  900 + 40 * second, nice=5, core=3)
        t.process(301, 'ros2', ['/usr/bin/python3', '/opt/ros/jazzy/bin/ros2', 'launch',
                                's10_bringup', 's10_driver.launch.py'], 10)
        t.process(302, 'bridge_node', BRIDGE, 100 + 5 * second)
        t.process(600, 'python3', ['python3', '/tmp/sidecam/ros/sidecam_node.py', '--ros-args'],
                  50 + second)
        t.process(601, 'bash', ['bash', '/tmp/sidecam/dry.sh', 'gstreamer'], 1)
        t.process(602, 'bash', ['bash', '-c', 'cd /tmp/sidecam && ./run'], 1)
        # Unwatched, idle: named by comm (an sshd title, a kernel thread), so not listed
        t.process(400, 'sshd', ['sshd: user@pts/0'], 5)
        t.process(500, 'kworker/0:1', [], 5)
        # pid 800 reused between the samples (another start time): counted from 0, not negative
        if second:
            t.process(800, 'fastlio_mapping', ['/x/lib/fast_lio/fastlio_mapping'], 10, start=5050)
        else:
            t.process(800, 'fastlio_mapping', ['/x/lib/fast_lio/fastlio_mapping'], 5000)
        # First seen at the second sample: started since the first (all its ticks count), or
        # before it (it counts from now)
        if second:
            t.process(900, 'obstacle_avoida', ['/x/lib/n/obstacle_avoidance_node'], 7, start=5001)
            t.process(901, 'path_follower_n', ['/x/lib/n/path_follower_node'], 300, start=4000)

    def test_two_samples(self):
        sampler = sysmon.Sampler(self.tree.proc, self.tree.sys, own_pid=302)
        self.addCleanup(sampler.close)
        self.populate(0)
        first = sampler.sample(10.0, 1700000010.0)
        self.assertIsNone(first['dt'])
        self.assertEqual(first['cpu'], [None, None])
        self.populate(1)
        msg = sampler.sample(10.0 + 100 / sysmon.HZ, 1700000011.0)  # 100 ticks later
        text = json.dumps(msg)
        self.assertNotIn('hunter2', text)
        self.assertNotIn('rtsp', text)

        self.assertEqual(msg['isolated'], '4-7')
        self.assertEqual(msg['cpu'], [50.0, 25.0])
        self.assertEqual(msg['cpu_all'], 37.5)
        self.assertEqual(msg['load'], [2.0, 1.5, 1.25])
        self.assertEqual(msg['tasks'], {'running': 3, 'total': 412})
        self.assertEqual(msg['mem'], {'total': 7780, 'available': 4096, 'swap_total': 1024,
                                      'swap_free': 512})
        self.assertEqual(msg['temp_c'], {'soc-thermal': 49.9, 'bigcore0-thermal': 50.8,
                                         'gpu-thermal': None, 'soc-thermal#10': 51.0})
        self.assertEqual(msg['sysmon_cpu'], 5.0)

        procs = {p['pid']: p for p in msg['procs']}
        self.assertEqual([p['cpu'] for p in msg['procs']],
                         sorted((p['cpu'] for p in msg['procs']), reverse=True))
        busy = sorted(pid - 2000 for pid in procs if pid >= 2000)
        self.assertEqual(busy, list(range(5, 20)))  # the top 15: 66-80 %
        self.assertEqual(procs[2019]['cpu'], 80.0)
        self.assertNotIn('watch', procs[2019])
        self.assertNotIn(400, procs)
        self.assertNotIn(500, procs)
        self.assertNotIn(301, procs)  # ros2 launch ... s10_driver.launch.py is no s10_driver
        self.assertNotIn(601, procs)  # the side camera's shell script
        self.assertNotIn(602, procs)  # inline shell code naming it

        lidar = procs[100]
        self.assertEqual(lidar, {
            'pid': 100, 'name': 'lidar_sector_node', 'cpu': 50.0,
            'rss_mb': round(25600 * sysmon.PAGE_MB, 1), 'nice': 0, 'core': 7,
            'watch': 'lidar_sector_node', 'threads': [
                {'tid': 101, 'name': 'lidar_sector_no', 'cpu': 30.0, 'core': 7},
                {'tid': 102, 'name': 'ROS2 dds) (rcv', 'cpu': 20.0, 'core': 1},
                {'tid': 100, 'name': 'lidar_sector_no', 'cpu': 0.0, 'core': 7}]})
        self.assertEqual((procs[200]['name'], procs[200]['watch'], procs[200]['cpu']),
                         ('gscam_node', 'front_camera', 12.0))
        self.assertEqual((procs[300]['name'], procs[300]['watch'], procs[300]['nice']),
                         ('ros2 bag record', 'ros2_bag_record', 5))
        self.assertEqual((procs[302]['name'], procs[302]['watch']),
                         ('bridge_node', 'dharma_bridge'))
        self.assertEqual((procs[600]['name'], procs[600]['watch']), ('sidecam_node.py', 'sidecam'))
        self.assertEqual((procs[800]['watch'], procs[800]['cpu']), ('fastlio_mapping', 10.0))
        self.assertEqual((procs[900]['watch'], procs[900]['cpu']), ('obstacle_avoidance_node', 7.0))
        self.assertEqual((procs[901]['watch'], procs[901]['cpu']), ('path_follower_node', 0.0))

    def test_threads_relisted(self):
        """Between listings (every RELIST samples) only the threads known are read."""
        sampler = sysmon.Sampler(self.tree.proc, self.tree.sys)
        self.addCleanup(sampler.close)
        self.populate(0)
        sampler.sample(10.0, 1700000010.0)
        self.tree.write(os.path.join(self.tree.proc, '100/task/103/stat'),
                        self.tree.stat(103, 'late thread', 900))
        tids = []
        for n in range(1, sysmon.RELIST):  # samples 2 .. RELIST
            msg = sampler.sample(10.0 + n, 1700000010.0 + n)
            lidar = next(p for p in msg['procs'] if p['pid'] == 100)
            tids.append(sorted(t['tid'] for t in lidar['threads']))
        self.assertEqual(tids[:-1], [[100, 101, 102]] * (sysmon.RELIST - 2))
        self.assertEqual(tids[-1], [100, 101, 102, 103])
        self.assertEqual(lidar['threads'][-1]['cpu'], 0.0)  # started before: counted from now

    def test_names(self):
        cases = [
            (['/usr/lib/systemd/systemd-journald'], 'x', ('systemd-journald', None)),
            (['/usr/bin/python3', '-u', '-m', 'http.server'], 'x', ('http.server', None)),
            (['python3', '-c', 'import sidecam'], 'python3', ('python3', None)),
            (['/home/user/vendor_ws/install/s10_driver/lib/s10_driver/s10_driver_node',
              '--ros-args'], 's10_driver_node', ('s10_driver_node', 's10_driver')),
            (['/bin/bash', '/home/user/dharma_robots/s10/system/s10-front-camera.sh'], 'bash',
             ('s10-front-camera.sh', 'front_camera')),
            (['/opt/ros/jazzy/lib/gscam/gscam_node', '--ros-args', '-r', '__ns:=/s10/left_camera',
              '-r', '__node:=left_camera'], 'gscam_node', ('gscam_node', 'left_camera')),
            (['/x/lib/dharma_perception/side_obstacle_node', '--ros-args', '-r',
              '__node:=sidecam_obstacles'], 'side_obstacle_n', ('side_obstacle_node', 'sidecam')),
            (['/usr/bin/python3', '/opt/ros/jazzy/bin/ros2', 'topic', '/odom'], 'ros2',
             ('ros2 topic', None)),
            ([f'{SECRET}'], 'odd', ('odd', None)),
            ([], 'kthreadd', ('kthreadd', None)),
        ]
        for argv, comm, expected in cases:
            with self.subTest(argv=argv):
                self.assertEqual(sysmon.name_of(argv, comm), expected)


if __name__ == '__main__':
    unittest.main(verbosity=1)
