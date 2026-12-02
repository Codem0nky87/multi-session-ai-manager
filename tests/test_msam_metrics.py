"""Collector regression tests: python3 -m unittest discover -s tests -v."""
import importlib.util
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

PATH = Path(__file__).resolve().parents[1] / 'app/MultiSessionAIManager/Resources/msam-metrics.py'
spec = importlib.util.spec_from_file_location('metrics', PATH)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class CollectorTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        return target

    def stat(self, pid, ticks, start=10, ppid=1):
        fields = ['S', str(ppid)] + ['0'] * 18
        fields[11], fields[12], fields[19] = str(ticks), '0', str(start)
        self.write(f'proc/{pid}/stat', f'{pid} (a weird ) process) ' + ' '.join(fields))

    def sampler(self, count=24):
        return m.LinuxSampler(str(self.root / 'proc'), str(self.root / 'sys'), list(range(count)))

    def test_cpu_real_deltas_steal_guest_zero_and_reset(self):
        old = (100, 100, 100, 100, 100, 100, 100, 100)
        new = (110, 105, 110, 150, 105, 105, 105, 110)
        previous = dict(utilization=0.0, userUsage=0.0, systemUsage=0.0, idleUsage=0.0)
        actual = m.cpu_percent(old, new, previous)
        self.assertEqual(actual, dict(utilization=35.0, userUsage=15.0, systemUsage=20.0, idleUsage=55.0))
        self.assertEqual(m.cpu_percent(new, new, actual), actual)
        self.assertEqual(m.cpu_percent(new, old, actual), actual)
        # iowait decreasing must not discard the other usable counters.
        changed = m.cpu_percent(old, (110, 100, 100, 190, 99, 100, 100, 100), actual)
        self.assertEqual(changed['utilization'], 10.0)
        self.write('proc/stat', 'cpu 10 20 30 40 50 60 70 80 999 999\n')
        self.assertEqual(self.sampler().snapshot()['cpus']['cpu'], (10, 20, 30, 40, 50, 60, 70, 80))

    def test_affinity_uses_actual_noncontiguous_ids(self):
        with patch.object(m.os, 'cpu_count', return_value=32), patch.object(m.os, 'sched_getaffinity', return_value={3, 7, 11}, create=True):
            self.assertEqual(m.logical_cpu_ids(), [3, 7, 11])

    def test_shared_first_sample_24_cores_and_persistent_zero_delta(self):
        sampler = self.sampler()
        before = {'time': 10.0, 'cpus': {f'cpu{i}': (0,) * 8 for i in range(24)}, 'processes': {}, 'network': {'eth0': (1000, 2000)}}
        before['cpus']['cpu'] = (0,) * 8
        after = {'time': 10.5, 'cpus': {f'cpu{i}': (10, 0, 5, 85, 0, 0, 0, 0) for i in range(24)}, 'processes': {}, 'network': {'eth0': (1500, 3000)}}
        after['cpus']['cpu'] = (240, 0, 120, 2040, 0, 0, 0, 0)
        with patch.object(sampler, 'snapshot', side_effect=[before, after, dict(after, time=11)]), patch.object(sampler, 'sleep') as sleep:
            cpu, net = sampler.sample()
            self.assertEqual(cpu['coreCount'], 24)
            self.assertEqual(cpu['perCoreUsage'], [15.0] * 24)
            self.assertEqual(cpu['utilization'], 15.0)
            self.assertEqual(net['downloadSpeed'], 1000.0)
            self.assertEqual(net['uploadSpeed'], 2000.0)
            cpu2, net2 = sampler.sample()
            self.assertEqual(cpu2['utilization'], 15.0)
            self.assertEqual(net2['downloadSpeed'], 0.0)
            sleep.assert_called_once_with(0.5)

    def test_process_current_usage_reuse_exit_names_and_descendants(self):
        sampler = self.sampler()
        sampler.ticks = 100
        me = os.getpid()
        old = {10: (1, 10000, 1), 11: (1, 100, 2), 12: (1, 100, 3),
               13: (me, 0, 4), 14: (13, 0, 5), me: (1, 0, 6)}
        new = {10: (1, 10250, 1), 11: (1, 10000, 9), 13: (me, 1000, 4),
               14: (13, 1000, 5), me: (1, 1000, 6)}
        self.stat(10, 10250, start=1)
        self.write('proc/10/cmdline', '/usr/bin/python3\0-m\0uvicorn\0api.main:app\0')
        self.assertEqual(sampler.process_stat(10), (1, 10250, 1))
        sampler.previous = {'time': 1, 'cpus': {}, 'processes': old, 'network': {}}
        with patch.object(sampler, 'snapshot', return_value={'time': 2, 'cpus': {}, 'processes': new, 'network': {}}):
            cpu, _ = sampler.sample()
        self.assertEqual(cpu['topProcesses'], [{'id': '10:1', 'name': 'python3 uvicorn', 'usage': 250.0}])
        self.write('proc/10/cmdline', '/usr/bin/node\0/srv/web/server.js\0--secret\0')
        self.assertEqual(sampler.process_name(10), 'node server.js')

    def test_one_busy_core_is_a_share_of_total_capacity(self):
        for count in (8, 32):
            with self.subTest(logical_cores=count):
                sampler = self.sampler(count=count)
                cpus = {f'cpu{i}': (0,) * 8 for i in range(count)}
                sampler.previous = {'time': 1, 'cpus': dict(cpus, cpu=(0,) * 8),
                                    'processes': {}, 'network': {}}
                cpus = {f'cpu{i}': (0, 0, 0, 100, 0, 0, 0, 0) for i in range(count)}
                cpus['cpu0'] = (100, 0, 0, 0, 0, 0, 0, 0)
                cpus['cpu'] = (100, 0, 0, (count - 1) * 100, 0, 0, 0, 0)
                with patch.object(sampler, 'snapshot', return_value={
                        'time': 2, 'cpus': cpus, 'processes': {}, 'network': {}}):
                    cpu, _ = sampler.sample()
                self.assertEqual(cpu['coreCount'], count)
                self.assertEqual(cpu['utilization'], 100.0 / count)
                self.assertEqual(cpu['utilization'], sum(cpu['perCoreUsage']) / count)

    def test_restricted_affinity_keeps_aggregate_and_per_core_consistent(self):
        sampler = self.sampler(count=1)
        sampler.previous = {'time': 1, 'processes': {}, 'network': {},
                            'cpus': {'cpu': (0,) * 8, 'cpu0': (0,) * 8, 'cpu1': (0,) * 8}}
        current = {'time': 2, 'processes': {}, 'network': {},
                   'cpus': {'cpu': (100, 0, 0, 100, 0, 0, 0, 0),
                            'cpu0': (10, 0, 0, 90, 0, 0, 0, 0),
                            'cpu1': (90, 0, 0, 10, 0, 0, 0, 0)}}
        with patch.object(sampler, 'snapshot', return_value=current):
            cpu, _ = sampler.sample()
        self.assertEqual(cpu['utilization'], 10.0)
        self.assertEqual(cpu['perCoreUsage'], [10.0])

    def test_aggregate_weights_each_core_by_its_actual_tick_delta(self):
        sampler = self.sampler(count=2)
        # A 100% busy CPU with 100 ticks and an idle CPU with 300 ticks.
        # Deliberately inconsistent kernel aggregate: use the per-core windows.
        sampler.previous = {'time': 1, 'processes': {}, 'network': {},
                            'cpus': {key: (0,) * 8 for key in ('cpu', 'cpu0', 'cpu1')}}
        with patch.object(sampler, 'snapshot', return_value={
                'time': 2, 'processes': {}, 'network': {}, 'cpus': {
                    'cpu': (200, 0, 0, 200, 0, 0, 0, 0),
                    'cpu0': (100, 0, 0, 0, 0, 0, 0, 0),
                    'cpu1': (0, 0, 0, 300, 0, 0, 0, 0)}}):
            cpu, _ = sampler.sample()
        self.assertEqual(cpu['perCoreUsage'], [100.0, 0.0])
        self.assertEqual(cpu['utilization'], 25.0)

    def test_core_reset_cannot_be_hidden_by_another_cores_growth(self):
        sampler = self.sampler(count=2)
        sampler.previous = {'time': 1, 'processes': {}, 'network': {}, 'cpus': {
            'cpu0': (100, 0, 0, 100, 0, 0, 0, 0),
            'cpu1': (100, 0, 0, 100, 0, 0, 0, 0),
            'cpu': (200, 0, 0, 200, 0, 0, 0, 0)}}
        with patch.object(sampler, 'snapshot', return_value={
                'time': 2, 'processes': {}, 'network': {}, 'cpus': {
                    'cpu0': (0,) * 8,
                    'cpu1': (200, 0, 0, 400, 0, 0, 0, 0),
                    'cpu': (200, 0, 0, 400, 0, 0, 0, 0)}}):
            cpu, _ = sampler.sample()
        self.assertEqual(cpu['utilization'], 25.0)

    def test_network_physical_only_down_resets_and_new_interfaces(self):
        names = ['enp2s0f0', 'wlan0', 'lo', 'veth0', 'br-123', 'docker0', 'virbr0', 'tun0']
        lines = ['header', 'header']
        for name in names:
            lines.append(name + ': 1000 0 0 0 0 0 0 0 2000 0 0 0 0 0 0 0')
            self.write(f'sys/class/net/{name}/operstate', 'down' if name == 'wlan0' else 'up')
            if name != 'tun0':
                self.write(f'sys/class/net/{name}/device/uevent', '')
        self.write('proc/net/dev', '\n'.join(lines))
        sampler = self.sampler()
        self.assertEqual(sampler.snapshot()['network'], {'enp2s0f0': (1000, 2000)})
        sampler.previous = {'time': 1, 'cpus': {}, 'processes': {}, 'network': {'enp2s0f0': (2000, 1000), 'gone': (99, 99)}}
        with patch.object(sampler, 'snapshot', return_value={'time': 2, 'cpus': {}, 'processes': {}, 'network': {'enp2s0f0': (1000, 2000), 'new': (9999, 9999)}}):
            _, network = sampler.sample()
        self.assertEqual(network['downloadSpeed'], 0.0)
        self.assertEqual(network['uploadSpeed'], 1000.0)

    def test_temperature_prefers_hottest_cpu_not_chipset(self):
        for i, kind, temp in [(0, 'pch_wellsburg', 55000), (1, 'x86_pkg_temp', 33000), (2, 'x86_pkg_temp', 35000)]:
            self.write(f'sys/class/thermal/thermal_zone{i}/type', kind)
            self.write(f'sys/class/thermal/thermal_zone{i}/temp', str(temp))
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 35.0)
        for i in (1, 2):
            self.write(f'sys/class/thermal/thermal_zone{i}/temp', 'unavailable')
        # A chipset reading is not a CPU temperature.
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 0.0)
        self.write('sys/class/hwmon/hwmon2/name', 'k10temp')
        self.write('sys/class/hwmon/hwmon2/temp1_input', '42000')
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 42.0)
        self.write('sys/class/thermal/thermal_zone1/temp', '33000')
        self.write('sys/class/hwmon/hwmon2/temp2_input', '49000')
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 49.0)

    def test_temperature_supports_arm_and_acpitz_fallback(self):
        # On ARM / DGX Spark systems without x86_pkg_temp or k10temp, acpitz is the SoC thermal zone.
        for i, temp in [(0, 42800), (1, 40000), (2, 43600)]:
            self.write(f'sys/class/thermal/thermal_zone{i}/type', 'acpitz')
            self.write(f'sys/class/thermal/thermal_zone{i}/temp', str(temp))
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 43.6)

        # Primary sensors (e.g. cpu_thermal or coretemp) take precedence when available.
        self.write('sys/class/thermal/thermal_zone3/type', 'cpu-thermal')
        self.write('sys/class/thermal/thermal_zone3/temp', '52000')
        self.assertEqual(m.linux_temperature(str(self.root / 'sys')), 52.0)

    def test_linux_gpu_discrete_parsing(self):
        output = b"0, 45, 62, 8192, 16384, 120.5, NVIDIA GeForce RTX 4090\n"
        with patch.object(m.subprocess, 'check_output', return_value=output):
            gpu = m.get_linux_gpu()
        self.assertEqual(gpu['modelName'], 'NVIDIA GeForce RTX 4090')
        self.assertEqual(gpu['usagePercent'], 45.0)
        self.assertEqual(gpu['temperature'], 62.0)
        self.assertEqual(gpu['memoryUsed'], 8192.0)
        self.assertEqual(gpu['memoryTotal'], 16384.0)
        self.assertTrue(gpu['utilizationAvailable'])

    def test_linux_gpu_unified_memory_and_compute_apps(self):
        # NVIDIA GB10 / Blackwell / Grace unified memory returns [N/A] for device VRAM.
        smi_gpu = b"0, 96, 70, [N/A], [N/A], 35.2, NVIDIA GB10\n"
        smi_apps = b"4196\n936\n1290\n31066\n"
        def mock_smi(args, **kwargs):
            if any('query-gpu' in a for a in args):
                return smi_gpu
            if any('query-compute-apps' in a for a in args):
                return smi_apps
            raise subprocess.CalledProcessError(1, args)
        with patch.object(m.subprocess, 'check_output', side_effect=mock_smi):
            gpu = m.get_linux_gpu()
        self.assertEqual(gpu['modelName'], 'NVIDIA GB10')
        self.assertEqual(gpu['usagePercent'], 96.0)
        self.assertEqual(gpu['temperature'], 70.0)
        self.assertEqual(gpu['memoryUsed'], 37488.0)
        self.assertEqual(gpu['memoryTotal'], 0.0)
        self.assertTrue(gpu['utilizationAvailable'])

    def test_linux_gpu_handles_failure_and_missing_tool(self):
        with patch.object(m.subprocess, 'check_output', side_effect=FileNotFoundError):
            gpu = m.get_linux_gpu()
        self.assertEqual(gpu['modelName'], '')
        self.assertFalse(gpu['utilizationAvailable'])
        self.assertEqual(gpu['usagePercent'], 0.0)

    def test_memory_top_processes_rank_rss_not_cpu_with_pid_and_safe_name(self):
        for pid, rss, ticks in [(11, 1024, 9000), (12, 8192, 0), (13, 4096, 100)]:
            self.stat(pid, ticks)
            self.write(f'proc/{pid}/status', f'Name:\tworker\nVmRSS:\t{rss} kB\n')
            self.write(f'proc/{pid}/cmdline', '/usr/bin/python3\0-m\0worker\0--secret\0hidden\0')
        # Disappearing, malformed and kernel processes do not hide valid rows.
        self.write('proc/14/status', 'VmRSS: garbage kB')
        self.write('proc/15/status', 'Name: kernel\n')
        memory = m.linux_memory(str(self.root / 'proc'))
        self.assertEqual([p['pid'] for p in memory.get('topProcesses', [])], [12, 13, 11])
        self.assertEqual(memory['topProcesses'][0], {
            'id': '12:10', 'pid': 12, 'name': 'python3 worker', 'rssBytes': 8192 * 1024})
        self.assertNotIn('hidden', json.dumps(memory['topProcesses']))

    def test_memory_process_limit_and_reused_pid(self):
        for pid in range(10, 22):
            self.stat(pid, 0)
            self.write(f'proc/{pid}/status', f'VmRSS: {pid * 1024} kB\n')
        original = m.LinuxSampler.process_stat
        calls = {}
        def changing_stat(sampler, pid):
            value = original(sampler, pid)
            calls[pid] = calls.get(pid, 0) + 1
            if pid == 21 and calls[pid] > 1:
                return value[0], value[1], value[2] + 1
            return value
        with patch.object(m.LinuxSampler, 'process_stat', changing_stat):
            processes = m.linux_memory(str(self.root / 'proc')).get('topProcesses', [])
        self.assertEqual([p['pid'] for p in processes], list(range(20, 10, -1)))

    def test_mac_memory_processes_use_same_rss_shape(self):
        def output(command, **kwargs):
            if command[0] == 'ps' and 'pid=,rss=,comm=' in command:
                return b' 41 1024 /usr/bin/small\n 42 8192 /Applications/Large App\n'
            raise OSError('Unavailable in fixture')
        with patch.object(m, 'get_unix_disks', return_value={}), \
                patch.object(m, 'get_mac_gpu', return_value={}), \
                patch.object(m.subprocess, 'check_output', side_effect=output):
            processes = m.get_mac_metrics()['memory'].get('topProcesses', [])
        self.assertEqual(processes, [
            {'id': '42', 'pid': 42, 'name': 'Large App', 'rssBytes': 8192 * 1024},
            {'id': '41', 'pid': 41, 'name': 'small', 'rssBytes': 1024 * 1024}])

    def test_memory_free_available_anon_and_cache(self):
        self.write('proc/meminfo', '\n'.join(f'{key}: {value * 1024**2} kB' for key, value in dict(MemTotal=256, MemFree=54, MemAvailable=217, AnonPages=25, Cached=150, Buffers=2, SwapTotal=8, SwapFree=7).items()))
        memory = m.linux_memory(str(self.root / 'proc'))
        self.assertEqual((memory['total'], memory['used'], memory['free'], memory['available']), (256.0, 39.0, 54.0, 217.0))
        self.assertEqual((memory['app'], memory['cache'], memory['swap']), (25.0, 152.0, 1.0))
        self.assertEqual(memory['usagePercent'], 39 / 256 * 100)

    def test_disks_sum_data_full_mapper_names_reserved_blocks_and_bind(self):
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/mapper/ubuntu--vg-ubuntu--lv 1000 340 610 36% /
/dev/mapper/vg_data-lv_data 2000 1700 280 86% /data
/dev/mapper/vg_data-lv_data 2000 1700 280 86% /data bind
/dev/loop0 1000 1000 0 100% /snap/x
/dev/bad broken 1 1 1% /bad
'''
        def statvfs(path):
            total, used, available = (1000, 340, 610) if path == '/' else (2000, 1700, 280)
            return SimpleNamespace(f_blocks=total, f_bfree=total-used, f_bavail=available, f_frsize=1024)
        with patch.object(m.sys, 'platform', 'linux'), patch.object(m.subprocess, 'check_output', return_value=output), patch.object(m.os, 'statvfs', side_effect=statvfs):
            disk = m.get_unix_disks()
        self.assertEqual([d['id'] for d in disk['disks']], ['mapper/ubuntu--vg-ubuntu--lv', 'mapper/vg_data-lv_data'])
        self.assertEqual(disk['disks'][1]['volumes'][0]['mountPoint'], '/data')
        self.assertEqual(disk['totalGB'], 3000 / 1024**2)
        self.assertEqual(disk['usedGB'], 2040 / 1024**2)
        self.assertAlmostEqual(disk['usagePercent'], 2040 / (2040 + 890) * 100)
        self.assertEqual(disk['disks'][1]['volumes'][0]['availableGB'], 280 / 1024**2)

    def test_linux_data_mount_pressure_is_preserved_despite_healthy_aggregate(self):
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/sda1 100000 1000 99000 1% /
/dev/sdb1 1000 820 180 82% /data
'''
        with patch.object(m.sys, 'platform', 'linux'), \
                patch.object(m.subprocess, 'check_output', return_value=output), \
                patch.object(m.os, 'statvfs', side_effect=OSError):
            disk = m.get_unix_disks(sys_root=str(self.root / 'sys'))
        data = disk['disks'][1]['volumes'][0]
        self.assertLess(disk['usagePercent'], 2)
        self.assertEqual(disk['platform'], 'linux')
        self.assertTrue(data['isCriticalMount'])
        self.assertEqual(data['availableGB'] / (data['availableGB'] + data['usedGB']), 0.18)

    def test_zfs_data_mount_is_reported_but_memory_filesystems_are_excluded(self):
        self.write('proc/self/mountinfo', '''10 1 8:1 / / rw - ext4 /dev/sda1 rw
11 1 0:50 / /data rw - zfs tank/data rw
12 1 0:51 / /run rw - tmpfs tmpfs rw
13 1 0:52 / /scratch rw - overlay overlay rw
''')
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/sda1 100000 1000 99000 1% /
tank/data 1000 820 180 82% /data
tmpfs 1000 950 50 95% /run
overlay 1000 950 50 95% /scratch
'''
        with patch.object(m.sys, 'platform', 'linux'), \
                patch.object(m.subprocess, 'check_output', return_value=output), \
                patch.object(m.os, 'statvfs', side_effect=OSError):
            disk = m.get_unix_disks(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc'))
        volumes = [v for d in disk['disks'] for v in d['volumes']]
        self.assertEqual([v['mountPoint'] for v in volumes], ['/', '/data'])
        self.assertTrue(volumes[1]['isCriticalMount'])
        self.assertEqual(volumes[1]['availableGB'], 180 / 1024**2)

    def test_nvme_temperature_dedup_uses_controller_and_model_not_sensor_label(self):
        for number, controller, values in [(1, 'nvme0', (39000, 41000)),
                                            (2, 'nvme0', (38000,)),
                                            (3, 'nvme1', (47000,))]:
            monitor = self.root / f'sys/class/hwmon/hwmon{number}'
            self.write(f'sys/class/hwmon/hwmon{number}/name', 'nvme')
            controller_path = self.root / f'sys/class/nvme/{controller}'
            controller_path.mkdir(parents=True, exist_ok=True)
            (monitor / 'device').symlink_to(controller_path, target_is_directory=True)
            for i, value in enumerate(values, 1):
                self.write(f'sys/class/hwmon/hwmon{number}/temp{i}_input', str(value))
        # Identical models are still two separate physical drives.
        for controller in ('nvme0', 'nvme1'):
            self.write(f'sys/class/nvme/{controller}/model', 'Samsung SSD 990 PRO\n')
        sys_root = str(self.root / 'sys')
        self.assertEqual(m.linux_disk_temperatures(sys_root), {'nvme0': 41.0, 'nvme1': 47.0})
        with patch.object(m.sys, 'platform', 'linux'), \
                patch.object(m.subprocess, 'check_output', side_effect=subprocess.TimeoutExpired('df', 3)):
            disk = m.get_unix_disks(sys_root=sys_root)
        self.assertEqual(disk['temperatures'], [
            {'id': 'nvme0', 'model': 'Samsung SSD 990 PRO', 'temperature': 41.0},
            {'id': 'nvme1', 'model': 'Samsung SSD 990 PRO', 'temperature': 47.0}])
        self.assertEqual(m.linux_disk_identity('/dev/nvme0n1p2', sys_root),
                         ('nvme0', 'Samsung SSD 990 PRO'))
        self.assertEqual(m.linux_disk_identity('/dev/nvme0n2', sys_root),
                         ('nvme0', 'Samsung SSD 990 PRO'))
        with patch.object(m.os.path, 'realpath', return_value='/dev/nvme0n1p2'):
            self.assertEqual(m.linux_disk_identity('/dev/disk/by-uuid/volume', sys_root),
                             ('nvme0', 'Samsung SSD 990 PRO'))

    def test_drivetemp_scsi_device_resolves_physical_block_model(self):
        self.write('sys/class/hwmon/hwmon0/name', 'drivetemp')
        self.write('sys/class/hwmon/hwmon0/temp1_input', '43000')
        device = self.root / 'sys/devices/pci/host0/target0/0:0:0:0'
        (device / 'block/sda').mkdir(parents=True)
        (self.root / 'sys/class/hwmon/hwmon0/device').symlink_to(device, target_is_directory=True)
        self.write('sys/class/block/sda/device/model', 'WDC WD40EFRX\n')
        sys_root = str(self.root / 'sys')
        self.assertEqual(m.linux_disk_temperatures(sys_root), {'sda': 43.0})
        self.assertEqual(m.linux_disk_model('sda', sys_root), 'WDC WD40EFRX')

    def test_windows_marks_system_drive_and_retains_each_volume_capacity(self):
        output = json.dumps([
            {'id': 'C:', 'name': 'System', 'mountPoint': 'C:\\', 'totalGB': 100, 'usedGB': 82},
            {'id': 'D:', 'name': 'Data', 'mountPoint': 'D:\\', 'totalGB': 100, 'usedGB': 99}
        ]).encode()
        with patch.object(m.subprocess, 'check_output', return_value=output) as command:
            disk = m.get_windows_disks()
        self.assertEqual(disk['platform'], 'win32')
        volumes = disk['disks'][0]['volumes']
        self.assertEqual([v['isCriticalMount'] for v in volumes], [True, False])
        self.assertEqual([v['availableGB'] for v in volumes], [18, 1])
        # The Python string must preserve the PowerShell backslash.
        self.assertIn("$vol.DriveLetter + ':\\'", command.call_args.args[0][-1])

    def test_linux_disk_temperatures_from_nvme_and_drivetemp_hwmon(self):
        # NVMe drive: hwmon named "nvme" whose device symlink ends in nvme0.
        self.write('sys/class/hwmon/hwmon3/name', 'nvme')
        self.write('sys/class/hwmon/hwmon3/temp1_input', '39000')
        self.write('sys/class/hwmon/hwmon3/temp2_input', 'garbage')
        # SATA drive via drivetemp: device symlink ends in sda.
        self.write('sys/class/hwmon/hwmon4/name', 'drivetemp')
        self.write('sys/class/hwmon/hwmon4/temp1_input', '52000')
        # CPU monitor must not be mistaken for a disk.
        self.write('sys/class/hwmon/hwmon0/name', 'k10temp')
        self.write('sys/class/hwmon/hwmon0/temp1_input', '42000')
        sys_root = str(self.root / 'sys')
        real = {'hwmon3': sys_root + '/class/nvme/nvme0',
                'hwmon4': sys_root + '/class/block/sda',
                'hwmon0': sys_root + '/devices/platform/coretemp.0'}
        with patch.object(m.os.path, 'realpath',
                          side_effect=lambda path: real[os.path.basename(os.path.dirname(path))]):
            temps = m.linux_disk_temperatures(sys_root)
        self.assertEqual(temps, {'nvme0': 39.0, 'sda': 52.0})
        self.assertEqual(m.disk_temperature('nvme0', temps, sys_root), 39.0)
        # Block devices carry the namespace (nvme0n1); map to the controller sensor.
        self.assertEqual(m.disk_temperature('nvme0n1', temps, sys_root), 39.0)
        self.assertEqual(m.disk_temperature('sda', temps, sys_root), 52.0)
        self.assertIsNone(m.disk_temperature('sdb', temps, sys_root))

    def test_mapper_disk_temperature_uses_hottest_slave(self):
        temps = {'sda': 41.0, 'sdb': 55.0}
        self.write('sys/class/block/dm-0/slaves/sda/x', '')
        self.write('sys/class/block/dm-0/slaves/sdb/x', '')
        sys_root = str(self.root / 'sys')
        with patch.object(m.os.path, 'realpath', return_value='/dev/dm-0'):
            self.assertEqual(m.disk_temperature('mapper/vg-lv', temps, sys_root), 55.0)

    def test_disks_attach_temperature_per_physical_disk(self):
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/nvme0n1p1 1000 340 610 36% /
/dev/sda1 2000 1700 280 86% /data
'''
        def statvfs(path):
            total, used, available = (1000, 340, 610) if path == '/' else (2000, 1700, 280)
            return SimpleNamespace(f_blocks=total, f_bfree=total-used, f_bavail=available, f_frsize=1024)
        def identity(device, sys_root='/sys'):
            base = device[5:]
            return (base[:5], 'NVMe SSD') if base.startswith('nvme') else (base[:3], 'SATA Disk')
        with patch.object(m.sys, 'platform', 'linux'), \
                patch.object(m.subprocess, 'check_output', return_value=output), \
                patch.object(m.os, 'statvfs', side_effect=statvfs), \
                patch.object(m, 'linux_disk_identity', side_effect=identity), \
                patch.object(m, 'linux_disk_temperatures', return_value={'nvme0': 38.0, 'sda': 51.0}):
            disk = m.get_unix_disks()
        self.assertEqual([d['temperature'] for d in disk['disks']], [38.0, 51.0])

    def test_mac_disks_have_no_temperature_field_value(self):
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/disk3s3s1 1000 100 500 17% /
'''
        with patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m.shutil, 'disk_usage', return_value=SimpleNamespace(total=1024000, used=512000, free=512000)), \
                patch.object(m.subprocess, 'check_output', return_value=output):
            disk = m.get_unix_disks()
        self.assertIsNone(disk['disks'][0]['temperature'])

    def test_mac_apfs_summary_and_gpu_do_not_need_sudo(self):
        output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/disk3s3s1 1000 100 500 17% /
/dev/disk3s1 1000 300 500 38% /System/Volumes/Data
/dev/disk5s1 100 100 0 100% /private/cryptexd/metal
'''
        with patch.object(m.sys, 'platform', 'darwin'), patch.object(m.shutil, 'disk_usage', return_value=SimpleNamespace(total=1024000, used=512000, free=512000)), patch.object(m.subprocess, 'check_output', return_value=output) as command:
            disk = m.get_unix_disks()
        self.assertEqual(disk['usagePercent'], 50.0)
        self.assertEqual(len(disk['disks']), 1)
        self.assertEqual(disk['disks'][0]['volumes'][0]['usedGB'], 512000 / 1024**3)
        self.assertEqual(disk['platform'], 'darwin')
        self.assertTrue(disk['disks'][0]['volumes'][0]['isCriticalMount'])
        self.assertIn(['df', '-P', '-k', '-l'], [call.args[0] for call in command.call_args_list])
        gpu_data = plistlib.dumps([{'model': 'Apple M3', 'gpu-core-count': 10, 'PerformanceStatistics': {'Device Utilization %': 27, 'In use system memory': 128 * 1024**2}}])
        with patch.object(m.subprocess, 'check_output', return_value=gpu_data) as command:
            gpu = m.get_mac_gpu()
        self.assertEqual(gpu['modelName'], 'Apple M3')
        self.assertEqual(gpu['cores'], 10)
        self.assertEqual(gpu['usagePercent'], 27.0)
        self.assertEqual(gpu['memoryTotal'], 0.0)
        self.assertNotIn('sudo', command.call_args.args[0])

    def test_mac_reports_core_count_and_already_normalized_total_usage(self):
        def output(command, **kwargs):
            if command[0] == 'top':
                return b'CPU usage: 10.0% user, 2.5% sys, 87.5% idle\n'
            if command[0] == 'ps':
                return b'COMM %CPU\nworker 100.0\n'
            raise OSError('Other metrics unavailable in fixture')
        with patch.object(m.os, 'cpu_count', return_value=8), \
                patch.object(m.os, 'getloadavg', return_value=(2.0, 1.0, 0.5)), \
                patch.object(m, 'get_unix_disks', return_value={}), \
                patch.object(m, 'get_mac_gpu', return_value={}), \
                patch.object(m, 'mac_cpu_activity', return_value=(None, [])), \
                patch.object(m.subprocess, 'check_output', side_effect=output):
            cpu = m.get_mac_metrics()['cpu']
        self.assertEqual(cpu['coreCount'], 8)
        self.assertEqual(cpu['loadPerCore'], 0.25)
        self.assertEqual(cpu['utilization'], 12.5)
        # Preserve the collector protocol; the app normalizes process usage.
        self.assertEqual(cpu['topProcesses'][0]['usage'], 100.0)

    def test_mac_temperatures_populates_cpu_gpu_and_disk(self):
        sample_temps = {'cpu': 48.5, 'gpu': 45.2, 'disk': 37.0}
        df_output = b'''Filesystem 1024-blocks Used Available Capacity Mounted on
/dev/disk3s3s1 1000 100 500 17% /
'''
        with patch.object(m, 'mac_temperatures', return_value=sample_temps), \
                patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m.shutil, 'disk_usage', return_value=SimpleNamespace(total=1024000, used=512000, free=512000)), \
                patch.object(m.subprocess, 'check_output', return_value=df_output), \
                patch.object(m, 'mac_cpu_activity', return_value=(None, [])):
            metrics = m.get_mac_metrics()
        self.assertEqual(metrics['cpu']['temperature'], 48.5)
        self.assertEqual(metrics['gpu']['temperature'], 45.2)
        self.assertEqual(metrics['disk']['disks'][0]['temperature'], 37.0)
        self.assertEqual(metrics['disk']['temperatures'][0]['temperature'], 37.0)
        self.assertEqual(metrics['disk']['temperatures'][0]['model'], 'Apple NVMe SSD')

    def test_mac_temperatures_safe_on_non_darwin(self):
        with patch.object(m.sys, 'platform', 'linux'):
            temps = m.mac_temperatures()
            self.assertEqual(temps, {'cpu': None, 'gpu': None, 'disk': None})

    def test_disks_timeout_returns_safe_shape(self):
        with patch.object(m.subprocess, 'check_output', side_effect=subprocess.TimeoutExpired('df', 3)):
            result = m.get_unix_disks()
        self.assertTrue({'usagePercent', 'totalGB', 'usedGB', 'disks'} <= set(result))
        self.assertEqual(result['disks'], [])

    def test_linux_rapl_energy_delta_and_rollover(self):
        # 1. Delta calculation without rollover
        delta = m.rapl_energy_delta(30_000_000, 10_000_000, 65_532_610_987)
        self.assertEqual(delta, 20_000_000)

        # 2. Counter rollover handling using max_energy_range_uj
        # max_range: 65,532,610,987; prev: 65,530,000,000; curr: 17,389,013
        # Delta = (65,532,610,987 - 65,530,000,000) + 17,389,013 = 2,610,987 + 17,389,013 = 20,000,000
        delta_rollover = m.rapl_energy_delta(17_389_013, 65_530_000_000, 65_532_610_987)
        self.assertEqual(delta_rollover, 20_000_000)

        # Without max_range, rollover should return None
        self.assertIsNone(m.rapl_energy_delta(100, 200, None))

        # 3. Reading sysfs directly
        self.write('sys/class/powercap/intel-rapl:0/energy_uj', '12345678\n')
        self.write('sys/class/powercap/intel-rapl:0/max_energy_range_uj', '65532610987\n')
        rapl = m.read_linux_rapl_energy(str(self.root / 'sys'))
        self.assertEqual(rapl, (12345678, 65532610987))

        # 4. Fallback to sudo -n cat if permission denied
        rapl_path = self.root / 'sys/class/powercap/intel-rapl:0/energy_uj'
        def mock_read_text(self_path):
            if 'energy_uj' in str(self_path):
                raise PermissionError('Permission denied')
            return '65532610987\n'
        with patch.object(Path, 'read_text', mock_read_text), \
             patch.object(m.subprocess, 'check_output', return_value=b'98765432\n'):
            rapl_sudo = m.read_linux_rapl_energy(str(self.root / 'sys'))
            self.assertEqual(rapl_sudo, (98765432, 65532610987))

    def test_nvidia_nvml_power_parsing_and_amd_fallback(self):
        # 1. Single GPU
        with patch.object(m.subprocess, 'check_output', return_value=b'16.36\n'):
            gpu_watts = m.get_gpu_power()
            self.assertEqual(gpu_watts, 16.36)

        # 2. Multi-GPU
        with patch.object(m.subprocess, 'check_output', return_value=b'25.50\n30.25\n'):
            gpu_watts = m.get_gpu_power()
            self.assertEqual(gpu_watts, 55.75)

        # 3. [N/A] output
        with patch.object(m.subprocess, 'check_output', return_value=b'[N/A]\n'):
            gpu_watts = m.get_gpu_power(str(self.root / 'sys'))
            self.assertIsNone(gpu_watts)

        # 4. AMD hwmon fallback when nvidia-smi fails
        self.write('sys/class/drm/card0/device/hwmon/hwmon1/power1_average', '45000000\n')
        with patch.object(m.subprocess, 'check_output', side_effect=FileNotFoundError):
            gpu_watts = m.get_gpu_power(str(self.root / 'sys'))
            self.assertEqual(gpu_watts, 45.0)

    def test_apple_silicon_powermetrics_parsing(self):
        sample_output = """
*** Sampled system activity (Thu Nov  5 09:54:22 2026 +0200) (104.10ms elapsed) ***

CPU Power: 4300 mW
GPU Power: 40 mW
ANE Power: 0 mW
Combined Power (CPU + GPU + ANE): 4340 mW
"""
        parsed = m.parse_macos_powermetrics(sample_output)
        self.assertEqual(parsed['cpuWatts'], 4.3)
        self.assertEqual(parsed['gpuWatts'], 0.04)
        self.assertEqual(parsed['combinedWatts'], 4.34)

        # Missing or unparseable output
        empty = m.parse_macos_powermetrics("")
        self.assertIsNone(empty['cpuWatts'])
        self.assertIsNone(empty['gpuWatts'])
        self.assertIsNone(empty['combinedWatts'])

        # read_macos_powermetrics running subprocess
        with patch.object(m.subprocess, 'check_output', return_value=sample_output.encode()):
            res = m.read_macos_powermetrics()
            self.assertEqual(res['combinedWatts'], 4.34)

    def test_powermetrics_that_sudo_refuses_is_told_apart_from_a_slow_one(self):
        refused = subprocess.CalledProcessError(1, ['sudo'])
        with patch.object(m.subprocess, 'check_output', side_effect=refused):
            self.assertIsNone(m.read_macos_powermetrics())
        with patch.object(m.subprocess, 'check_output', side_effect=FileNotFoundError):
            self.assertIsNone(m.read_macos_powermetrics())
        slow = subprocess.TimeoutExpired(['sudo'], 5)
        with patch.object(m.subprocess, 'check_output', side_effect=slow):
            self.assertEqual(m.read_macos_powermetrics(),
                             {'cpuWatts': None, 'gpuWatts': None, 'combinedWatts': None})

    def test_linux_battery_discharge_parsing(self):
        # 1. power_now (uW -> W)
        self.write('sys/class/power_supply/BAT0/type', 'Battery\n')
        self.write('sys/class/power_supply/BAT0/status', 'Discharging\n')
        self.write('sys/class/power_supply/BAT0/power_now', '15000000\n')
        watts = m.read_linux_battery_power(str(self.root / 'sys'))
        self.assertEqual(watts, 15.0)

        # 2. current_now * voltage_now fallback (uA * uV -> W)
        self.write('sys/class/power_supply/BAT1/type', 'Battery\n')
        self.write('sys/class/power_supply/BAT1/status', 'Discharging\n')
        self.write('sys/class/power_supply/BAT1/current_now', '2000000\n')
        self.write('sys/class/power_supply/BAT1/voltage_now', '11000000\n')
        # Remove BAT0 so BAT1 is evaluated alone
        (self.root / 'sys/class/power_supply/BAT0/power_now').unlink()
        (self.root / 'sys/class/power_supply/BAT0/status').write_text('Not charging\n')
        watts = m.read_linux_battery_power(str(self.root / 'sys'))
        self.assertEqual(watts, 22.0)

        # 3. Charging status returns None
        (self.root / 'sys/class/power_supply/BAT1/status').write_text('Charging\n')
        watts = m.read_linux_battery_power(str(self.root / 'sys'))
        self.assertIsNone(watts)

    def test_power_sampler_sample_and_get_metrics(self):
        # Test PowerSampler directly
        sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
        cpu = {'utilization': 15.0}
        gpu = {'usagePercent': 20.0}

        # Mock RAPL and GPU power
        with patch.object(m, 'read_linux_rapl_energy', side_effect=[(10_000_000, 65_532_610_987), (30_000_000, 65_532_610_987)]), \
             patch.object(m, 'get_gpu_power', return_value=16.2), \
             patch.object(m, 'read_linux_battery_power', return_value=None):
            # First sample initializes baseline
            first = sampler.sample(now=10.0, cpu_info=cpu, gpu_info=gpu)
            # Second sample 1 second later computes delta
            second = sampler.sample(now=11.0, cpu_info=cpu, gpu_info=gpu)

            self.assertEqual(second['cpuWatts'], 20.0)
            self.assertEqual(second['gpuWatts'], 16.2)
            self.assertEqual(second['totalWatts'], 36.2)
            self.assertEqual(second['source'], 'rapl+nvml')
            self.assertEqual(cpu.get('powerWatts'), 20.0)
            self.assertEqual(gpu.get('powerWatts'), 16.2)

        # Test get_metrics includes power structure
        with patch.object(m, 'get_linux_metrics') as mock_linux:
            mock_linux.return_value = {
                'cpu': {'utilization': 10.0, 'powerWatts': 25.0},
                'gpu': {'usagePercent': 5.0, 'powerWatts': 15.0},
                'power': {'totalWatts': 40.0, 'cpuWatts': 25.0, 'gpuWatts': 15.0, 'source': 'rapl+nvml'}
            }
            metrics = m.get_metrics()
            self.assertIn('power', metrics)
            self.assertEqual(metrics['power']['totalWatts'], 40.0)
            self.assertEqual(metrics['cpu']['powerWatts'], 25.0)
            self.assertEqual(metrics['gpu']['powerWatts'], 15.0)

    def test_metrics_history_db_initialization_and_schema(self):
        db_path = self.root / 'nested' / 'metrics-history.db'
        self.assertFalse(db_path.parent.exists())

        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            # Check parent directory was created
            self.assertTrue(db_path.parent.exists())

            # Check WAL mode pragma
            cur = db.conn.cursor()
            cur.execute("PRAGMA journal_mode;")
            journal_mode = cur.fetchone()[0]
            self.assertEqual(journal_mode.lower(), 'wal')

            # Check table creation
            cur.execute("SELECT name FROM sqlite_master WHERE type='table';")
            tables = [row[0] for row in cur.fetchall()]
            self.assertIn('metrics_samples', tables)

            # Check timestamp index creation
            cur.execute("SELECT name FROM sqlite_master WHERE type='index';")
            indices = [row[0] for row in cur.fetchall()]
            self.assertIn('idx_metrics_samples_timestamp', indices)

            # Check columns
            cur.execute("PRAGMA table_info(metrics_samples);")
            columns = {row[1]: row[2].upper() for row in cur.fetchall()}
            expected_columns = {
                'timestamp': 'REAL',
                'cpu_util': 'REAL',
                'cpu_temp': 'REAL',
                'cpu_watts': 'REAL',
                'mem_used_gb': 'REAL',
                'mem_total_gb': 'REAL',
                'gpu_util': 'REAL',
                'gpu_temp': 'REAL',
                'gpu_watts': 'REAL',
                'net_down_kbps': 'REAL',
                'net_up_kbps': 'REAL',
                'system_watts': 'REAL',
                'power_source': 'TEXT',
            }
            for col, col_type in expected_columns.items():
                self.assertIn(col, columns)
                self.assertEqual(columns[col], col_type)
        finally:
            db.close()

        # Check default db path resolution
        with patch.object(m.sys, 'platform', 'linux'), patch.object(Path, 'home', return_value=self.root / 'fakehome'):
            path = m.default_metrics_db_path()
            self.assertEqual(path, self.root / 'fakehome' / '.local/state/msam/metrics-history.db')

        with patch.object(m.sys, 'platform', 'win32'), patch.dict(os.environ, {'LOCALAPPDATA': str(self.root / 'fakeappdata')}):
            path = m.default_metrics_db_path()
            self.assertEqual(path, self.root / 'fakeappdata' / 'msam/metrics-history.db')

    def test_metrics_history_db_record_sample(self):
        db_path = self.root / 'test_record.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            ts = 1762330000.5
            db.record_sample(
                timestamp=ts,
                cpu_util=14.5,
                cpu_temp=48.0,
                cpu_watts=42.5,
                mem_used_gb=15.2,
                mem_total_gb=32.0,
                gpu_util=18.0,
                gpu_temp=52.0,
                gpu_watts=16.2,
                net_down_kbps=145.5,
                net_up_kbps=25.0,
                system_watts=58.7,
                power_source='rapl+nvml'
            )

            cur = db.conn.cursor()
            cur.execute("SELECT * FROM metrics_samples WHERE timestamp = ?", (ts,))
            row = cur.fetchone()
            self.assertIsNotNone(row)
            self.assertEqual(row[0], ts)
            self.assertEqual(row[1], 14.5)
            self.assertEqual(row[2], 48.0)
            self.assertEqual(row[3], 42.5)
            self.assertEqual(row[4], 15.2)
            self.assertEqual(row[5], 32.0)
            self.assertEqual(row[6], 18.0)
            self.assertEqual(row[7], 52.0)
            self.assertEqual(row[8], 16.2)
            self.assertEqual(row[9], 145.5)
            self.assertEqual(row[10], 25.0)
            self.assertEqual(row[11], 58.7)
            self.assertEqual(row[12], 'rapl+nvml')

            # Test record_sample_from_metrics
            metrics_payload = {
                'cpu': {'utilization': 25.0, 'temperature': 55.0, 'powerWatts': 30.0},
                'memory': {'used': 10.5, 'total': 16.0},
                'gpu': {'usagePercent': 40.0, 'temperature': 60.0, 'powerWatts': 50.0},
                'network': {'downloadSpeed': 204800.0, 'uploadSpeed': 51200.0},  # Bytes/s -> KB/s (/1024)
                'power': {'totalWatts': 80.0, 'source': 'powermetrics'}
            }
            ts2 = ts + 5.0
            db.record_sample_from_metrics(metrics_payload, timestamp=ts2)
            cur.execute("SELECT net_down_kbps, net_up_kbps, system_watts, power_source FROM metrics_samples WHERE timestamp = ?", (ts2,))
            r2 = cur.fetchone()
            self.assertEqual(r2[0], 200.0)  # 204800 / 1024
            self.assertEqual(r2[1], 50.0)   # 51200 / 1024
            self.assertEqual(r2[2], 80.0)
            self.assertEqual(r2[3], 'powermetrics')

            # Test NULL values handling
            ts3 = ts + 10.0
            db.record_sample(
                timestamp=ts3,
                cpu_util=None,
                cpu_temp=None,
                cpu_watts=None,
                mem_used_gb=None,
                mem_total_gb=None,
                gpu_util=None,
                gpu_temp=None,
                gpu_watts=None,
                net_down_kbps=None,
                net_up_kbps=None,
                system_watts=None,
                power_source=None
            )
            cur.execute("SELECT cpu_util, power_source FROM metrics_samples WHERE timestamp = ?", (ts3,))
            r3 = cur.fetchone()
            self.assertIsNone(r3[0])
            self.assertIsNone(r3[1])
        finally:
            db.close()

    def test_metrics_history_db_prune_older_than(self):
        db_path = self.root / 'test_prune.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            now = 1762330000.0
            day = 86400.0
            timestamps = [
                now - (40 * day),  # > 30 days old: prune
                now - (31 * day),  # > 30 days old: prune
                now - (30 * day) - 10,  # > 30 days old: prune
                now - (29 * day),  # < 30 days old: keep
                now - (5 * day),   # keep
                now,               # keep
            ]
            for t in timestamps:
                db.record_sample(
                    timestamp=t,
                    cpu_util=10.0, cpu_temp=40.0, cpu_watts=20.0,
                    mem_used_gb=8.0, mem_total_gb=16.0,
                    gpu_util=5.0, gpu_temp=35.0, gpu_watts=10.0,
                    net_down_kbps=100.0, net_up_kbps=10.0,
                    system_watts=30.0, power_source='rapl'
                )

            pruned = db.prune_older_than(days=30, now=now)
            self.assertEqual(pruned, 3)

            cur = db.conn.cursor()
            cur.execute("SELECT timestamp FROM metrics_samples ORDER BY timestamp ASC")
            remaining = [r[0] for r in cur.fetchall()]
            self.assertEqual(len(remaining), 3)
            self.assertEqual(remaining, [now - (29 * day), now - (5 * day), now])
        finally:
            db.close()

    def test_sample_loop_integration_and_periodic_pruning(self):
        db_path = self.root / 'test_loop.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))

        samples_collected = []
        now_val = [1000.0]

        def fake_now():
            return now_val[0]

        def fake_sleep(sec):
            now_val[0] += sec

        # Plant an old sample to verify startup pruning runs
        db.record_sample(
            timestamp=1000.0 - (35 * 86400),
            cpu_util=5.0, cpu_temp=30.0, cpu_watts=10.0,
            mem_used_gb=4.0, mem_total_gb=16.0,
            gpu_util=0.0, gpu_temp=30.0, gpu_watts=0.0,
            net_down_kbps=0.0, net_up_kbps=0.0,
            system_watts=10.0, power_source='battery'
        )

        sample_metric_payload = {
            'cpu': {'utilization': 15.0, 'temperature': 45.0, 'powerWatts': 25.0},
            'memory': {'used': 8.0, 'total': 16.0},
            'gpu': {'usagePercent': 10.0, 'temperature': 40.0, 'powerWatts': 15.0},
            'network': {'downloadSpeed': 10240.0, 'uploadSpeed': 5120.0},
            'power': {'totalWatts': 40.0, 'source': 'rapl+nvml'}
        }

        with patch.object(m, 'get_metrics', return_value=sample_metric_payload):
            # Run 3 iterations
            m._sample_loop(
                interval=2,
                db=db,
                max_iterations=3,
                on_sample=lambda s: samples_collected.append(s),
                now_func=fake_now,
                sleep_func=fake_sleep
            )

        self.assertEqual(len(samples_collected), 3)

        # Check that the 35-day-old sample was pruned on startup
        cur = db.conn.cursor()
        cur.execute("SELECT timestamp FROM metrics_samples ORDER BY timestamp ASC")
        rows = [r[0] for r in cur.fetchall()]
        self.assertEqual(len(rows), 3)

        # Test periodic pruning when 1 hour elapses
        with patch.object(db, 'prune_older_than', wraps=db.prune_older_than) as mock_prune, \
             patch.object(m, 'get_metrics', return_value=sample_metric_payload):
            # Startup prune occurs once
            # Advance time by 3700 seconds (> 1 hour)
            now_val[0] = 5000.0
            m._sample_loop(
                interval=2,
                db=db,
                max_iterations=1,
                on_sample=lambda s: None,
                now_func=fake_now,
                sleep_func=fake_sleep
            )
            # prune_older_than should have been called on startup and hourly
            self.assertTrue(mock_prune.called)

        # Clean exception handling: if DB write fails, loop continues without crashing
        with patch.object(db, 'record_sample_from_metrics', side_effect=Exception("Disk full")):
            samples_collected.clear()
            with patch.object(m, 'get_metrics', return_value=sample_metric_payload):
                m._sample_loop(
                    interval=1,
                    db=db,
                    max_iterations=2,
                    on_sample=lambda s: samples_collected.append(s),
                    now_func=fake_now,
                    sleep_func=fake_sleep
                )
            self.assertEqual(len(samples_collected), 2)

        db.close()

    def test_parse_period(self):
        now = 1762330000.0
        # 1 hour = 3600s
        start, end = m.parse_period("1h", now=now)
        self.assertEqual(end, now)
        self.assertEqual(start, now - 3600.0)

        # 24 hours = 86400s
        start, end = m.parse_period("24h", now=now)
        self.assertEqual(end, now)
        self.assertEqual(start, now - 86400.0)

        # 7 days = 7 * 86400s
        start, end = m.parse_period("7d", now=now)
        self.assertEqual(end, now)
        self.assertEqual(start, now - (7 * 86400.0))

        # 30 days = 30 * 86400s
        start, end = m.parse_period("30d", now=now)
        self.assertEqual(end, now)
        self.assertEqual(start, now - (30 * 86400.0))

        # Invalid formats
        for invalid in ["", "xyz", "24x", "-1h", "100"]:
            with self.assertRaises(ValueError):
                m.parse_period(invalid, now=now)

    def test_metrics_history_db_get_report_data_aggregations(self):
        db_path = self.root / 'test_report_agg.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            t0 = 10000.0
            # 3 samples over 1 hour (3600s): t=0, t=1800, t=3600
            db.record_sample(
                timestamp=t0,
                cpu_util=20.0, cpu_temp=40.0, cpu_watts=30.0,
                mem_used_gb=8.0, mem_total_gb=16.0,
                gpu_util=10.0, gpu_temp=50.0, gpu_watts=20.0,
                net_down_kbps=100.0, net_up_kbps=20.0,
                system_watts=50.0, power_source='rapl+nvml'
            )
            db.record_sample(
                timestamp=t0 + 1800.0,
                cpu_util=40.0, cpu_temp=50.0, cpu_watts=50.0,
                mem_used_gb=10.0, mem_total_gb=16.0,
                gpu_util=30.0, gpu_temp=60.0, gpu_watts=40.0,
                net_down_kbps=300.0, net_up_kbps=60.0,
                system_watts=90.0, power_source='rapl+nvml'
            )
            db.record_sample(
                timestamp=t0 + 3600.0,
                cpu_util=60.0, cpu_temp=60.0, cpu_watts=70.0,
                mem_used_gb=12.0, mem_total_gb=16.0,
                gpu_util=50.0, gpu_temp=70.0, gpu_watts=60.0,
                net_down_kbps=500.0, net_up_kbps=100.0,
                system_watts=130.0, power_source='rapl+nvml'
            )

            data = db.get_report_data(t0, t0 + 3600.0, cost_per_kwh=0.20)

            # Period
            self.assertEqual(data['period']['sample_count'], 3)
            self.assertEqual(data['period']['start_time'], t0)
            self.assertEqual(data['period']['end_time'], t0 + 3600.0)

            # CPU: avg 40, min 20, max 60, avg_temp 50, avg_watts 50, max_watts 70
            self.assertAlmostEqual(data['cpu']['avg_util'], 40.0, places=1)
            self.assertAlmostEqual(data['cpu']['min_util'], 20.0, places=1)
            self.assertAlmostEqual(data['cpu']['max_util'], 60.0, places=1)
            self.assertAlmostEqual(data['cpu']['avg_temp'], 50.0, places=1)
            self.assertAlmostEqual(data['cpu']['max_temp'], 60.0, places=1)
            self.assertAlmostEqual(data['cpu']['avg_watts'], 50.0, places=1)
            self.assertAlmostEqual(data['cpu']['max_watts'], 70.0, places=1)

            # Memory: avg 10.0, max 12.0, total 16.0
            self.assertAlmostEqual(data['memory']['avg_used_gb'], 10.0, places=1)
            self.assertAlmostEqual(data['memory']['max_used_gb'], 12.0, places=1)
            self.assertAlmostEqual(data['memory']['total_gb'], 16.0, places=1)

            # GPU: avg 30, min 10, max 50, avg_temp 60, avg_watts 40, max_watts 60
            self.assertAlmostEqual(data['gpu']['avg_util'], 30.0, places=1)
            self.assertAlmostEqual(data['gpu']['min_util'], 10.0, places=1)
            self.assertAlmostEqual(data['gpu']['max_util'], 50.0, places=1)
            self.assertAlmostEqual(data['gpu']['avg_temp'], 60.0, places=1)
            self.assertAlmostEqual(data['gpu']['avg_watts'], 40.0, places=1)
            self.assertAlmostEqual(data['gpu']['max_watts'], 60.0, places=1)

            # Network: peak_down 500, peak_up 100, avg_down 300, avg_up 60
            self.assertAlmostEqual(data['network']['peak_down_kbps'], 500.0, places=1)
            self.assertAlmostEqual(data['network']['peak_up_kbps'], 100.0, places=1)
            self.assertAlmostEqual(data['network']['avg_down_kbps'], 300.0, places=1)
            self.assertAlmostEqual(data['network']['avg_up_kbps'], 60.0, places=1)
            # Volume:
            # interval 1: (100+300)/2 * 1800 = 360000 KB
            # interval 2: (300+500)/2 * 1800 = 720000 KB -> total 1080000 KB = 1054.69 MB
            self.assertAlmostEqual(data['network']['total_download_mb'], 1080000.0 / 1024.0, places=1)
            # up: (20+60)/2 * 1800 + (60+100)/2 * 1800 = 72000 + 144000 = 216000 KB = 210.94 MB
            self.assertAlmostEqual(data['network']['total_upload_mb'], 216000.0 / 1024.0, places=1)

            # Power: avg 90.0, min 50.0, max 130.0
            self.assertAlmostEqual(data['power']['avg_watts'], 90.0, places=1)
            self.assertAlmostEqual(data['power']['min_watts'], 50.0, places=1)
            self.assertAlmostEqual(data['power']['max_watts'], 130.0, places=1)

            # Energy kWh:
            # interval 1: (50 + 90)/2 * 0.5h / 1000 = 0.035 kWh
            # interval 2: (90 + 130)/2 * 0.5h / 1000 = 0.055 kWh
            # Total = 0.090 kWh
            self.assertAlmostEqual(data['power']['total_kwh'], 0.09, places=4)
            # Cost: 0.09 kWh * $0.20/kWh = $0.018
            self.assertAlmostEqual(data['power']['cost'], 0.018, places=4)
            self.assertEqual(data['power']['cost_per_kwh'], 0.20)
        finally:
            db.close()

    def test_generate_metrics_report_formats(self):
        db_path = self.root / 'test_report_formats.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            t0 = 1000.0
            db.record_sample(
                timestamp=t0,
                cpu_util=25.0, cpu_temp=45.0, cpu_watts=35.0,
                mem_used_gb=8.0, mem_total_gb=16.0,
                gpu_util=15.0, gpu_temp=55.0, gpu_watts=25.0,
                net_down_kbps=150.0, net_up_kbps=50.0,
                system_watts=60.0, power_source='rapl+nvml'
            )
            db.record_sample(
                timestamp=t0 + 3600.0,
                cpu_util=35.0, cpu_temp=55.0, cpu_watts=45.0,
                mem_used_gb=10.0, mem_total_gb=16.0,
                gpu_util=25.0, gpu_temp=65.0, gpu_watts=35.0,
                net_down_kbps=250.0, net_up_kbps=70.0,
                system_watts=80.0, power_source='rapl+nvml'
            )

            # JSON format returns dict
            json_report = m.generate_metrics_report(db, start_time=t0, end_time=t0 + 3600.0, format="json", cost_per_kwh=0.15)
            self.assertIsInstance(json_report, dict)
            self.assertIn('cpu', json_report)
            self.assertIn('power', json_report)
            self.assertEqual(json_report['period']['sample_count'], 2)
            self.assertAlmostEqual(json_report['power']['total_kwh'], 0.07, places=3)
            self.assertAlmostEqual(json_report['power']['cost'], 0.07 * 0.15, places=4)

            # Table format returns ASCII string
            table_report = m.generate_metrics_report(db, start_time=t0, end_time=t0 + 3600.0, format="table", cost_per_kwh=0.15)
            self.assertIsInstance(table_report, str)
            self.assertIn("MSAM METRICS REPORT", table_report)
            self.assertIn("CPU:", table_report)
            self.assertIn("Power & Energy:", table_report)
            self.assertIn("0.0700 kWh", table_report)

            # CSV format returns CSV string
            csv_report = m.generate_metrics_report(db, start_time=t0, end_time=t0 + 3600.0, format="csv", cost_per_kwh=0.15)
            self.assertIsInstance(csv_report, str)
            self.assertIn("category,metric,value", csv_report)
            self.assertIn("power,total_kwh,0.07", csv_report)
            self.assertIn("cpu,avg_util", csv_report)
        finally:
            db.close()

    def test_generate_metrics_report_empty_db(self):
        db_path = self.root / 'test_report_empty.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            # Query time range with no samples
            json_report = m.generate_metrics_report(db, start_time=100.0, end_time=200.0, format="json", cost_per_kwh=0.15)
            self.assertIsInstance(json_report, dict)
            self.assertEqual(json_report['period']['sample_count'], 0)
            self.assertEqual(json_report['power']['total_kwh'], 0.0)
            self.assertEqual(json_report['power']['cost'], 0.0)
            self.assertIsNone(json_report['cpu']['avg_util'])

            table_report = m.generate_metrics_report(db, start_time=100.0, end_time=200.0, format="table")
            self.assertIn("(0 samples)", table_report)

            csv_report = m.generate_metrics_report(db, start_time=100.0, end_time=200.0, format="csv")
            self.assertIn("category,metric,value", csv_report)
            self.assertIn("period,sample_count,0", csv_report)
        finally:
            db.close()

    def test_report_cli_parsing_and_execution(self):
        db_path = self.root / 'test_report_cli.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            now = time.time()
            db.record_sample(
                timestamp=now - 60,
                cpu_util=20.0, cpu_temp=40.0, cpu_watts=30.0,
                mem_used_gb=8.0, mem_total_gb=16.0,
                gpu_util=10.0, gpu_temp=50.0, gpu_watts=20.0,
                net_down_kbps=100.0, net_up_kbps=20.0,
                system_watts=50.0, power_source='rapl+nvml'
            )
            db.record_sample(
                timestamp=now,
                cpu_util=40.0, cpu_temp=50.0, cpu_watts=50.0,
                mem_used_gb=10.0, mem_total_gb=16.0,
                gpu_util=30.0, gpu_temp=60.0, gpu_watts=40.0,
                net_down_kbps=300.0, net_up_kbps=60.0,
                system_watts=90.0, power_source='rapl+nvml'
            )
        finally:
            db.close()

        # Run CLI report with --format json
        cmd = [sys.executable, str(PATH), "report", "--db", str(db_path), "--period", "1h", "--format", "json", "--cost-per-kwh", "0.20"]
        res = subprocess.run(cmd, capture_output=True, text=True, check=True)
        out = json.loads(res.stdout)
        self.assertEqual(out['period']['sample_count'], 2)
        self.assertAlmostEqual(out['power']['cost_per_kwh'], 0.20)

        # Run CLI report with --format table
        cmd_table = [sys.executable, str(PATH), "report", "--db", str(db_path), "--period", "1h", "--format", "table"]
        res_table = subprocess.run(cmd_table, capture_output=True, text=True, check=True)
        self.assertIn("MSAM METRICS REPORT", res_table.stdout)

        # Run CLI report with --format csv
        cmd_csv = [sys.executable, str(PATH), "report", "--db", str(db_path), "--period", "1h", "--format", "csv"]
        res_csv = subprocess.run(cmd_csv, capture_output=True, text=True, check=True)
        self.assertIn("category,metric,value", res_csv.stdout)

    def test_calculate_recommended_psu(self):
        # When both are None, returns None
        self.assertIsNone(m.calculate_recommended_psu(None, None))

        # CPU only: raw = (65 + 0 + 80) * 1.4 = 203.0 -> tier 250
        self.assertEqual(m.calculate_recommended_psu(65.0, None), 250.0)

        # GPU only: raw = (0 + 200 + 80) * 1.4 = 392.0 -> tier 450
        self.assertEqual(m.calculate_recommended_psu(None, 200.0), 450.0)

        # Typical gaming rig: 7700X (105W) + 4070 Ti (285W)
        # raw = (105 + 285 + 80) * 1.4 = 470 * 1.4 = 658.0 -> tier 700
        self.assertEqual(m.calculate_recommended_psu(105.0, 285.0), 700.0)

        # High-end: 9950X (170W) + 4090 (450W)
        # raw = (170 + 450 + 80) * 1.4 = 700 * 1.4 = 980.0 -> tier 1000
        self.assertEqual(m.calculate_recommended_psu(170.0, 450.0), 1000.0)

        # Edge case: raw > 2000 rounds up to next 100W
        # raw = (300 + 1200 + 80) * 1.4 = 1580 * 1.4 = 2212.0 -> 2300.0
        self.assertEqual(m.calculate_recommended_psu(300.0, 1200.0), 2300.0)

        # Tier boundary test: exactly 500W standard tier
        # ((x + 80) * 1.4) = 500 => x = 500 / 1.4 - 80 ~ 277.142857
        cpu_val = round(500.0 / 1.4 - 80.0, 4)
        self.assertEqual(m.calculate_recommended_psu(cpu_val, 0.0), 500.0)

    def test_get_cpu_tdp_rapl_and_model_fallbacks(self):
        # 1. RAPL constraint_0_power_limit_uw PL1 detection
        rapl_cap = self.write(
            'sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw',
            '125000000\n'
        )
        self.assertEqual(m.get_cpu_tdp(sys_root=str(self.root / 'sys')), 125.0)

        # 2. RAPL zero or out-of-range (>1_000_000_000) falls back to cpuinfo
        rapl_cap.write_text('0\n')
        self.write('proc/cpuinfo', 'model name : AMD Ryzen 9 9950X 16-Core Processor\n')
        self.assertEqual(
            m.get_cpu_tdp(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc')),
            170.0
        )

        # 3. Model name matching on Linux
        models = [
            ('AMD Ryzen 9 9950X3D 16-Core Processor', 170.0),
            ('AMD Ryzen 9 9950X3D2 16-Core Processor', 200.0),
            ('AMD Ryzen 9 9950X 16-Core Processor', 170.0),
            ('AMD Ryzen 9 7900X 12-Core Processor', 170.0),
            ('AMD Ryzen 9 9900X 12-Core Processor', 120.0),
            ('AMD Ryzen 7 7800X3D 8-Core Processor', 120.0),
            ('AMD Ryzen 7 9800X3D 8-Core Processor', 120.0),
            ('AMD Ryzen 7 7700X 8-Core Processor', 105.0),
            ('AMD Ryzen 9 5950X 16-Core Processor', 105.0),
            ('AMD Ryzen 9 5900X 12-Core Processor', 105.0),
            ('AMD Ryzen 7 5800X 8-Core Processor', 105.0),
            ('13th Gen Intel(R) Core(TM) i9-13900K', 125.0),
            ('Intel(R) Core(TM) i7-14700K', 125.0),
            ('Intel(R) Core(TM) i5-12600K', 125.0),
        ]
        for name, expected in models:
            self.write('proc/cpuinfo', f'model name : {name}\n')
            self.assertEqual(
                m.get_cpu_tdp(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc')),
                expected
            )

        # 4. Unknown x86 falls back to 65.0
        self.write('proc/cpuinfo', 'model name : Generic x86 Processor\n')
        with patch.object(m.platform, 'machine', return_value='x86_64'):
            self.assertEqual(
                m.get_cpu_tdp(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc')),
                65.0
            )

        # 5. Unknown ARM falls back to 30.0
        self.write('proc/cpuinfo', 'model name : Cortex-A72\n')
        with patch.object(m.platform, 'machine', return_value='aarch64'):
            self.assertEqual(
                m.get_cpu_tdp(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc')),
                30.0
            )

    def test_get_cpu_tdp_macos_brand_string(self):
        apple_chips = [
            ('Apple M2 Ultra', 120.0),
            ('Apple M3 Max', 75.0),
            ('Apple M2 Pro', 45.0),
            ('Apple M1 Pro', 30.0),
            ('Apple M2', 30.0),
        ]
        with patch.object(m.sys, 'platform', 'darwin'):
            for brand, expected in apple_chips:
                with patch.object(m.subprocess, 'check_output', return_value=f'{brand}\n'.encode('utf-8')):
                    self.assertEqual(m.get_cpu_tdp(sys_root=str(self.root / 'sys')), expected)

    def test_get_gpu_tdp_nvidia_smi_drm_and_fallback(self):
        # 1. nvidia-smi power.limit query
        with patch.object(m.subprocess, 'check_output', return_value=b'320.00, 320.00\n'):
            self.assertEqual(m.get_gpu_tdp(sys_root=str(self.root / 'sys')), 320.0)

        # 2. nvidia-smi with [N/A] on first column, valid on second
        with patch.object(m.subprocess, 'check_output', return_value=b'[N/A], 285.00\n'):
            self.assertEqual(m.get_gpu_tdp(sys_root=str(self.root / 'sys')), 285.0)

        # 3. DRM hwmon fallback when nvidia-smi fails
        self.write('sys/class/drm/card0/device/hwmon/hwmon1/power1_cap', '250000000\n')
        with patch.object(m.subprocess, 'check_output', side_effect=FileNotFoundError):
            self.assertEqual(m.get_gpu_tdp(sys_root=str(self.root / 'sys')), 250.0)

        # 4. Model name fallback when no power1_cap
        (self.root / 'sys/class/drm/card0/device/hwmon/hwmon1/power1_cap').unlink()
        gpu_models = [
            ('NVIDIA GeForce RTX 5090', 575.0),
            ('NVIDIA GeForce RTX 5080', 360.0),
            ('NVIDIA GeForce RTX 5070 Ti', 300.0),
            ('NVIDIA GeForce RTX 5070', 250.0),
            ('NVIDIA GeForce RTX 4090', 450.0),
            ('NVIDIA GeForce RTX 4080', 320.0),
            ('NVIDIA GeForce RTX 4070 Ti', 285.0),
            ('NVIDIA GeForce RTX 4070', 200.0),
            ('NVIDIA GeForce RTX 4060', 115.0),
            ('NVIDIA GeForce RTX 3090', 350.0),
            ('NVIDIA GeForce RTX 3080', 320.0),
            ('NVIDIA GeForce RTX 3070', 220.0),
            ('NVIDIA GeForce RTX 3060', 170.0),
        ]
        for name, expected in gpu_models:
            with patch.object(m.subprocess, 'check_output', side_effect=[
                subprocess.CalledProcessError(1, 'nvidia-smi'),  # power.limit fails
                f'{name}\n'.encode('utf-8')                     # name query succeeds
            ]):
                self.assertEqual(m.get_gpu_tdp(sys_root=str(self.root / 'sys')), expected)

    def test_power_sampler_includes_tdp_and_psu_ceiling(self):
        with patch.object(m, 'get_cpu_tdp', return_value=105.0), \
             patch.object(m, 'get_gpu_tdp', return_value=285.0):
            sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
            self.assertEqual(sampler.cpu_tdp, 105.0)
            self.assertEqual(sampler.gpu_tdp, 285.0)
            self.assertEqual(sampler.psu_ceiling, 700.0)

            sample = sampler.sample(now=10.0)
            self.assertEqual(sample['cpuTdpWatts'], 105.0)
            self.assertEqual(sample['gpuTdpWatts'], 285.0)
            self.assertEqual(sample['psuCeilingWatts'], 700.0)

    def test_power_sampler_estimates_cpu_power_when_rapl_missing(self):
        with patch.object(m, 'get_cpu_tdp', return_value=100.0), \
             patch.object(m, 'get_gpu_tdp', return_value=None), \
             patch.object(m, 'read_linux_battery_power', return_value=None), \
             patch.object(m, 'read_linux_rapl_energy', return_value=None), \
             patch.object(m, 'get_gpu_power', return_value=None):
            sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
            cpu_info = {'utilization': 50.0}
            sample = sampler.sample(now=10.0, cpu_info=cpu_info)

            # 100 * 0.10 + 100 * 0.90 * (50/100) = 10 + 45 = 55.0 W
            self.assertEqual(sample['cpuWatts'], 55.0)
            self.assertEqual(sample['totalWatts'], 55.0)
            self.assertEqual(sample['source'], 'est')
            self.assertEqual(cpu_info['powerWatts'], 55.0)

        # With GPU watts present: source should be nvml+est
        with patch.object(m, 'get_cpu_tdp', return_value=120.0), \
             patch.object(m, 'get_gpu_tdp', return_value=300.0), \
             patch.object(m, 'read_linux_battery_power', return_value=None), \
             patch.object(m, 'read_linux_rapl_energy', return_value=None), \
             patch.object(m, 'get_gpu_power', return_value=40.0):
            sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
            cpu_info = {'utilization': 25.0}
            gpu_info = {}
            sample = sampler.sample(now=10.0, cpu_info=cpu_info, gpu_info=gpu_info)

            # 120 * 0.10 + 120 * 0.90 * 0.25 = 12 + 27 = 39.0 W; total = 39 + 40 = 79.0 W
            self.assertEqual(sample['cpuWatts'], 39.0)
            self.assertEqual(sample['gpuWatts'], 40.0)
            self.assertEqual(sample['totalWatts'], 79.0)
            self.assertEqual(sample['source'], 'nvml+est')
            self.assertEqual(cpu_info['powerWatts'], 39.0)
            self.assertEqual(gpu_info['powerWatts'], 40.0)

        # Floor of 3.0W when utilization is 0 on low TDP
        with patch.object(m, 'get_cpu_tdp', return_value=10.0), \
             patch.object(m, 'get_gpu_tdp', return_value=None), \
             patch.object(m, 'read_linux_battery_power', return_value=None), \
             patch.object(m, 'read_linux_rapl_energy', return_value=None), \
             patch.object(m, 'get_gpu_power', return_value=None):
            sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
            cpu_info = {'utilization': 0.0}
            sample = sampler.sample(now=10.0, cpu_info=cpu_info)
            # max(3.0, 1.0) = 3.0
            self.assertEqual(sample['cpuWatts'], 3.0)
            self.assertEqual(sample['totalWatts'], 3.0)
            self.assertEqual(sample['source'], 'est')

    def test_get_cpu_tdp_9950x3d(self):
        # 1. Direct model string lookup
        self.assertEqual(m.get_cpu_tdp("AMD Ryzen 9 9950X3D2 16-Core Processor"), 200.0)
        self.assertEqual(m.get_cpu_tdp("AMD Ryzen 9 9950X3D"), 170.0)
        self.assertEqual(m.get_cpu_tdp("AMD Ryzen 9 9950X"), 170.0)

        # 2. Linux proc/cpuinfo model name lookup
        self.write('proc/cpuinfo', 'model name : AMD Ryzen 9 9950X3D2 16-Core Processor\n')
        self.assertEqual(
            m.get_cpu_tdp(sys_root=str(self.root / 'sys'), proc_root=str(self.root / 'proc')),
            200.0
        )

    def test_dgx_spark_cpu_and_gpu_tdp(self):
        # 1. DGX Spark CPU model string lookup
        self.assertEqual(m.get_cpu_tdp("NVIDIA_DGX_Spark"), 140.0)
        self.assertEqual(m.get_cpu_tdp("DGX Spark"), 140.0)

        # 2. DMI product_name lookup
        self.write('sys/class/dmi/id/product_name', 'NVIDIA_DGX_Spark\n')
        self.assertEqual(
            m.get_cpu_tdp(sys_root=str(self.root / 'sys')),
            140.0
        )

        # 3. GB10 GPU TDP lookup
        self.assertEqual(m.match_gpu_tdp_model("NVIDIA GB10"), 140.0)

        # 4. Recommended PSU calculation for DGX Spark (140W CPU + 140W GPU + 80W) * 1.4 = 504W -> 550W tier
        self.assertEqual(m.calculate_recommended_psu(140.0, 140.0), 550.0)

    def test_get_report_data_samples_time_series(self):
        db_path = self.root / 'test_report_samples.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            t0 = 1700000000.0
            db.record_sample(
                timestamp=t0,
                cpu_util=25.5, cpu_temp=45.2, cpu_watts=35.0,
                mem_used_gb=8.5, mem_total_gb=32.0,
                gpu_util=15.0, gpu_temp=55.0, gpu_watts=25.0,
                net_down_kbps=150.0, net_up_kbps=50.0,
                system_watts=75.0, power_source='rapl+nvml'
            )
            db.record_sample(
                timestamp=t0 + 60.0,
                cpu_util=35.0, cpu_temp=50.0, cpu_watts=45.0,
                mem_used_gb=9.0, mem_total_gb=32.0,
                gpu_util=20.0, gpu_temp=60.0, gpu_watts=30.0,
                net_down_kbps=200.0, net_up_kbps=60.0,
                system_watts=85.0, power_source='rapl+nvml'
            )

            data = db.get_report_data(t0, t0 + 60.0)

            # Check period ISO fields
            self.assertIn('start_iso', data['period'])
            self.assertIn('end_iso', data['period'])
            self.assertEqual(data['period']['sample_count'], 2)

            # Check samples list
            self.assertIn('samples', data)
            samples = data['samples']
            self.assertEqual(len(samples), 2)

            s0 = samples[0]
            self.assertEqual(s0['timestamp'], t0)
            self.assertIn('T', s0['time'])  # ISO 8601 string
            self.assertEqual(s0['cpu_util_pct'], 25.5)
            self.assertEqual(s0['cpu_temp_c'], 45.2)
            self.assertEqual(s0['cpu_watts'], 35.0)
            self.assertEqual(s0['mem_used_gb'], 8.5)
            self.assertEqual(s0['mem_total_gb'], 32.0)
            self.assertEqual(s0['gpu_util_pct'], 15.0)
            self.assertEqual(s0['gpu_temp_c'], 55.0)
            self.assertEqual(s0['gpu_watts'], 25.0)
            self.assertEqual(s0['net_down_kbps'], 150.0)
            self.assertEqual(s0['net_up_kbps'], 50.0)
            self.assertEqual(s0['system_watts'], 75.0)

            s1 = samples[1]
            self.assertEqual(s1['timestamp'], t0 + 60.0)
            self.assertEqual(s1['cpu_util_pct'], 35.0)
            self.assertEqual(s1['system_watts'], 85.0)
        finally:
            db.close()

    def test_get_report_data_samples_downsampling(self):
        db_path = self.root / 'test_report_downsample.db'
        db = m.MetricsHistoryDB(db_path=str(db_path))
        try:
            t0 = 1700000000.0
            count = 2000
            for i in range(count):
                db.record_sample(
                    timestamp=t0 + i,
                    cpu_util=float(i % 100), cpu_temp=40.0, cpu_watts=50.0,
                    mem_used_gb=16.0, mem_total_gb=64.0,
                    gpu_util=10.0, gpu_temp=50.0, gpu_watts=20.0,
                    net_down_kbps=100.0, net_up_kbps=20.0,
                    system_watts=80.0, power_source='rapl+nvml'
                )

            data = db.get_report_data(t0, t0 + count - 1)

            self.assertEqual(data['period']['sample_count'], count)
            samples = data['samples']
            # Must downsample to <= 1500 points
            self.assertLessEqual(len(samples), 1500)
            self.assertGreaterEqual(len(samples), 500)
            # Boundary endpoints must be preserved
            self.assertEqual(samples[0]['timestamp'], t0)
            self.assertEqual(samples[-1]['timestamp'], t0 + count - 1)
        finally:
            db.close()

    def test_render_monitor_frame_gauges_and_psu(self):
        metrics = {
            'cpu': {'utilization': 40.0, 'temperature': 52.3, 'powerWatts': 45.0},
            'gpu': {'usagePercent': 60.0, 'temperature': 65.0, 'powerWatts': 120.0, 'modelName': 'RTX 4090'},
            'memory': {'usedGB': 16.0, 'totalGB': 64.0, 'usagePercent': 25.0},
            'power': {'totalWatts': 165.0, 'psuCeilingWatts': 750.0, 'source': 'rapl+nvml'},
            'network': {'downloadSpeed': 153600.0, 'uploadSpeed': 51200.0}
        }
        frame = m.render_monitor_frame(metrics, agents_data=[], term_width=80)
        self.assertIn("MSAM MONITOR", frame)
        self.assertIn("rapl+nvml", frame)

        # CPU gauge with progress bar [████░░░░░░], watts, temp
        self.assertIn("CPU:", frame)
        self.assertIn("[████░░░░░░]", frame)
        self.assertIn("40.0%", frame)
        self.assertIn("45.0 W", frame)
        self.assertIn("52.3 °C", frame)

        # GPU gauge
        self.assertIn("GPU:", frame)
        self.assertIn("[██████░░░░]", frame)
        self.assertIn("60.0%", frame)
        self.assertIn("120.0 W", frame)
        self.assertIn("65.0 °C", frame)

        # Memory gauge
        self.assertIn("Memory:", frame)
        self.assertIn("16.0 / 64.0 GB", frame)
        self.assertIn("[██░░░░░░░░]", frame)

        # Power & PSU ceiling
        self.assertIn("Power:", frame)
        self.assertIn("165.0 W / 750 W", frame)
        self.assertIn("22.0%", frame)

        # Network live speeds
        self.assertIn("Network:", frame)
        self.assertIn("150.0 KB/s", frame)
        self.assertIn("50.0 KB/s", frame)

    def test_render_monitor_frame_no_gpu(self):
        metrics = {
            'cpu': {'utilization': 10.0, 'temperature': 40.0, 'powerWatts': 20.0},
            'gpu': {'usagePercent': None, 'modelName': ''},
            'memory': {'usedGB': 8.0, 'totalGB': 32.0, 'usagePercent': 25.0},
            'power': {'totalWatts': 50.0, 'psuCeilingWatts': None, 'cpuTdpWatts': 65.0, 'gpuTdpWatts': 0.0},
            'network': {'downloadSpeed': 0.0, 'uploadSpeed': 0.0}
        }
        frame = m.render_monitor_frame(metrics, agents_data=[])
        self.assertIn("GPU:", frame)
        self.assertIn("N/A", frame)
        # Power calculation vs calculated PSU ceiling from CPU TDP (65W + 80W) * 1.4 = 203W -> 250W
        self.assertIn("250 W", frame)

    def test_render_monitor_frame_agents_fleet(self):
        metrics = {
            'cpu': {'utilization': 20.0},
            'gpu': {},
            'memory': {'usedGB': 10.0, 'totalGB': 32.0},
            'power': {'totalWatts': 60.0, 'psuCeilingWatts': 500.0},
            'network': {'downloadSpeed': 1024.0, 'uploadSpeed': 1024.0}
        }
        agents_data = [
            {'provider': 'codex', 'model': 'gpt-6.1-sol', 'tokens': 23082435, 'state': 'busy', 'task': 'pantheon'},
            {'provider': 'claude', 'model': 'claude-3-7-sonnet', 'tokens': 45210, 'state': 'idle', 'task': 'netapp-dashboard'},
            {'provider': 'antigravity', 'model': 'gemini-2.5-pro', 'tokens': 12000, 'state': 'active', 'task': 'task-2-monitor'},
            {'provider': 'hermes', 'model': 'hermes-3', 'tokens': 5400, 'state': 'idle', 'task': 'research'},
        ]
        frame = m.render_monitor_frame(metrics, agents_data=agents_data)
        self.assertIn("Codex", frame)
        self.assertIn("gpt-6.1-sol", frame)
        self.assertIn("23,082,435", frame)
        self.assertIn("busy", frame)
        self.assertIn("pantheon", frame)

        self.assertIn("Claude", frame)
        self.assertIn("claude-3-7-sonnet", frame)
        self.assertIn("45,210", frame)

        self.assertIn("Antigravity", frame)
        self.assertIn("gemini-2.5-pro", frame)

        self.assertIn("Hermes", frame)
        self.assertIn("hermes-3", frame)

    def test_run_monitor_cli_oneshot(self):
        import io
        metrics_mock = {
            'cpu': {'utilization': 30.0, 'temperature': 45.0, 'powerWatts': 35.0},
            'gpu': {},
            'memory': {'usedGB': 8.0, 'totalGB': 32.0, 'usagePercent': 25.0},
            'power': {'totalWatts': 60.0, 'psuCeilingWatts': 500.0, 'source': 'test'},
            'network': {'downloadSpeed': 2048.0, 'uploadSpeed': 1024.0}
        }
        with patch.object(m, 'get_metrics', return_value=metrics_mock):
            with patch('sys.stdout', new_callable=io.StringIO) as mock_stdout:
                ret = m.run_monitor_cli(['--oneshot'])
                self.assertEqual(ret, 0)
                output = mock_stdout.getvalue()
                self.assertIn("MSAM MONITOR", output)
                self.assertIn("CPU:", output)
                self.assertIn("30.0%", output)

    def test_load_hardware_db_bundled_and_fallback(self):
        # 1. Bundled database loads successfully
        db = m.load_hardware_db()
        self.assertIsInstance(db, dict)
        self.assertEqual(db.get("schema_version"), "2026.11.06.1")
        self.assertIn("systems", db)
        self.assertIn("cpu", db)
        self.assertIn("gpu", db)
        self.assertIn("NVIDIA DGX Spark", db["systems"])
        self.assertIn("Ryzen 9 9950X3D2", db["cpu"]["amd"])
        self.assertIn("RTX 5070 Ti", db["gpu"]["nvidia"])

        # 2. Non-existent path returns empty dict
        missing_db = m.load_hardware_db(db_path="/tmp/nonexistent_msam_hw_db.json")
        self.assertEqual(missing_db, {})

        # 3. Explicit path loads custom JSON
        custom_file = self.root / "custom_db.json"
        custom_file.write_text(json.dumps({"version": "custom.1", "systems": {"TestSys": {}}}))
        loaded_custom = m.load_hardware_db(db_path=str(custom_file))
        self.assertEqual(loaded_custom.get("version"), "custom.1")
        self.assertIn("TestSys", loaded_custom.get("systems", {}))

    def test_get_system_product_name(self):
        # 1. DMI product name
        self.write('sys/class/dmi/id/product_name', 'NVIDIA_DGX_SPARK\n')
        self.assertEqual(m.get_system_product_name(sys_root=str(self.root / 'sys')), 'NVIDIA_DGX_SPARK')

        # 2. Device-tree model fallback when DMI absent
        (self.root / 'sys/class/dmi/id/product_name').unlink()
        self.write('proc/device-tree/model', 'NVIDIA DGX Spark\x00')
        self.assertEqual(m.get_system_product_name(sys_root=str(self.root / 'sys')), 'NVIDIA DGX Spark')

        # 3. None when neither present
        (self.root / 'proc/device-tree/model').unlink()
        self.assertIsNone(m.get_system_product_name(sys_root=str(self.root / 'sys')))

    def test_match_system_profile(self):
        # Match DGX Spark across variations
        spark_names = ["NVIDIA_DGX_SPARK", "DGX SPARK", "DGX_SPARK", "NVIDIA DGX Spark"]
        for name in spark_names:
            prof = m.match_system_profile(sys_name=name)
            self.assertIsNotNone(prof, f"Failed to match {name}")
            self.assertEqual(prof.get("soc_name"), "NVIDIA GB10")
            self.assertEqual(prof.get("soc_tdp_watts"), 140.0)
            self.assertEqual(prof.get("psu_capacity_watts"), 240.0)

        # Match DGX Station A100
        station = m.match_system_profile(sys_name="DGX STATION A100")
        self.assertIsNotNone(station)
        self.assertEqual(station.get("cpu_tdp_watts"), 280.0)
        self.assertEqual(station.get("gpu_tdp_watts"), 1600.0)
        self.assertEqual(station.get("psu_capacity_watts"), 1500.0)

        # Unknown system returns None
        self.assertIsNone(m.match_system_profile(sys_name="Custom Assembled Desktop"))

        # From sys_root (DMI)
        self.write('sys/class/dmi/id/product_name', 'NVIDIA_DGX_SPARK\n')
        prof = m.match_system_profile(sys_root=str(self.root / 'sys'))
        self.assertIsNotNone(prof)
        self.assertEqual(prof.get("psu_capacity_watts"), 240.0)

    def test_dgx_spark_oem_resolution(self):
        self.write('sys/class/dmi/id/product_name', 'NVIDIA_DGX_SPARK\n')

        # CPU & GPU TDP resolve to 140W from OEM system profile
        cpu_tdp = m.get_cpu_tdp(sys_root=str(self.root / 'sys'))
        gpu_tdp = m.get_gpu_tdp(sys_root=str(self.root / 'sys'))
        self.assertEqual(cpu_tdp, 140.0)
        self.assertEqual(gpu_tdp, 140.0)

        # Factory PSU ceiling resolves to OEM 240W
        sys_prof = m.match_system_profile(sys_root=str(self.root / 'sys'))
        psu = m.calculate_recommended_psu(cpu_tdp, gpu_tdp, sys_profile=sys_prof)
        self.assertEqual(psu, 240.0)

        # PowerSampler uses OEM PSU capacity
        sampler = m.PowerSampler(sys_root=str(self.root / 'sys'))
        self.assertEqual(sampler.cpu_tdp, 140.0)
        self.assertEqual(sampler.gpu_tdp, 140.0)
        self.assertEqual(sampler.psu_ceiling, 240.0)
        sample = sampler.sample(now=10.0)
        self.assertEqual(sample['cpuTdpWatts'], 140.0)
        self.assertEqual(sample['gpuTdpWatts'], 140.0)
        self.assertEqual(sample['psuCeilingWatts'], 240.0)

    def test_modular_desktop_resolution(self):
        # AMD Ryzen 9 9950X3D2 (200W) + NVIDIA RTX 5070 Ti (300W) -> 850W PSU
        cpu_tdp = m.get_cpu_tdp(model_name="AMD Ryzen 9 9950X3D2 16-Core Processor")
        gpu_tdp = m.get_gpu_tdp(gpu_name="NVIDIA GeForce RTX 5070 Ti")
        self.assertEqual(cpu_tdp, 200.0)
        self.assertEqual(gpu_tdp, 300.0)

        psu = m.calculate_recommended_psu(cpu_tdp, gpu_tdp, sys_profile=None)
        # (200 + 300 + 80) * 1.4 = 580 * 1.4 = 812.0 -> tier 850W
        self.assertEqual(psu, 850.0)

    def test_hardware_db_fallback_when_db_missing(self):
        # Empty DB falls back to in-code heuristics
        empty_db = {}
        # CPU fallback table
        self.assertEqual(m.get_cpu_tdp(model_name="AMD Ryzen 9 7900X 12-Core Processor", db=empty_db), 170.0)
        self.assertEqual(m.get_cpu_tdp(model_name="AMD Ryzen 9 9950X3D2 16-Core Processor", db=empty_db), 200.0)
        self.assertEqual(m.get_cpu_tdp(model_name="Apple M3 Max", db=empty_db), 75.0)

        # GPU fallback table
        self.assertEqual(m.get_gpu_tdp(gpu_name="RTX 4090", db=empty_db), 450.0)
        self.assertEqual(m.get_gpu_tdp(gpu_name="RTX 5070 Ti", db=empty_db), 300.0)

        # PSU calculation without OEM profile falls back to formula
        self.assertEqual(m.calculate_recommended_psu(140.0, 140.0, sys_profile=None), 550.0)



class BackgroundProbeTests(unittest.TestCase):
    """The Mac host service runs as a launchd Background job, which macOS throttles
    hard: `sudo powermetrics` and `diskutil` took 2.8 s of every 2-second sample
    there, so that host's gauges refreshed every 3.7 s instead of every 2."""

    def wait_for(self, condition, timeout=5.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(0.01)
        self.fail('condition not met in time')

    def test_first_read_runs_the_probe_and_later_reads_never_wait_for_it(self):
        now = [0.0]
        started, release = threading.Event(), threading.Event()
        calls = []

        def probe():
            calls.append(now[0])
            if len(calls) == 1:
                return 'first'
            started.set()
            release.wait(5)
            return 'second'

        value = m.BackgroundProbe(probe, interval=30, clock=lambda: now[0])
        self.assertEqual(value.read(), 'first')
        now[0] = 29.9
        self.assertEqual(value.read(), 'first')
        self.assertEqual(len(calls), 1, 'still fresh: the probe is left alone')
        now[0] = 30.0
        self.assertEqual(value.read(), 'first', 'due: refreshed behind the read, not by it')
        self.assertTrue(started.wait(5))
        self.assertEqual(value.read(), 'first')
        self.assertEqual(len(calls), 2, 'one refresh at a time')
        release.set()
        self.wait_for(lambda: value.read() == 'second')
        self.assertEqual(len(calls), 2)

    def test_a_failed_or_partial_refresh_keeps_the_last_good_result(self):
        now = [0.0]
        answers = iter([{'complete': False, 'n': 1}, {'complete': True, 'n': 2},
                        {'complete': False, 'n': 3}, RuntimeError('helper died'),
                        {'complete': True, 'n': 5}])
        finished = []

        def probe():
            try:
                answer = next(answers)
                if isinstance(answer, Exception):
                    raise answer
                return answer
            finally:
                finished.append(now[0])

        value = m.BackgroundProbe(probe, interval=10, clock=lambda: now[0],
                                  complete=lambda answer: answer['complete'])
        self.assertEqual(value.read()['n'], 1, 'the first answer is used even when partial')
        for moment, expected in ((10.0, 2), (20.0, 2), (30.0, 2), (40.0, 5)):
            now[0] = moment
            value.read()
            self.wait_for(lambda: finished[-1] == moment)
            self.wait_for(lambda: value.read()['n'] == expected)

    def test_power_reading_never_holds_up_a_mac_sample(self):
        started, release = threading.Event(), threading.Event()
        calls = []

        def powermetrics():
            calls.append(1)
            if len(calls) == 1:
                return {'cpuWatts': 1.0, 'gpuWatts': 0.5, 'combinedWatts': 1.5}
            started.set()
            release.wait(5)
            return {'cpuWatts': 2.0, 'gpuWatts': 1.0, 'combinedWatts': 3.0}

        with tempfile.TemporaryDirectory() as root, \
                patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m, 'get_cpu_tdp', return_value=None), \
                patch.object(m, 'get_gpu_tdp', return_value=None), \
                patch.object(m.MacSensor, 'value', return_value=None), \
                patch.object(m, 'read_macos_powermetrics', side_effect=powermetrics):
            sampler = m.PowerSampler(sys_root=root)
            first = sampler.sample(now=0.0)
            began = time.monotonic()
            second = sampler.sample(now=2.0)
            waited = time.monotonic() - began
            self.assertTrue(started.wait(5), 'the helper runs behind the second sample')
            release.set()
            self.wait_for(lambda: sampler.sample(now=4.0)['totalWatts'] == 3.0)
        self.assertEqual((first['totalWatts'], first['source']), (1.5, 'powermetrics'))
        self.assertEqual(second['totalWatts'], 1.5, 'the last reading stands in meanwhile')
        self.assertLess(waited, 1.0)


class Figures:
    """Stands in for a sensor: hands out the figures it was given, then None."""

    def __init__(self, *figures):
        self.figures = list(figures)
        self.reads = 0

    def value(self):
        self.reads += 1
        return self.figures.pop(0) if self.figures else None


class MacPowerTests(unittest.TestCase):
    """A Mac whose owner has not allowed `sudo` without a password showed no power
    at all: `sudo -n powermetrics` was the only source. Seen on an M6 Mac mini."""

    def setUp(self):
        adapter = patch.object(m, 'read_mac_adapter_watts', return_value=None)
        self.adapter = adapter.start()
        self.addCleanup(adapter.stop)

    def reader(self, system=(), gpu=()):
        self.now = [0.0]
        self.slept = []

        def sleep(seconds):
            self.slept.append(seconds)
            self.now[0] += seconds

        return m.MacPowerReader(clock=lambda: self.now[0], sleep=sleep,
                                system_power=Figures(*system), gpu_energy=Figures(*gpu))

    def test_a_mac_without_sudo_still_reports_the_machine_and_the_gpu(self):
        reader = self.reader(system=[4.55, 30.1], gpu=[100.0, 100.01, 100.61])
        with patch.object(m, 'read_macos_powermetrics', return_value=None):
            first = reader.read()
            self.now[0] += 2.0
            second = reader.read()
        self.assertEqual(first, {'systemWatts': 4.55, 'cpuWatts': None, 'gpuWatts': 0.04,
                                 'combinedWatts': None, 'split': 'ioreport', 'adapterWatts': None})
        self.assertEqual(self.slept, [0.25], 'only the first reading waits for something to compare with')
        self.assertEqual((second['systemWatts'], second['gpuWatts']), (30.1, 0.3))

    def test_a_refusing_sudo_is_asked_again_only_after_ten_minutes(self):
        reader = self.reader()
        with patch.object(m, 'sudo_rules_stamp', return_value=(1, 1)), \
                patch.object(m, 'read_macos_powermetrics', return_value=None) as powermetrics:
            for moment in (0.0, 2.0, 300.0, 599.0):
                self.now[0] = moment
                reader.read()
            self.assertEqual(powermetrics.call_count, 1)
            self.now[0] = 601.0
            reader.read()
            self.assertEqual(powermetrics.call_count, 2)

    def test_a_refusing_sudo_is_asked_at_once_when_its_rules_change(self):
        reader = self.reader()
        stamp = [(1, 1)]
        answer = {'cpuWatts': 2.2, 'gpuWatts': 0.0, 'combinedWatts': 2.2}
        with patch.object(m, 'sudo_rules_stamp', side_effect=lambda: stamp[0]), \
                patch.object(m, 'read_macos_powermetrics', side_effect=[None, answer]) as powermetrics:
            reader.read()
            self.now[0] = 2.0
            reader.read()
            self.assertEqual(powermetrics.call_count, 1, 'nothing changed: not asked')
            stamp[0] = (1, 2)
            self.now[0] = 4.0
            reading = reader.read()
        self.assertEqual((reading['cpuWatts'], reading['split']), (2.2, 'powermetrics'))

    def test_the_stamp_of_sudo_rules_moves_when_a_rule_file_is_added(self):
        with tempfile.TemporaryDirectory() as folder:
            real_stat = os.stat
            paths = {'/etc/sudoers': os.path.join(folder, 'sudoers'), '/etc/sudoers.d': folder}
            with patch.object(m.os, 'stat', side_effect=lambda path: real_stat(paths.get(path, path))):
                before = m.sudo_rules_stamp()
                time.sleep(0.02)
                Path(folder, 'msam-powermetrics').write_text('rule')
                after = m.sudo_rules_stamp()
        self.assertEqual(before[0], None, 'a file that is not there has no stamp')
        self.assertNotEqual(before, after)

    def test_a_slow_powermetrics_is_asked_again_at_the_next_reading(self):
        reader = self.reader()
        nothing = {'cpuWatts': None, 'gpuWatts': None, 'combinedWatts': None}
        answer = {'cpuWatts': 4.3, 'gpuWatts': 0.04, 'combinedWatts': 4.34}
        with patch.object(m, 'read_macos_powermetrics', side_effect=[nothing, answer]):
            self.assertEqual(reader.read()['split'], None)
            self.now[0] = 2.0
            reading = reader.read()
        self.assertEqual((reading['cpuWatts'], reading['gpuWatts'], reading['split']), (4.3, 0.04, 'powermetrics'))

    def test_powermetrics_figures_are_used_where_sudo_allows_it(self):
        reader = self.reader(system=[22.6], gpu=[1.0, 2.0])
        answer = {'cpuWatts': 16.3, 'gpuWatts': 0.0, 'combinedWatts': 16.3}
        with patch.object(m, 'read_macos_powermetrics', return_value=answer):
            reading = reader.read()
        self.assertEqual(reading, {'systemWatts': 22.6, 'cpuWatts': 16.3, 'gpuWatts': 0.0,
                                   'combinedWatts': 16.3, 'split': 'powermetrics', 'adapterWatts': None})
        self.assertEqual(reader.gpu_energy.reads, 0, 'the counter is left alone when the GPU figure is there')

    def test_a_gpu_counter_that_was_reset_gives_no_figure_for_that_reading(self):
        reader = self.reader(gpu=[500.0, 500.5, 3.0, 4.0])
        with patch.object(m, 'read_macos_powermetrics', return_value=None):
            self.assertEqual(reader.read()['gpuWatts'], 2.0)
            self.now[0] += 2.0
            self.assertIsNone(reader.read()['gpuWatts'])
            self.now[0] += 2.0
            self.assertEqual(reader.read()['gpuWatts'], 0.5)

    def test_an_old_gpu_reading_is_not_compared_with(self):
        reader = self.reader(gpu=[10.0, 10.5, 900.0, 900.25])
        with patch.object(m, 'read_macos_powermetrics', return_value=None):
            reader.read()
            self.now[0] += 3600.0
            self.assertEqual(reader.read()['gpuWatts'], 1.0)
        self.assertEqual(self.slept, [0.25, 0.25])

    def sample(self, reading):
        with tempfile.TemporaryDirectory() as root, \
                patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m, 'get_cpu_tdp', return_value=None), \
                patch.object(m, 'get_gpu_tdp', return_value=None), \
                patch.object(m.MacPowerReader, 'read', return_value=reading):
            cpu, gpu = {}, {}
            power = m.PowerSampler(sys_root=root).sample(now=0.0, cpu_info=cpu, gpu_info=gpu)
        self.assertEqual((cpu['powerWatts'], gpu['powerWatts']), (power['cpuWatts'], power['gpuWatts']))
        return power['totalWatts'], power['cpuWatts'], power['gpuWatts'], power['source']

    def test_the_total_is_the_whole_machine_where_the_mac_reports_it(self):
        self.assertEqual(self.sample({'systemWatts': 29.98, 'cpuWatts': None, 'gpuWatts': 0.04,
                                      'combinedWatts': None, 'split': 'ioreport'}),
                         (29.98, None, 0.04, 'system+ioreport'))
        self.assertEqual(self.sample({'systemWatts': 22.6, 'cpuWatts': 16.3, 'gpuWatts': 0.0,
                                      'combinedWatts': 16.3, 'split': 'powermetrics'}),
                         (22.6, 16.3, 0.0, 'system+powermetrics'))
        self.assertEqual(self.sample({'systemWatts': 5.0, 'cpuWatts': None, 'gpuWatts': None,
                                      'combinedWatts': None, 'split': None}),
                         (5.0, None, None, 'system'))

    def test_without_a_figure_for_the_machine_the_chip_stands_in(self):
        self.assertEqual(self.sample({'systemWatts': None, 'cpuWatts': 4.3, 'gpuWatts': 0.04,
                                      'combinedWatts': 4.34, 'split': 'powermetrics'}),
                         (4.34, 4.3, 0.04, 'powermetrics'))
        self.assertEqual(self.sample({'systemWatts': None, 'cpuWatts': None, 'gpuWatts': 0.5,
                                      'combinedWatts': None, 'split': 'ioreport'}),
                         (0.5, None, 0.5, 'ioreport'))
        self.assertEqual(self.sample({'systemWatts': None, 'cpuWatts': None, 'gpuWatts': None,
                                      'combinedWatts': None, 'split': None}),
                         (None, None, None, 'none'))

    def test_a_sensor_this_machine_lacks_is_asked_three_times(self):
        opened = []

        class Missing(m.MacSensor):
            def _open(self):
                opened.append(1)
                raise OSError('not here')

        sensor = Missing()
        self.assertEqual([sensor.value() for _ in range(6)], [None] * 6)
        self.assertEqual(len(opened), 3)

    def test_a_sensor_that_fails_once_is_opened_again(self):
        answers = [OSError('once'), 7.0, 8.0]
        opened = []

        class Flaky(m.MacSensor):
            def _open(self):
                opened.append(1)

                def read():
                    answer = answers.pop(0)
                    if isinstance(answer, Exception):
                        raise answer
                    return answer
                return read

        sensor = Flaky()
        self.assertEqual([sensor.value() for _ in range(3)], [None, 7.0, 8.0])
        self.assertEqual(len(opened), 2)

    @unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64',
                         'the sensors of a Mac with Apple silicon')
    def test_this_mac_reports_its_draw_without_any_rights(self):
        system, gpu = m.MacSystemPower(), m.MacGPUEnergy()
        watts = system.value()
        self.assertIsNotNone(watts, 'the system management controller gives the machine\'s draw')
        self.assertTrue(0 < watts < 2000, watts)
        before = gpu.value()
        time.sleep(0.3)
        after = gpu.value()
        self.assertIsNotNone(before, 'the GPU has an energy counter')
        self.assertGreaterEqual(after, before)


class SeveralGraphicsCardsTests(unittest.TestCase):
    """A host with two graphics cards showed one: the first line `nvidia-smi`
    printed was taken for the whole machine, under the power of all of them."""

    TWO = (b"0, 10, 38, 1024, 16311, 7.5, NVIDIA GeForce RTX 5060 Ti\n"
           b"1, 90, 71, 12288, 16311, 151.25, NVIDIA GeForce RTX 5060 Ti\n")

    def gpu(self, output, apps=b""):
        def smi(args, **kwargs):
            if any('query-compute-apps' in a for a in args):
                return apps
            return output
        with patch.object(m.subprocess, 'check_output', side_effect=smi):
            return m.get_linux_gpu()

    def test_every_card_is_listed_with_its_own_figures(self):
        gpu = self.gpu(self.TWO)
        self.assertEqual(gpu['devices'], [
            {'index': 0, 'modelName': 'NVIDIA GeForce RTX 5060 Ti', 'usagePercent': 10.0,
             'utilizationAvailable': True, 'temperature': 38.0, 'memoryUsed': 1024.0,
             'memoryTotal': 16311.0, 'powerWatts': 7.5},
            {'index': 1, 'modelName': 'NVIDIA GeForce RTX 5060 Ti', 'usagePercent': 90.0,
             'utilizationAvailable': True, 'temperature': 71.0, 'memoryUsed': 12288.0,
             'memoryTotal': 16311.0, 'powerWatts': 151.25},
        ])

    def test_the_machine_s_figure_is_made_of_all_cards(self):
        gpu = self.gpu(self.TWO)
        self.assertEqual(gpu['modelName'], '2 \u00d7 NVIDIA GeForce RTX 5060 Ti')
        self.assertEqual(gpu['usagePercent'], 50.0)       # the average load
        self.assertTrue(gpu['utilizationAvailable'])
        self.assertEqual(gpu['temperature'], 71.0)        # the hottest card
        self.assertEqual(gpu['memoryUsed'], 13312.0)
        self.assertEqual(gpu['memoryTotal'], 32622.0)
        self.assertEqual(gpu['powerWatts'], 158.75)

    def test_different_cards_are_named_one_by_one(self):
        gpu = self.gpu(b"0, 5, 40, 100, 24564, 20, NVIDIA GeForce RTX 4090\n"
                       b"1, 5, 41, 100, 16311, 9, NVIDIA GeForce RTX 5060 Ti\n"
                       b"2, 5, 42, 100, 16311, 9, NVIDIA GeForce RTX 5060 Ti\n")
        self.assertEqual(gpu['modelName'],
                         'NVIDIA GeForce RTX 4090 + 2 \u00d7 NVIDIA GeForce RTX 5060 Ti')
        self.assertEqual([d['index'] for d in gpu['devices']], [0, 1, 2])

    def test_one_card_is_itself_and_a_list_of_one(self):
        gpu = self.gpu(b"0, 45, 62, 8192, 16384, 120.5, NVIDIA GeForce RTX 4090\n")
        self.assertEqual(gpu['modelName'], 'NVIDIA GeForce RTX 4090')
        self.assertEqual(gpu['usagePercent'], 45.0)
        self.assertEqual(gpu['powerWatts'], 120.5)
        self.assertEqual(len(gpu['devices']), 1)
        self.assertEqual(gpu['devices'][0]['modelName'], 'NVIDIA GeForce RTX 4090')

    def test_a_card_that_reports_no_load_does_not_lower_the_average(self):
        gpu = self.gpu(b"0, 80, 60, 100, 16311, 90, NVIDIA GeForce RTX 5060 Ti\n"
                       b"1, [N/A], [N/A], [N/A], [N/A], [N/A], NVIDIA Tesla K80\n")
        self.assertEqual(gpu['usagePercent'], 80.0)
        self.assertTrue(gpu['utilizationAvailable'])
        self.assertEqual(gpu['temperature'], 60.0)
        self.assertEqual(gpu['powerWatts'], 90.0)
        silent = gpu['devices'][1]
        self.assertFalse(silent['utilizationAvailable'])
        self.assertIsNone(silent['powerWatts'])
        self.assertEqual(silent['memoryTotal'], 0.0)

    def test_a_line_that_is_not_a_card_is_left_out(self):
        gpu = self.gpu(b"Unable to determine the device handle for GPU0\n"
                       b"1, 12, 44, 2048, 16311, 30, NVIDIA GeForce RTX 5060 Ti\n")
        self.assertEqual(len(gpu['devices']), 1)
        self.assertEqual(gpu['devices'][0]['index'], 1)
        self.assertEqual(gpu['modelName'], 'NVIDIA GeForce RTX 5060 Ti')

    def test_no_card_is_an_empty_list(self):
        with patch.object(m.subprocess, 'check_output', side_effect=FileNotFoundError):
            gpu = m.get_linux_gpu()
        self.assertEqual(gpu['devices'], [])
        self.assertEqual(gpu['modelName'], '')
        self.assertIsNone(gpu['powerWatts'])

    def test_shared_memory_is_counted_from_the_programs_only_where_no_card_says(self):
        # A machine whose cards report their own memory is not asked again.
        asked = []

        def smi(args, **kwargs):
            asked.append(args)
            return self.TWO
        with patch.object(m.subprocess, 'check_output', side_effect=smi):
            m.get_linux_gpu()
        self.assertEqual(len(asked), 1)
        # One that reports none (unified memory) gets the sum of its programs.
        gpu = self.gpu(b"0, 96, 70, [N/A], [N/A], 35.2, NVIDIA GB10\n", apps=b"4196\n936\n")
        self.assertEqual(gpu['memoryUsed'], 5132.0)
        self.assertEqual(gpu['devices'][0]['memoryUsed'], 5132.0)

    def test_the_power_limits_of_all_cards_are_added_up(self):
        with tempfile.TemporaryDirectory() as root, \
                patch.object(m.subprocess, 'check_output', return_value=b'180.00, 180.00\n180.00, 180.00\n'):
            self.assertEqual(m.get_gpu_tdp(sys_root=root, db={}), 360.0)
        # A card without a limit of its own counts with its default.
        with tempfile.TemporaryDirectory() as root, \
                patch.object(m.subprocess, 'check_output', return_value=b'[N/A], 450.00\n180.00, 180.00\n'):
            self.assertEqual(m.get_gpu_tdp(sys_root=root, db={}), 630.0)

    def test_cards_known_only_by_name_are_added_up_too(self):
        names = b'NVIDIA GeForce RTX 4090\nNVIDIA GeForce RTX 3060\n'
        with tempfile.TemporaryDirectory() as root, \
                patch.object(m.subprocess, 'check_output', side_effect=[
                    subprocess.CalledProcessError(1, 'nvidia-smi'), names]):
            self.assertEqual(m.get_gpu_tdp(sys_root=root), 450.0 + 170.0)

    def test_the_terminal_monitor_lists_each_card(self):
        with patch.object(m.subprocess, 'check_output', return_value=self.TWO):
            gpu = m.get_linux_gpu()
        frame = m.render_monitor_frame({'cpu': {'utilization': 5.0}, 'gpu': gpu})
        text = '\n'.join(frame) if isinstance(frame, list) else frame
        self.assertIn('GPU 0:', text)
        self.assertIn('GPU 1:', text)
        self.assertIn('151.2 W', text)
        # One card stays the single line it was.
        with patch.object(m.subprocess, 'check_output',
                          return_value=b"0, 45, 62, 8192, 16384, 120.5, NVIDIA GeForce RTX 4090\n"):
            one = m.get_linux_gpu()
        frame = m.render_monitor_frame({'cpu': {'utilization': 5.0}, 'gpu': one})
        text = '\n'.join(frame) if isinstance(frame, list) else frame
        self.assertNotIn('GPU 0:', text)


class MacHardwareTests(unittest.TestCase):
    """Both of the first two Macs showed a "PSU capacity" of 250 W, worked out with
    the formula for a self-built PC. A Mac mini's supply is 155 W by Apple's own
    figures, and a laptop's is the adapter it is plugged into."""

    MINI = """+-o product  <class IOPlatformDevice, id 0x10000011f, registered, matched, active, busy 0, retain 8>
    {
      "product-description" = <"Mac mini (M6)">
      "product-soc-name" = <"Apple M6">
      "product-name" = <"Mac mini (M6)">
    }
"""

    def battery(self, **entry):
        return plistlib.dumps([entry])

    def test_a_mac_is_known_by_its_own_name_and_its_chip(self):
        self.assertEqual(m.parse_mac_product_name(self.MINI), 'Mac mini (M6) Apple M6')
        laptop = self.MINI.replace('Mac mini (M6)', 'MacBook Air (13-inch, M3, 2024)').replace('Apple M6', 'Apple M3')
        self.assertEqual(m.parse_mac_product_name(laptop), 'MacBook Air (13-inch, M3, 2024) Apple M3')
        self.assertEqual(m.parse_mac_product_name('"product-name" = <"Mac mini (2024)">'), 'Mac mini (2024)')
        self.assertIsNone(m.parse_mac_product_name('"product-soc-name" = <"Apple M6">'))
        self.assertIsNone(m.parse_mac_product_name(''))

    def test_only_the_machine_itself_is_asked_for_its_name(self):
        with tempfile.TemporaryDirectory() as root, patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m, 'mac_product_name', return_value='Mac mini (M6) Apple M6') as asked:
            self.assertIsNone(m.get_system_product_name(sys_root=root))
            self.assertEqual(asked.call_count, 0)
            # A Mac has none of the files a Linux machine names itself in.
            with patch.object(m.Path, 'is_file', return_value=False):
                self.assertEqual(m.get_system_product_name(sys_root='/sys'), 'Mac mini (M6) Apple M6')
        with patch.object(m.sys, 'platform', 'linux'), \
                patch.object(m, 'mac_product_name', side_effect=AssertionError('not a Mac')):
            m.get_system_product_name(sys_root='/nowhere')

    def test_a_mac_mini_has_apples_figures(self):
        db = m.load_hardware_db()
        expected = {
            'Mac mini (M6) Apple M6': (4.0, 70.0, 155.0),
            'Mac mini (M5 Pro) Apple M5 Pro': (6.0, 145.0, 155.0),
            'Mac mini (2024) Apple M4 Pro': (5.0, 140.0, 155.0),
            'Mac mini (2024) Apple M4': (4.0, 65.0, 155.0),
            'Mac mini (2023) Apple M2 Pro': (7.0, 100.0, 185.0),
            'Mac mini (2023) Apple M2': (7.0, 50.0, 150.0),
            'Mac mini (M1, 2020) Apple M1': (6.8, 39.0, 150.0),
        }
        for name, (idle, full, supply) in expected.items():
            profile = m.match_system_profile(sys_name=name, db=db)
            self.assertIsNotNone(profile, name)
            self.assertEqual((profile['idle_watts'], profile['full_load_watts'], profile['psu_capacity_watts']),
                             (idle, full, supply), name)
            self.assertEqual(m.calculate_recommended_psu(30.0, None, sys_profile=profile), supply)
            # Apple gives no TDP, so the profile must not pretend to one.
            self.assertNotIn('cpu_tdp_watts', profile)
            self.assertNotIn('soc_tdp_watts', profile)
            self.assertNotIn('gpu_tdp_watts', profile)

    def test_a_mac_without_figures_of_its_own_matches_nothing(self):
        db = m.load_hardware_db()
        for name in ('MacBook Air (13-inch, M3, 2024) Apple M3', 'Mac Studio (2025) Apple M4 Max',
                     'Mac mini (2024)', 'Mac mini (2018) Intel'):
            self.assertIsNone(m.match_system_profile(sys_name=name, db=db), name)

    def test_the_longest_name_wins_whatever_the_order(self):
        db = {'systems': {
            'Short': {'match_strings': ['Mac mini (2024) Apple M4'], 'psu_capacity_watts': 1.0},
            'Long': {'match_strings': ['Mac mini (2024) Apple M4 Pro'], 'psu_capacity_watts': 2.0},
        }}
        self.assertEqual(m.match_system_profile(sys_name='Mac mini (2024) Apple M4 Pro', db=db)['psu_capacity_watts'], 2.0)
        self.assertEqual(m.match_system_profile(sys_name='Mac mini (2024) Apple M4', db=db)['psu_capacity_watts'], 1.0)
        spark = m.match_system_profile(sys_name='NVIDIA_DGX_Spark', db=m.load_hardware_db())
        self.assertEqual(spark['psu_capacity_watts'], 240.0, 'the systems that were there still match')

    def test_an_apple_chip_gets_its_tier_not_a_neighbours_row(self):
        db = m.load_hardware_db()
        self.assertEqual(m.get_cpu_tdp(model_name='Apple M6', db=db), 30.0)
        self.assertEqual(m.get_cpu_tdp(model_name='Apple M5', db=db), 30.0)
        self.assertEqual(m.get_cpu_tdp(model_name='Apple M5 Pro', db=db), 45.0)
        self.assertEqual(m.get_cpu_tdp(model_name='Apple M5 Ultra', db=db), 120.0)
        self.assertEqual(m.get_cpu_tdp(model_name='Apple M3', db=db), 30.0)

    def test_the_adapter_a_laptop_is_plugged_into(self):
        plugged = self.battery(BatteryInstalled=True, ExternalConnected=True,
                               AdapterDetails={'Watts': 33, 'FamilyCode': 18446744073172697098})
        self.assertEqual(m.parse_mac_adapter_watts(plugged), 33.0)
        on_battery = self.battery(BatteryInstalled=True, ExternalConnected=False, AdapterDetails={'FamilyCode': 0})
        self.assertEqual(m.parse_mac_adapter_watts(on_battery), 0.0)
        desktop = self.battery(BatteryInstalled=False, ExternalConnected=True, AdapterDetails={'FamilyCode': 0})
        self.assertIsNone(m.parse_mac_adapter_watts(desktop), 'a desktop has the entry, and no battery')
        self.assertIsNone(m.parse_mac_adapter_watts(plistlib.dumps([])))
        self.assertIsNone(m.parse_mac_adapter_watts(b'not a property list'))

    def reader(self):
        self.now = [0.0]
        return m.MacPowerReader(clock=lambda: self.now[0], sleep=lambda seconds: None,
                                system_power=Figures(), gpu_energy=Figures())

    def test_the_adapter_is_looked_at_twice_a_minute_at_most(self):
        reader = self.reader()
        with patch.object(m, 'read_macos_powermetrics', return_value=None), \
                patch.object(m, 'read_mac_adapter_watts', side_effect=[33.0, 0.0, 70.0]) as asked:
            seen = []
            for moment in (0.0, 2.0, 29.0, 31.0, 40.0, 61.0):
                self.now[0] = moment
                seen.append(reader.read()['adapterWatts'])
        self.assertEqual(seen, [33.0, 33.0, 33.0, 0.0, 0.0, 70.0])
        self.assertEqual(asked.call_count, 3)

    def test_a_desktop_is_asked_for_an_adapter_once(self):
        reader = self.reader()
        with patch.object(m, 'read_macos_powermetrics', return_value=None), \
                patch.object(m, 'read_mac_adapter_watts', return_value=None) as asked:
            for moment in (0.0, 100.0, 1000.0):
                self.now[0] = moment
                self.assertIsNone(reader.read()['adapterWatts'])
        self.assertEqual(asked.call_count, 1)

    def supply(self, readings, name=None):
        answers = []
        with tempfile.TemporaryDirectory() as root, patch.object(m.sys, 'platform', 'darwin'), \
                patch.object(m, 'get_system_product_name', return_value=name), \
                patch.object(m, 'get_cpu_tdp', return_value=30.0), patch.object(m, 'get_gpu_tdp', return_value=None):
            sampler = m.PowerSampler(sys_root=root)
            for adapter in readings:
                reading = {'systemWatts': 5.0, 'cpuWatts': None, 'gpuWatts': None, 'combinedWatts': None,
                           'split': None, 'adapterWatts': adapter}
                with patch.object(sampler.mac_power, 'read', return_value=reading):
                    power = sampler.sample(now=0.0)
                answers.append((power['psuCeilingWatts'], power['psuSource']))
        return answers

    def test_a_laptops_supply_is_its_adapter_and_stays_so_on_battery(self):
        self.assertEqual(self.supply([33.0, 0.0, 70.0, 0.0]),
                         [(33.0, 'adapter'), (33.0, 'adapter'), (70.0, 'adapter'), (70.0, 'adapter')])

    def test_a_laptop_never_seen_on_an_adapter_keeps_the_estimate(self):
        self.assertEqual(self.supply([0.0]), [(250.0, 'estimate')])

    def test_a_desktop_with_apples_figures_shows_them(self):
        self.assertEqual(self.supply([None], name='Mac mini (M6) Apple M6'), [(155.0, 'system')])
        self.assertEqual(self.supply([None], name='Mac Studio (2025) Apple M4 Max'), [(250.0, 'estimate')])


if __name__ == '__main__':
    unittest.main()
