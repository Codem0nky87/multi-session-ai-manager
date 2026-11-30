"""Host to iPad file transfer on a Windows host, run on real Windows.

Three parts, each as AI Manager does it: the script the file viewer starts when
`O` is pressed on a file, the watch the app keeps open over SSH, and, where
Herdr is installed, the whole setup against the real Herdr and the real viewer.

Needs Windows, and is skipped anywhere else. The Herdr part changes Herdr's own
config, so it runs only where MSAM_REQUIRE_HERDR is set: CI's Windows machine.
"""
import base64
import importlib.util
import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
RESOURCES = ROOT / 'app/MultiSessionAIManager/Resources'
HELPER = RESOURCES / 'msam-host-software.py'
WATCH = RESOURCES / 'msam-outbox-watch.ps1'
WAIT = float(os.environ.get('MSAM_TEST_WAIT', '40'))
WINDOWS = os.name == 'nt'
HERDR = WINDOWS and bool(os.environ.get('MSAM_REQUIRE_HERDR'))

spec = importlib.util.spec_from_file_location('software', HELPER)
software = importlib.util.module_from_spec(spec)
spec.loader.exec_module(software)


def viewer_argv(command, path):
    """What the file viewer starts for `O`: its `open` value split on spaces,
    with what is in double quotes kept together, and the path as the last word."""
    words, word, quoted, started = [], '', False, False
    for character in command:
        if character == '"':
            quoted, started = not quoted, True
        elif character.isspace() and not quoted:
            if started:
                words.append(word)
            word, started = '', False
        else:
            word, started = word + character, True
    return words + ([word] if started else []) + [str(path)]


def windows_shell(script):
    """`WindowsShell.command`, word for word."""
    environment = ("$ProgressPreference='SilentlyContinue';\n"
                   "$env:PATH=[Environment]::GetEnvironmentVariable('Path','User')+';'+$env:USERPROFILE+'/.local/bin;'"
                   "+$env:USERPROFILE+'/.cargo/bin;'+$env:USERPROFILE+'/AppData/Local/agy/bin;'"
                   "+$env:USERPROFILE+'/.herdr/bin;'+$env:PATH;\n"
                   "[Console]::OutputEncoding=New-Object System.Text.UTF8Encoding($false);")
    encoded = base64.b64encode((environment + '\n' + script).encode('utf-16le')).decode('ascii')
    return 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + encoded


def watch_command(identity):
    """`RemoteFileDownload.windowsWatchCommand`, word for word."""
    lines = [line.strip() for line in WATCH.read_text(encoding='utf-8').splitlines()]
    compact = '\n'.join(line for line in lines if line and not line.startswith('#'))
    return windows_shell("$identity='%s'\n" % identity + compact)


class Watcher:
    """The watch as sshd starts it: handed to cmd.exe, its output on a pipe."""

    def __init__(self, profile, identity='tab-one', read=True):
        environment = dict(os.environ, USERPROFILE=str(profile))
        self.process = subprocess.Popen('cmd.exe /c ' + watch_command(identity), env=environment,
                                        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.record = Path(profile) / '.msam' / ('watch-%s.pid' % identity)
        self.received = queue.Queue()
        if read:
            threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        try:
            for line in iter(self.process.stdout.readline, b''):
                self.received.put(line)
        except (OSError, ValueError):
            pass

    def started(self):
        """The watch notes where the outbox ends only once it runs: wait for its record."""
        deadline = time.time() + WAIT
        while time.time() < deadline:
            if self.record.is_file() and self.record.read_text().strip():
                time.sleep(1.5)
                return self
            if self.process.poll() is not None:
                break
            time.sleep(0.2)
        raise AssertionError('The watch did not start: ' + self.process.stderr.read().decode('utf-8', 'replace')[-2000:])

    def next_path(self, wait=WAIT):
        """The next line that is not the watch's keep-alive, as the app reads it."""
        deadline = time.time() + wait
        while time.time() < deadline:
            try:
                line = self.received.get(timeout=0.2)
            except queue.Empty:
                continue
            if line.strip():
                return line
        return None

    def ended(self, wait=WAIT):
        try:
            self.process.wait(timeout=wait)
            return True
        except subprocess.TimeoutExpired:
            return False

    def stop(self):
        if self.process.poll() is None:
            subprocess.run(['taskkill', '/F', '/T', '/PID', str(self.process.pid)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.process.wait(timeout=WAIT)


class Profile(unittest.TestCase):
    """An account's profile folder with a space in its name, as "Jane Smith" has."""

    def setUp(self):
        # Its long name: the temporary folder is often given as a short one (RUNNER~1).
        self.temporary = str(Path(tempfile.mkdtemp(prefix='msam transfer ')).resolve())
        self.addCleanup(shutil.rmtree, self.temporary, ignore_errors=True)
        self.profile = Path(self.temporary) / 'Jane Smith'
        self.script = self.profile / '.local/bin/msam-send.ps1'
        self.script.parent.mkdir(parents=True)
        self.script.write_bytes(software.WINDOWS_SEND_SCRIPT.replace('\n', '\r\n').encode('ascii'))
        self.outbox = self.profile / '.msam/outbox'
        self.files = self.profile / 'Documents'
        self.files.mkdir()

    def file(self, name):
        path = self.files / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('x')
        return path

    def send(self, path, cwd=None):
        command = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "%s"' % self.script
        result = subprocess.run(viewer_argv(command, path), env=dict(os.environ, USERPROFILE=str(self.profile)),
                                cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(result.returncode, 0, result.stdout.decode('utf-8', 'replace'))

    def watcher(self, identity='tab-one', read=True):
        watcher = Watcher(self.profile, identity, read)
        self.addCleanup(watcher.stop)
        return watcher.started()


@unittest.skipUnless(WINDOWS, 'needs Windows')
class SendScriptTests(Profile):
    def test_the_viewers_command_queues_the_file_it_is_given(self):
        names = ['notes.txt', 'two words.md', 'café ångström.txt', '日本語.txt', "it's & (odd) $name %PATH%.log"]
        paths = [self.file(name) for name in names]
        for path in paths:
            self.send(path)
        queued = self.outbox.read_bytes()
        self.assertFalse(queued.startswith(b'\xef\xbb\xbf'), 'no byte order mark')
        self.assertNotIn(b'\r', queued)
        self.assertEqual(queued.decode('utf-8').split('\n'), [str(path) for path in paths] + [''])

    def test_only_a_file_that_is_there_is_queued(self):
        self.send(self.files)
        self.send(self.files / 'missing.txt')
        self.assertFalse(self.outbox.exists() and self.outbox.read_bytes())

    def test_a_name_without_its_folder_is_queued_with_it(self):
        path = self.file('here.txt')
        self.send('here.txt', cwd=str(self.files))
        self.assertEqual(self.outbox.read_text(encoding='utf-8'), str(path) + '\n')


@unittest.skipUnless(WINDOWS, 'needs Windows')
class WatchTests(Profile):
    def test_the_watch_fits_on_the_command_line_cmd_takes(self):
        self.assertLess(len('cmd.exe /c ' + watch_command('a' * 64)), 8191)

    def test_what_was_queued_before_is_not_sent_again_and_what_comes_after_is(self):
        self.send(self.file('before.txt'))
        watcher = self.watcher()
        path = self.file('after ångström 日本.txt')
        self.send(path)
        self.assertEqual(watcher.next_path(), (str(path) + '\n').encode('utf-8'))
        self.assertIsNone(watcher.next_path(wait=3))

    def test_a_watch_started_before_anything_was_ever_queued_sees_the_first_file(self):
        watcher = self.watcher()
        self.assertFalse(self.outbox.exists())
        path = self.file('first.txt')
        self.send(path)
        self.assertEqual(watcher.next_path(), (str(path) + '\n').encode('utf-8'))

    def test_half_a_line_waits_for_its_end(self):
        watcher = self.watcher()
        with open(self.outbox, 'ab') as outbox:
            outbox.write(b'C:\\Users\\Jane Smith\\half')
            outbox.flush()
            self.assertIsNone(watcher.next_path(wait=3))
            outbox.write(b'.txt\nC:\\second.txt\n')
        self.assertEqual(watcher.next_path(), b'C:\\Users\\Jane Smith\\half.txt\n')
        self.assertEqual(watcher.next_path(), b'C:\\second.txt\n')

    def test_an_outbox_that_was_emptied_is_read_from_its_top(self):
        self.outbox.parent.mkdir(parents=True, exist_ok=True)
        self.outbox.write_bytes(b'C:\\old one.txt\nC:\\old two.txt\n')
        watcher = self.watcher()
        self.outbox.write_bytes(b'C:\\new.txt\n')
        self.assertEqual(watcher.next_path(), b'C:\\new.txt\n')

    def test_a_tabs_new_watch_stops_the_one_it_left_behind(self):
        first = self.watcher()
        other = self.watcher('tab-two')
        second = self.watcher()
        self.assertTrue(first.ended(), 'the earlier watch of the same tab is stopped')
        self.assertIsNone(other.process.poll(), 'another tab keeps its own')
        path = self.file('still.txt')
        self.send(path)
        self.assertEqual(second.next_path(), (str(path) + '\n').encode('utf-8'))
        self.assertEqual(other.next_path(), (str(path) + '\n').encode('utf-8'))

    def test_a_record_of_some_other_process_stops_nothing(self):
        # Windows gives a finished process's number to a later one: only the
        # number together with its start time names the earlier watch.
        bystander = subprocess.Popen(['cmd.exe', '/c', 'ping -n 60 127.0.0.1 >NUL'])
        self.addCleanup(bystander.kill)
        record = self.profile / '.msam/watch-tab-one.pid'
        record.parent.mkdir(parents=True, exist_ok=True)
        record.write_text('%d 1' % bystander.pid)
        self.watcher()
        self.assertIsNone(bystander.poll())

    def test_a_watch_nobody_reads_ends_by_itself(self):
        # As when sshd drops a connection that died without a word: the far end
        # of the watch's output is closed and nothing tells the watch.
        watcher = self.watcher(read=False)
        watcher.process.stdout.close()
        self.assertTrue(watcher.ended(wait=WAIT + 25), 'its keep-alive line has nowhere to go')

    def test_a_short_folder_name_is_queued_by_its_long_one(self):
        # What the app is given must be a path the host's file transfer can open.
        watcher = self.watcher()
        path = self.file('a long file name.txt')
        import ctypes
        short = ctypes.create_unicode_buffer(600)
        ctypes.windll.kernel32.GetShortPathNameW(str(path), short, 600)
        self.send(short.value or str(path))
        received = watcher.next_path()
        self.assertIsNotNone(received)
        self.assertTrue(Path(received.decode('utf-8').strip()).is_file())


@unittest.skipUnless(HERDR, 'needs Windows with Herdr, and changes its config: set MSAM_REQUIRE_HERDR')
class HerdrSetupTests(unittest.TestCase):
    """The app's own steps against the real Herdr and the real file viewer."""

    SOURCE = 'smarzban/herdr-file-viewer'

    def helper(self, *arguments, check=True):
        result = subprocess.run(['python', '-B', str(HELPER)] + list(arguments), stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800)
        text = result.stdout.decode('utf-8', 'replace')
        line = next((x for x in reversed(text.splitlines()) if x.startswith('MSAM_SOFTWARE=')), None)
        self.assertIsNotNone(line, text[-3000:])
        answer = json.loads(line[len('MSAM_SOFTWARE='):])
        if check:
            self.assertNotIn('error', answer, text[-3000:])
        return answer

    def herdr(self, *arguments):
        result = subprocess.run(['herdr'] + list(arguments), stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
        return result.returncode, result.stdout.decode('utf-8', 'replace')

    def transfer(self):
        plugin = next(x for x in self.helper('plugin-status')['plugins'] if x['pluginID'] == 'herdr-file-viewer')
        return next(x for x in plugin['actions'] if x['id'] == 'msam-file-transfer')

    def test_the_viewer_installs_is_set_up_and_sends_a_file(self):
        # 1. What the app asks of the host before it lets Herdr install: git, and no compiler.
        plan = self.helper('prepare-plugin', self.SOURCE)
        self.assertEqual(plan['pluginID'], 'herdr-file-viewer')
        self.assertEqual([x['tool'] for x in plan['dependencies']], ['git'], plan)
        print('prepared:', json.dumps(plan))

        # 2. The app's install command, and its check that the plugin is there.
        status, output = self.herdr('plugin', 'install', self.SOURCE, '--yes', '--ref', plan['ref'])
        print('herdr plugin install ->', status, output[-1500:])
        status, listed = self.herdr('plugin', 'list', '--json')
        self.assertEqual(status, 0, listed)
        plugins = json.loads(listed[listed.index('{'):])['result']['plugins']
        viewer = next((x for x in plugins if x['plugin_id'] == 'herdr-file-viewer'), None)
        self.assertIsNotNone(viewer, output[-3000:])
        self.assertEqual(viewer['source']['resolved_commit'], plan['ref'])
        actions = [x['id'] for x in viewer.get('actions', [])]
        self.assertIn('open-file-viewer-windows', actions)
        self.assertIn('open-file-viewer-tab-windows', actions)

        # 3. "Send files here".
        before = self.transfer()
        self.assertEqual(before['state'], 'missing', before)
        setup = self.helper('file-transfer')['transfer']
        print('set up:', json.dumps(setup))
        self.assertEqual(setup['state'], 'ready', setup)
        self.assertEqual(self.transfer()['state'], 'ready')
        self.assertEqual(self.helper('file-transfer')['transfer']['keys'], 'already')

        # Herdr reads the config the keys went into, and finds nothing wrong with it.
        config = software.herdr_config_path()
        print('herdr config:', config, '\n' + config.read_text(encoding='utf-8'))
        status, output = self.herdr('config', 'check')
        self.assertEqual(status, 0, output)
        # And it is this file Herdr reads: spoil it, and Herdr's own check says so.
        kept = config.read_bytes()
        try:
            config.write_bytes(kept + b'\n[[[spoiled\n')
            status, output = self.herdr('config', 'check')
            print('herdr config check on a spoiled file ->', status, output[-600:])
            self.assertNotEqual(status, 0, 'Herdr does not read ' + str(config))
        finally:
            config.write_bytes(kept)

        # 4. The real viewer, in a console as a Herdr pane gives it, with `O` pressed on a file.
        from winpty import PtyProcess
        root = viewer['plugin_root'][4:] if viewer['plugin_root'].startswith('\\\\?\\') else viewer['plugin_root']
        program = Path(root) / 'target/release/herdr-file-viewer.exe'
        self.assertTrue(program.is_file(), program)
        folder = Path(tempfile.mkdtemp(prefix='msam viewer '))
        self.addCleanup(shutil.rmtree, folder, ignore_errors=True)
        sent = folder / 'notes for the iPad.txt'
        sent.write_text('hello')
        watcher = Watcher(Path.home(), 'ci-viewer')
        self.addCleanup(watcher.stop)
        watcher.started()
        environment = dict(os.environ, HERDR_PLUGIN_CONFIG_DIR=str(Path(setup['configPath']).parent),
                           HERDR_FILE_VIEWER_NO_UPDATE_CHECK='1')
        pane = PtyProcess.spawn([str(program), '--open', sent.name], cwd=str(folder), env=environment,
                                dimensions=(30, 120))
        self.addCleanup(pane.terminate, True)
        time.sleep(4)
        pane.write('O')
        received = watcher.next_path()
        self.assertIsNotNone(received, 'pressing O in the viewer queued nothing')
        self.assertEqual(received.decode('utf-8').strip().lower(), str(sent.resolve()).lower())


if __name__ == '__main__':
    unittest.main()
