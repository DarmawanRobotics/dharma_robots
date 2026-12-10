#!/usr/bin/env python3
"""The robot's CPU, thread placement, temperatures and memory on /system/stats, once a second.

Run by dharma-sysmon.service (README, S10 system stats) so the trial bags carry them. Each message
is a std_msgs/String with one JSON object:

  t_mono, t_wall   time.monotonic() and time.time() of the sample; dt the seconds it covers
  isolated         /sys/devices/system/cpu/isolated ("4-7" on the S10)
  cpu              busy % of each core over dt (index = core), cpu_all of all of them
  load, tasks      /proc/loadavg: 1/5/15 min load, running and total tasks
  mem              MB: total, available, swap_total, swap_free
  temp_c           every thermal zone by its type (°C)
  sysmon_cpu       this node's own CPU %
  procs            the TOP processes by CPU over dt, and always the watched ones that run
                   (name_of: the Dharma nodes, driver, cameras, bridge, bag recorder, sidecam):
                   pid, name (short), cpu (% of one core), rss_mb, nice, core (the last one it ran
                   on, field 39 of /proc/<pid>/stat), and for a watched one watch (its label) and
                   threads: its TOP_THREADS threads by CPU (tid, name, cpu, core)

It reads /proc and /sys only, the stat files kept open (Tasks). A process is named by its
program, never by its command line (an argument can carry a URL with credentials); a command line
is read once per process, to name it.
Tests: test_dharma_sysmon.py gives Sampler a fake proc and sys tree.
"""

import heapq
import json
import os
import resource
import time

TOPIC = '/system/stats'
TOP = 15
TOP_THREADS = 5
RELIST = 5  # samples between listings of a watched process's threads (new ones are rare)
HZ = os.sysconf('SC_CLK_TCK')
PAGE_MB = os.sysconf('SC_PAGE_SIZE') / 2**20
INTERPRETERS = ('python', 'bash', 'sh', 'dash')  # with digits and dots stripped: python3.12
WORD = frozenset('abcdefghijklmnopqrstuvwxyz0123456789_')
PATH = WORD | frozenset('ABCDEFGHIJKLMNOPQRSTUVWXYZ.+-/')  # no ':', '@' or space
PROCESS_NODES = ('lidar_sector_node', 'path_follower_node', 'obstacle_avoidance_node',
                 'fastlio_mapping', 'aruco_detector_node')


def read(path, size=4096):
    """The first size bytes of a file (os.read: no Python file object, cheaper per file)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        return os.read(fd, size)
    finally:
        os.close(fd)


def fields(raw):
    """The fields of a /proc stat line after the name (which may hold spaces and parentheses):
    [0] is field 3 (state), so field N of proc(5) is [N - 3].
    """
    return raw[raw.rindex(b')') + 2:].split()


def cpu_times(raw):
    """{'all' or core number: (busy, total) jiffies} from /proc/stat (its cpu lines come first)."""
    cores = {}
    for line in raw.split(b'\n'):
        if not line.startswith(b'cpu'):
            break
        name, *values = line.split()
        values = [int(v) for v in values[:8]]  # user nice system idle iowait irq softirq steal
        total = sum(values)
        cores[int(name[3:]) if name != b'cpu' else 'all'] = (total - values[3] - values[4], total)
    return cores


def meminfo(raw):
    """MB of memory and swap from /proc/meminfo."""
    kb = {}
    for line in raw.split(b'\n'):
        key, _, rest = line.partition(b':')
        if key in (b'MemTotal', b'MemAvailable', b'SwapTotal', b'SwapFree'):
            kb[key.decode()] = int(rest.split()[0])
    return {'total': kb.get('MemTotal', 0) // 1024, 'available': kb.get('MemAvailable', 0) // 1024,
            'swap_total': kb.get('SwapTotal', 0) // 1024,
            'swap_free': kb.get('SwapFree', 0) // 1024}


def program(argv):
    """(path, arguments) of the program a command line runs: for python or a shell, its script."""
    if argv[0].rpartition('/')[2].rstrip('0123456789.') in INTERPRETERS:
        for i in range(1, len(argv)):
            if argv[i] == '-c':  # inline code: the interpreter is the program
                break
            if argv[i] == '-m' and i + 1 < len(argv):
                return argv[i + 1], argv[i + 2:]
            if not argv[i].startswith('-'):
                return argv[i], argv[i + 1:]
    return argv[0], argv[1:]


def name_of(argv, comm):
    """(short name, watch label or None) of a process from its argv (str) and comm.

    The name is the program's file name, ros2 with its verb (ros2 bag record): never an
    argument that could hold a URL. Kernel threads and zombies (no argv) are named by comm.
    """
    if not argv or not argv[0]:
        return comm, None
    path, args = program(argv)
    base = path.rpartition('/')[2]
    if not base or len(base) > 40 or not set(path) <= PATH:  # a title, e.g. sshd: user@pts/0
        return comm, None
    name = base
    if base == 'ros2':
        words = []
        for arg in args[:2]:
            if not (arg and set(arg) <= WORD):
                break
            words.append(arg)
        name = ' '.join(['ros2', *words])
    node = next((a[8:] for a in args if a.startswith('__node:=')), '')  # -r __node:=front_camera
    node = node if set(node) <= WORD else ''
    label = None
    if base in PROCESS_NODES:
        label = base
    elif base.startswith('s10_driver'):
        label = 's10_driver'
    elif base.startswith('gscam'):  # the front camera's, the side cameras': by their node name
        label = node or 'gscam'
    elif base.startswith('s10-front-camera'):
        label = 'front_camera'
    elif base.startswith('s10-side-camera'):
        label = 'side_camera'
    elif '/dharma_bridge/' in path:
        label = 'dharma_bridge'
    elif base == 'ros2' and args[:2] == ['bag', 'record']:
        label = 'ros2_bag_record'
    elif 'sidecam' in base or 'sidecam' in node:
        label = 'sidecam'
    return name, label


def pread(fd):
    try:
        return os.pread(fd, 1024, 0)
    except OSError:  # its task is gone
        return b''


class Tasks:
    """The CPU shares of a set of tasks (the processes, or the threads of one) from their stat
    files. The files are kept open and read again with pread, half the CPU of open, read and close
    (measured on the S10). A stat unchanged since the previous sample is not parsed again: the
    task used no CPU. An entry is (stat bytes, starttime, utime + stime, comm, description).
    A task first seen counts its CPU from its start if it started since the previous sample (its
    starttime >= since, in ticks since boot), else from now.
    """

    def __init__(self, describe=None):
        self.describe = describe  # (key, comm) -> description, for a new task or a new comm
        self.fds = {}
        self.known = {}

    def sample(self, tasks, scale, since):
        """[(CPU %, key, entry)] of tasks ((key, stat path or None: an open one only) pairs):
        CPU % = ticks * scale."""
        fds, known, rows = {}, {}, []
        for key, path in tasks:
            fd = self.fds.pop(key, None)
            raw = pread(fd) if fd is not None else b''
            if not raw:  # not open yet, or the pid was reused
                if fd is not None:
                    os.close(fd)
                if path is None:
                    continue
                try:
                    fd = os.open(path, os.O_RDONLY)
                except OSError:
                    continue
                raw = pread(fd)
                if not raw:
                    os.close(fd)
                    continue
            fds[key] = fd
            before = self.known.get(key)
            if before is not None and before[0] == raw:
                known[key] = before
                rows.append((0.0, key, before))
                continue
            try:
                close = raw.rindex(b')')
                head = raw[close + 2:].split(None, 20)
                start, used = head[19], int(head[11]) + int(head[12])
            except (ValueError, IndexError):
                continue
            comm = raw[raw.index(b'(') + 1:close]
            if before is not None and before[1] == start:  # the same task
                cpu = (used - before[2]) * scale
                description = before[4] if before[3] == comm else None
            else:  # first seen
                cpu, description = (used * scale if int(start) >= since else 0.0), None
            if description is None and self.describe:
                description = self.describe(key, comm)
            entry = known[key] = (raw, start, used, comm, description)
            rows.append((cpu, key, entry))
        self.close()
        self.fds, self.known = fds, known
        return rows

    def close(self):
        for fd in self.fds.values():
            os.close(fd)
        self.fds = {}


def by_cpu(row):
    return row[0]


class Sampler:
    """One sample of the system per call, the CPU shares over the time since the previous one."""

    def __init__(self, proc='/proc', sys='/sys', own_pid=None):
        self.proc = proc
        try:
            self.isolated = read(f'{sys}/devices/system/cpu/isolated').decode().strip()
        except OSError:
            self.isolated = None
        self.zones = []  # (type, temp path)
        thermal = f'{sys}/class/thermal'
        try:
            zones = [z for z in os.listdir(thermal) if z.startswith('thermal_zone')]
        except OSError:
            zones = []
        for zone in sorted(zones, key=lambda z: int(z[12:])):
            try:
                kind = read(f'{thermal}/{zone}/type').decode().strip()
            except OSError:
                continue
            if any(kind == k for k, _ in self.zones):
                kind = f'{kind}#{zone[12:]}'
            self.zones.append((kind, f'{thermal}/{zone}/temp'))
        self.own_pid = os.getpid() if own_pid is None else own_pid
        self.time = None
        self.since = 0  # ticks since boot at the previous sample
        self.count = 0
        self.cores = {}
        self.procs = Tasks(self._name)  # by pid, description (name, label)
        self.threads = {}               # watched pid: Tasks of its threads, by tid

    def close(self):
        for tasks in (self.procs, *self.threads.values()):
            tasks.close()

    def _name(self, pid, comm):
        try:
            argv = read(f'{self.proc}/{pid}/cmdline').split(b'\0')
        except OSError:
            argv = []
        return name_of([a.decode('utf-8', 'replace') for a in argv],
                       comm.decode('utf-8', 'replace'))

    def sample(self, now, wall):
        dt = now - self.time if self.time is not None else None
        scale = 100 / (HZ * dt) if dt else 0.0
        self.time = now
        since, self.since = self.since, int(float(read(f'{self.proc}/uptime').split()[0]) * HZ)
        self.count += 1
        msg = {'t_mono': round(now, 3), 't_wall': round(wall, 3),
               'dt': round(dt, 3) if dt else None, 'isolated': self.isolated}

        cores = cpu_times(read(f'{self.proc}/stat'))
        share = {}
        for core, (busy, total) in cores.items():
            busy0, total0 = self.cores.get(core, (busy, total))
            share[core] = round(100 * (busy - busy0) / (total - total0), 1) if \
                total > total0 else None
        self.cores = cores
        numbers = [c for c in share if c != 'all']
        msg['cpu'] = [share.get(c) for c in range(max(numbers) + 1)] if numbers else []
        msg['cpu_all'] = share.get('all')

        load = read(f'{self.proc}/loadavg').split()
        running, _, total = load[3].partition(b'/')
        msg['load'] = [float(v) for v in load[:3]]
        msg['tasks'] = {'running': int(running), 'total': int(total)}
        msg['mem'] = meminfo(read(f'{self.proc}/meminfo'))
        temps = {}
        for kind, path in self.zones:
            try:
                temps[kind] = round(int(read(path)) / 1000, 1)
            except (OSError, ValueError):
                temps[kind] = None
        msg['temp_c'] = temps

        rows = self.procs.sample(((int(e), f'{self.proc}/{e}/stat')
                                  for e in os.listdir(self.proc) if e.isdigit()), scale, since)
        msg['sysmon_cpu'] = next((round(cpu, 1) for cpu, pid, _ in rows if pid == self.own_pid),
                                 None)
        shown = heapq.nlargest(TOP, rows, key=by_cpu)
        top = {pid for _, pid, _ in shown}
        shown += [row for row in rows if row[2][4][1] and row[1] not in top]
        shown.sort(key=by_cpu, reverse=True)
        threads, procs = {}, []
        for cpu, pid, (raw, _, _, _, (name, label)) in shown:
            f = fields(raw)
            row = {'pid': pid, 'name': name, 'cpu': round(cpu, 1),
                   'rss_mb': round(int(f[21]) * PAGE_MB, 1), 'nice': int(f[16]),
                   'core': int(f[36])}
            if label:
                row['watch'] = label
                tasks = threads[pid] = self.threads.pop(pid, None) or Tasks()
                row['threads'] = self._threads(pid, tasks, scale, since)
            procs.append(row)
        for tasks in self.threads.values():  # no longer running
            tasks.close()
        self.threads = threads
        msg['procs'] = procs
        return msg

    def _threads(self, pid, tasks, scale, since):
        """The TOP_THREADS threads of pid by CPU. The name in a task's stat is the one of
        /proc/<pid>/task/<tid>/comm."""
        task = f'{self.proc}/{pid}/task'
        if tasks.fds and self.count % RELIST:  # the threads known, open
            listed = [(tid, None) for tid in tasks.fds]
        else:
            try:
                listed = [(int(t), f'{task}/{t}/stat') for t in os.listdir(task)]
            except OSError:
                listed = []
        rows = tasks.sample(listed, scale, since)
        return [{'tid': tid, 'name': entry[3].decode('utf-8', 'replace'), 'cpu': round(cpu, 1),
                 'core': int(fields(entry[0])[36])}
                for cpu, tid, entry in heapq.nlargest(TOP_THREADS, rows, key=by_cpu)]


def main():
    import rclpy
    from rclpy.executors import ExternalShutdownException
    from rclpy.parameter import Parameter
    from std_msgs.msg import String

    # One file kept open per process and per thread of the watched ones
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    want = 8192 if hard == resource.RLIM_INFINITY else min(8192, hard)
    if soft != resource.RLIM_INFINITY and soft < want:
        resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

    rclpy.init()
    # Only the publisher: no parameter, logger or type description services, no rosout (fewer
    # endpoints for every participant to discover)
    node = rclpy.create_node(
        'dharma_sysmon', enable_rosout=False, start_parameter_services=False,
        parameter_overrides=[Parameter('start_type_description_service', value=False)])
    publisher = node.create_publisher(String, TOPIC, 10)
    sampler = Sampler()
    sampler.sample(time.monotonic(), time.time())  # the baseline of the first message

    def tick():
        msg = String()
        msg.data = json.dumps(sampler.sample(time.monotonic(), time.time()),
                              separators=(',', ':'))
        publisher.publish(msg)

    node.create_timer(1.0, tick)
    try:
        rclpy.spin(node)
    except (KeyboardInterrupt, ExternalShutdownException):
        pass
    finally:
        sampler.close()
        node.destroy_node()
        rclpy.try_shutdown()


if __name__ == '__main__':
    main()
