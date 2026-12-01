#!/usr/bin/env python3
"""On-demand software provisioning and verified plugin setup for an SSH user.

No daemon restart is needed. Install recipes are owned by MSAM; repository
metadata can name dependencies but cannot supply package-manager commands.
"""
import argparse
import base64
import hashlib
import io
import importlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor

HOME_DIR = Path.home()
STATE = HOME_DIR / '.local/libexec/msam-host-software'
SYSTEM = {'Darwin': 'macos', 'Windows': 'windows', 'Linux': 'linux'}.get(platform.system(), 'unknown')
AGENTS = {
    'codex': ('codex', 'https://chatgpt.com/codex/install'),
    'claude': ('claude', 'https://claude.ai/install'),
    'antigravity': ('agy', 'https://antigravity.google/cli/install'),
}


def environment():
    env = os.environ.copy()
    paths = [HOME_DIR / '.local/bin', HOME_DIR / '.cargo/bin', HOME_DIR / '.herdr/bin',
             HOME_DIR / '.bun/bin', HOME_DIR / '.local/share/pnpm',
             Path('/opt/homebrew/bin'), Path('/usr/local/bin')]
    if SYSTEM == 'windows':
        paths += [HOME_DIR / 'AppData/Local/agy/bin', HOME_DIR / 'AppData/Roaming/npm',
                  Path('C:/Program Files/nodejs'), Path('C:/Program Files/Go/bin'),
                  Path('C:/Program Files/Git/cmd')]
    env['PATH'] = os.pathsep.join(map(str, paths)) + os.pathsep + env.get('PATH', '')
    env['GIT_TERMINAL_PROMPT'] = '0'
    env['GCM_INTERACTIVE'] = 'Never'
    return env


def executable(name):
    return shutil.which(name, path=environment()['PATH'])


def run(args, timeout=120, check=True):
    # cmd wrappers (npm, pnpm) need cmd.exe on Windows; all arguments are
    # app-owned tool/package names or validated repository identifiers.
    if SYSTEM == 'windows' and str(args[0]).lower().endswith(('.cmd', '.bat')):
        quoted = ' '.join("'" + str(value).replace("'", "''") + "'" for value in args)
        script = "$ErrorActionPreference='Stop'; & " + quoted + '; exit $LASTEXITCODE'
        args = ['powershell.exe', '-NoProfile', '-NonInteractive', '-EncodedCommand',
                base64.b64encode(script.encode('utf-16le')).decode('ascii')]
    result = subprocess.run(args, env=environment(), stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, errors='replace', timeout=timeout)
    if check and result.returncode:
        raise RuntimeError(result.stdout[-4000:] or '{} exited {}'.format(args[0], result.returncode))
    return result


def download(url, limit=32 * 1024 * 1024):
    request = urllib.request.Request(url, headers={'User-Agent': 'MSAM-Host-Software/1.0'})
    with urllib.request.urlopen(request, timeout=45) as response:
        if urllib.parse.urlparse(response.url).scheme != 'https':
            raise RuntimeError('Refusing an insecure download redirect')
        data = response.read(limit + 1)
    if len(data) > limit:
        raise RuntimeError('Download exceeded its size limit')
    return data


def toml_module():
    try:
        import tomllib
        return tomllib
    except ImportError:
        pass
    deps = STATE / 'tomli-2.2.1'
    sys.path.insert(0, str(deps))
    try:
        import tomli
        return tomli
    except ImportError:
        # Apple Python 3.9 has no tomllib/pip. Bootstrap the small pure-Python
        # parser from its pinned PyPI wheel, checking the published SHA-256.
        info = json.loads(download('https://pypi.org/pypi/tomli/2.2.1/json'))
        wheel = next(x for x in info['urls'] if x['filename'].endswith('py3-none-any.whl'))
        if urllib.parse.urlparse(wheel['url']).hostname != 'files.pythonhosted.org':
            raise RuntimeError('Unexpected TOML parser download host')
        data = download(wheel['url'])
        if hashlib.sha256(data).hexdigest() != wheel['digests']['sha256']:
            raise RuntimeError('TOML parser checksum mismatch')
        STATE.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=str(STATE)) as tmp:
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                for name in archive.namelist():
                    if name.startswith('/') or '..' in Path(name).parts:
                        raise RuntimeError('Invalid TOML parser archive')
                archive.extractall(tmp)
            try:
                Path(tmp).rename(deps)
            except FileExistsError:
                pass
        importlib.invalidate_caches()
        import tomli
        return tomli


def read_toml(path):
    return toml_module().loads(path.read_text(encoding='utf-8')) if path.exists() else {}


def sudo_prefix():
    if hasattr(os, 'geteuid') and os.geteuid() == 0:
        return []
    if executable('sudo') and run(['sudo', '-n', 'true'], check=False).returncode == 0:
        return ['sudo', '-n']
    raise RuntimeError('Installing system dependencies needs administrator access on this host. '
                       'Run the displayed package command in a host terminal, then retry.')


PACKAGES = {
    'apt-get': {'cc': 'build-essential', 'pkg-config': 'pkg-config', 'openssl-dev': 'libssl-dev',
                'node': 'nodejs', 'npm': 'npm', 'go': 'golang-go', 'python3': 'python3'},
    'dnf': {'cc': 'gcc gcc-c++ make', 'pkg-config': 'pkgconf-pkg-config', 'openssl-dev': 'openssl-devel',
            'node': 'nodejs', 'npm': 'npm', 'go': 'golang', 'python3': 'python3'},
    'apk': {'cc': 'build-base', 'pkg-config': 'pkgconf', 'openssl-dev': 'openssl-dev',
            'node': 'nodejs', 'npm': 'npm', 'go': 'go', 'python3': 'python3'},
    'pacman': {'cc': 'base-devel', 'pkg-config': 'pkgconf', 'openssl-dev': 'openssl',
               'node': 'nodejs', 'npm': 'npm', 'go': 'go', 'python3': 'python'},
    'brew': {'cc': 'llvm', 'pkg-config': 'pkgconf', 'openssl-dev': 'openssl@3', 'npm': 'node'},
}
TOOLS = {'git', 'curl', 'bash', 'unzip', 'tar', 'cargo', 'rustc', 'cc', 'pkg-config',
         'openssl-dev', 'node', 'npm', 'go', 'make', 'cmake', 'pnpm', 'yarn', 'bun', 'zig', 'python3'}


def package_install(tool):
    if SYSTEM == 'windows':
        packages = {'git': 'Git.Git', 'node': 'OpenJS.NodeJS.LTS', 'npm': 'OpenJS.NodeJS.LTS',
                    'go': 'GoLang.Go', 'cmake': 'Kitware.CMake', 'cargo': 'Rustlang.Rustup',
                    'rustc': 'Rustlang.Rustup', 'cc': 'Microsoft.VisualStudio.2022.BuildTools'}
        package = packages.get(tool)
        if not package or not executable('winget'):
            named = {'cc': 'the Visual Studio C++ build tools', 'cargo': 'Rust (rustup)', 'rustc': 'Rust (rustup)',
                     'git': 'Git for Windows', 'node': 'Node.js', 'npm': 'Node.js', 'go': 'Go'}.get(tool, tool)
            raise RuntimeError('Install {} on this Windows host, then retry. It cannot be installed from here: {}.'.format(
                named, 'winget has no package for it' if executable('winget') else 'this host has no winget'))
        args = ['winget', 'install', '--id', package, '--exact', '--silent',
                '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity']
        if tool == 'cc':
            args += ['--override', '--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended']
        run(args, timeout=2400)
        return
    manager = 'brew' if SYSTEM == 'macos' else next((x for x in ['apt-get', 'dnf', 'apk', 'pacman'] if executable(x)), None)
    if not manager or not executable(manager):
        raise RuntimeError('Install {} using the host package manager, then retry.'.format(tool))
    packages = PACKAGES[manager].get(tool, tool).split()
    if manager == 'brew':
        run([executable('brew'), 'install'] + packages, timeout=1800)
    else:
        try:
            prefix = sudo_prefix()
        except RuntimeError as error:
            raise RuntimeError('{} Required packages: {}.'.format(error, ' '.join(packages)))
        if manager == 'apt-get':
            run(prefix + ['apt-get', 'update'], timeout=300)
            run(prefix + ['env', 'DEBIAN_FRONTEND=noninteractive', 'apt-get', 'install', '-y'] + packages, timeout=1200)
        else:
            flags = {'dnf': ['install', '-y'], 'apk': ['add'], 'pacman': ['-S', '--needed', '--noconfirm']}[manager]
            run(prefix + [manager] + flags + packages, timeout=1200)


def has_tool(tool):
    if tool == 'openssl-dev':
        return bool(executable('pkg-config') and run([executable('pkg-config'), '--exists', 'openssl'], check=False).returncode == 0)
    if tool == 'cc' and SYSTEM == 'windows':
        vswhere = Path(os.environ.get('ProgramFiles(x86)', 'C:/Program Files (x86)')) / 'Microsoft Visual Studio/Installer/vswhere.exe'
        return vswhere.exists() and bool(run([str(vswhere), '-latest', '-products', '*', '-requires',
            'Microsoft.VisualStudio.Component.VC.Tools.x86.x64', '-property', 'installationPath'], check=False).stdout.strip())
    path = executable(tool)
    if not path:
        return False
    try:
        return run([path, 'version' if tool == 'go' else '--version'], timeout=20, check=False).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def installer_script(url, shell, args=()):
    data = download(url)
    if data.lstrip().lower().startswith((b'<!doctype html', b'<html')):
        raise RuntimeError('The download returned an HTML page instead of an installer')
    with tempfile.TemporaryDirectory(prefix='msam-install-') as tmp:
        target = Path(tmp) / ('install.ps1' if SYSTEM == 'windows' else 'install.sh')
        target.write_bytes(data)
        run(list(shell) + [str(target)] + list(args), timeout=1800)


def ensure_tools(tools):
    results = []
    for tool in dict.fromkeys(tools):
        if tool not in TOOLS:
            if executable(tool):
                results.append({'tool': tool, 'status': 'present'})
                continue
            raise RuntimeError('No supported automatic installer for dependency: ' + tool)
        present = has_tool(tool)
        if not present:
            print('Installing dependency: ' + tool, flush=True)
            if tool in ('cargo', 'rustc') and SYSTEM != 'windows':
                ensure_tools(['curl', 'cc'])
                installer_script('https://sh.rustup.rs', ['sh'], ['-y', '--profile', 'minimal', '--no-modify-path'])
            elif tool in ('pnpm', 'yarn'):
                ensure_tools(['node', 'npm'])
                run([executable('npm'), 'install', '--global', '--prefix', str(HOME_DIR / '.local'), tool], timeout=600)
            elif tool == 'bun' and SYSTEM != 'windows':
                ensure_tools(['bash', 'curl', 'unzip'])
                installer_script('https://bun.sh/install', ['bash'])
            else:
                package_install(tool)
            if not has_tool(tool):
                raise RuntimeError('{} was installed but its executable did not verify. Check the host PATH and retry.'.format(tool))
        results.append({'tool': tool, 'status': 'present' if present else 'installed'})
    return results


def agent_status(tool):
    name = AGENTS[tool][0]
    path = executable(name)
    if not path:
        return {'id': tool, 'installed': False, 'version': None, 'path': None, 'error': None}
    try:
        result = run([path, '--version'], timeout=30, check=False)
        version = re.search(r'\b\d+\.\d+(?:\.\d+)?(?:[-+][\w.-]+)?', result.stdout)
        if result.returncode == 0 and version:
            return {'id': tool, 'installed': True, 'version': version.group(), 'path': path, 'error': None}
        reason = result.stdout[-600:] or 'Version check failed'
    except (OSError, subprocess.TimeoutExpired) as error:
        reason = str(error)
    return {'id': tool, 'installed': False, 'version': None, 'path': path, 'error': reason}


def install_agent(tool):
    before = agent_status(tool)
    if before['installed']:
        return before
    if before['path']:
        raise RuntimeError('An existing {} installation failed verification at {}. Repair it before installing another copy. {}'.format(tool, before['path'], before['error']))
    if SYSTEM not in ('macos', 'linux', 'windows'):
        raise RuntimeError('Unsupported host platform: ' + SYSTEM)
    base = AGENTS[tool][1]
    if SYSTEM == 'windows':
        installer_script(base + '.ps1', ['powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File'])
    else:
        ensure_tools(['curl', 'bash', 'tar'])
        installer_script(base + '.sh', ['sh' if tool == 'codex' else 'bash'],
                         ['--skip-aliases'] if tool == 'antigravity' else [])
    after = agent_status(tool)
    if not after['installed']:
        raise RuntimeError('Installer finished but {} --version did not verify. {}'.format(AGENTS[tool][0], after['error'] or 'Executable not found.'))
    return after


def valid_source(source, ref):
    # owner/repo, then the folder that holds the plugin, if it is not the top one.
    # Herdr takes any number of folders; its marketplace lists plugins five down.
    parts = source.split('/')
    if not 2 <= len(parts) <= 12 or len(source) > 200 \
            or any(not re.fullmatch(r'[A-Za-z0-9_.-]+', p) or p in ('.', '..') for p in parts):
        raise ValueError('Invalid plugin repository')
    if ref and (not re.fullmatch(r'[A-Za-z0-9_./-]{1,100}', ref) or ref.startswith('-') or '..' in ref.split('/')):
        raise ValueError('Invalid plugin ref')


def source_location(source):
    """`owner/repo`, and the plugin's folder in it as a path prefix: '' or 'a/b/'."""
    parts = source.split('/')
    return '/'.join(parts[:2]), ''.join(part + '/' for part in parts[2:])


def missing_manifest(source):
    repository, prefix = source_location(source)
    return ('{} has no herdr-plugin.toml {}. If the plugin is kept in a folder of the repository, '
            'install it as {}/folder.').format(
                repository, 'in ' + prefix.rstrip('/') if prefix else 'at its top level', repository)


def github_metadata(source, ref=None):
    valid_source(source, ref)
    repository, prefix = source_location(source)
    api = 'https://api.github.com/repos/' + repository
    if not ref:
        ref = json.loads(download(api))['default_branch']
    commit = json.loads(download(api + '/commits/' + urllib.parse.quote(ref, safe='')))['sha']
    if not re.fullmatch('[0-9a-f]{40}', commit):
        raise RuntimeError('GitHub returned an invalid commit')
    base = 'https://raw.githubusercontent.com/' + repository + '/' + commit + '/' + prefix
    manifest = toml_module().loads(download(base + 'herdr-plugin.toml').decode('utf-8'))
    if SYSTEM not in manifest.get('platforms', ['linux', 'macos', 'windows']):
        raise RuntimeError('{} does not support {}.'.format(manifest.get('name', source), SYSTEM))
    files = {}
    for name in ['Cargo.toml', 'Cargo.lock', 'package.json', 'go.mod']:
        try:
            files[name] = download(base + name).decode('utf-8')
        except urllib.error.HTTPError as error:
            if error.code != 404:
                raise
    return manifest, files, commit


def plugin_metadata(source, ref=None):
    valid_source(source, ref)
    try:
        return github_metadata(source, ref)
    except urllib.error.HTTPError as error:
        if error.code not in (401, 403, 404, 429):
            raise
    # Reuse host Git credentials for private repositories and API rate limits.
    # A bare checkout reads metadata without running repository build scripts.
    ensure_tools(['git'])
    repository, prefix = source_location(source)
    url = 'https://github.com/' + repository + '.git'
    with tempfile.TemporaryDirectory(prefix='msam-plugin-check-') as tmp:
        git = [executable('git'), '-C', tmp]
        run(git + ['init', '--bare', '--quiet'])
        run(git + ['-c', 'core.hooksPath=', 'fetch', '--depth=1', '--quiet', url, ref or 'HEAD'], timeout=300)
        commit = run(git + ['rev-parse', 'FETCH_HEAD']).stdout.strip()
        shown = run(git + ['show', commit + ':' + prefix + 'herdr-plugin.toml'], check=False)
        if shown.returncode:
            # Git's own words for this ("fatal: path ... does not exist in <sha>")
            # do not say what to do about it.
            raise RuntimeError(missing_manifest(source))
        manifest = toml_module().loads(shown.stdout)
        if SYSTEM not in manifest.get('platforms', ['linux', 'macos', 'windows']):
            raise RuntimeError('{} does not support {}.'.format(manifest.get('name', source), SYSTEM))
        files = {}
        for name in ['Cargo.toml', 'Cargo.lock', 'package.json', 'go.mod']:
            result = run(git + ['show', commit + ':' + prefix + name], check=False)
            if result.returncode == 0:
                files[name] = result.stdout
        return manifest, files, commit


BUILD_TOOLS = {'cargo', 'rustc', 'go', 'npm', 'pnpm', 'yarn', 'bun', 'make', 'cmake', 'zig'}
SHELLS = {'python': 'python3', '/bin/sh': None, 'sh': None, 'powershell': None,
          'powershell.exe': None, 'pwsh': None, 'pwsh.exe': None, 'cmd': None, 'cmd.exe': None}


def plugin_commands(manifest, kinds):
    """The program each of the plugin's commands starts on this host, or None for one of its own files."""
    for kind in kinds:
        for item in manifest.get(kind, []):
            if SYSTEM not in item.get('platforms', [SYSTEM]):
                continue
            command = item.get('command', [])
            if command:
                name = command[0]
                yield None if name.startswith(('./', '.\\')) else SHELLS.get(name, Path(name).name)


def source_toolchain(files):
    """What compiling the plugin's source takes, going by the files its repository holds."""
    required = []
    if 'Cargo.toml' in files:
        required += ['cc', 'cargo', 'rustc']
        if 'openssl-sys' in files.get('Cargo.lock', ''):
            required += ['pkg-config', 'openssl-dev']
    if 'package.json' in files:
        package = json.loads(files['package.json'])
        required += ['node', 'npm']
        manager = package.get('packageManager', '').split('@')[0]
        if manager in ('pnpm', 'yarn', 'bun'):
            required.append(manager)
    if 'go.mod' in files:
        required.append('go')
    return required


def build_kind(manifest):
    """How the plugin is built on this host when Herdr installs it.

    'tool': a build step starts a build tool itself, so the toolchain is needed.
    'script': the build steps are scripts. A script decides for itself what it
    needs and commonly downloads a ready-made program, so the toolchain is only
    worth installing once such an install has failed.
    None: nothing is built here.
    """
    programs = list(plugin_commands(manifest, ['build']))
    if any(program in BUILD_TOOLS for program in programs):
        return 'tool'
    return 'script' if programs else None


def plugin_dependencies(manifest, files, toolchain=False):
    """What must be on the host before Herdr installs the plugin.

    The source toolchain is part of it when a build step calls a build tool, or
    when `toolchain` asks for it because a scripted build has already failed.
    """
    required = ['git'] + [program for program in plugin_commands(manifest, ['build', 'startup', 'actions']) if program]
    kind = build_kind(manifest)
    if kind == 'tool' or (kind == 'script' and toolchain):
        required += source_toolchain(files)
    return list(dict.fromkeys(required))


def deferred_toolchain(manifest, files):
    """The source toolchain a scripted build may turn out to need and this host lacks."""
    if build_kind(manifest) != 'script':
        return []
    return [tool for tool in dict.fromkeys(source_toolchain(files)) if not has_tool(tool)]


def plugin_tracking_path(plugin_id, source, commit):
    identity = json.dumps([plugin_id, source.lower(), commit.lower()]).encode()
    return STATE / 'plugin-refs' / (hashlib.sha256(identity).hexdigest() + '.json')


def remember_plugin_ref(plugin_id, source, commit, ref):
    # Keyed to the exact prepared install: an interrupted/failed installation
    # cannot change the ref used by the currently installed revision.
    path = plugin_tracking_path(plugin_id, source, commit)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as stream:
            temporary = stream.name
            json.dump({'trackingRef': ref}, stream)
        os.replace(temporary, path)
    finally:
        if temporary and os.path.exists(temporary):
            os.unlink(temporary)


def prepare_plugin(source, ref=None, tracking_ref=None, toolchain=False):
    valid_source(source, tracking_ref)
    manifest, files, commit = plugin_metadata(source, ref)
    dependencies = plugin_dependencies(manifest, files, toolchain)
    unsupported = [x for x in dependencies if x not in TOOLS and not executable(x)]
    if unsupported:
        raise RuntimeError('Install these plugin dependencies on the host before retrying: ' + ', '.join(unsupported))
    results = ensure_tools(dependencies)
    selected_ref = tracking_ref or (ref if ref and not re.fullmatch('[0-9a-fA-F]{40}', ref) else None)
    remember_plugin_ref(manifest['id'], source, commit, selected_ref)
    # Not installed yet: Herdr's install is tried without them first.
    deferred = [] if toolchain else deferred_toolchain(manifest, files)
    return {'source': source, 'ref': commit, 'pluginID': manifest['id'], 'dependencies': results,
            'deferred': deferred}


def herdr_json(args):
    binary = executable('herdr')
    if not binary:
        raise RuntimeError('Herdr is not installed on this host')
    text = run([binary] + args).stdout
    return json.loads(text[text.index('{'):])['result']


def remote_plugin_commit(source, ref=None):
    """Read upstream without installing tools or running plugin code."""
    valid_source(source, ref)
    repository = '/'.join(source.split('/')[:2])
    url = 'https://api.github.com/repos/' + repository + '/commits/' + urllib.parse.quote(ref or 'HEAD', safe='')
    try:
        commit = json.loads(download(url))['sha']
    except urllib.error.HTTPError as error:
        if error.code not in (401, 403, 404, 429) or not executable('git'):
            raise
        error.close()
        # Reuse existing host credentials for private repos/rate limits. Unlike
        # dependency preflight, a check must never install Git or clone/build code.
        if not ref:
            names = preference = ['HEAD']
        elif ref.startswith('refs/'):
            names = preference = [ref + '^{}', ref]
        else:
            names = preference = ['refs/heads/' + ref, 'refs/tags/' + ref + '^{}', 'refs/tags/' + ref, ref]
        output = run([executable('git'), 'ls-remote', '--exit-code',
                      'https://github.com/' + repository + '.git'] + names, timeout=45).stdout
        refs = {parts[1]: parts[0] for line in output.splitlines() if len(parts := line.split()) == 2}
        commit = next((refs[name] for name in preference if name in refs), '')
    if not isinstance(commit, str) or not re.fullmatch('[0-9a-fA-F]{40}', commit):
        raise RuntimeError('Upstream returned an invalid plugin revision')
    return commit.lower()


def plain_version(value):
    """A version fit to show as it is: short, and nothing but version characters."""
    if isinstance(value, str) and re.fullmatch(r'[0-9A-Za-z][0-9A-Za-z.+_-]{0,39}', value):
        return value
    return None


def remote_plugin_version(source, commit):
    """The version the plugin's manifest declares at `commit`, or None.

    Only for display: an update is offered by commit whether or not this works,
    so a private repository or a manifest that will not parse costs nothing.
    """
    try:
        repository, prefix = source_location(source)
        base = 'https://raw.githubusercontent.com/' + repository + '/' + commit + '/' + prefix
        manifest = toml_module().loads(download(base + 'herdr-plugin.toml').decode('utf-8'))
        return plain_version(manifest.get('version'))
    except Exception:
        return None


HERDR_STABLE_RELEASE = 'https://herdr.dev/latest.json'


def herdr_release():
    """The newest Herdr release for this host's update channel.

    Herdr reports what is installed and running, not whether something newer
    exists. `herdr update` reads the same list. A preview build is named by a
    build id rather than a version, so there is nothing to compare it with.
    """
    binary = executable('herdr')
    if not binary:
        raise RuntimeError('Herdr is not installed on this host')
    text = run([binary, 'status', '--json']).stdout
    status = json.JSONDecoder().raw_decode(text[text.index('{'):])[0]
    channel = (status.get('client') or {}).get('channel') or 'stable'
    if channel != 'stable':
        return {'channel': str(channel)[:40], 'latestVersion': None}
    version = json.loads(download(HERDR_STABLE_RELEASE)).get('version')
    if not isinstance(version, str) or not re.fullmatch(r'\d+(\.\d+){1,3}', version):
        raise RuntimeError("Herdr's release list did not name a version")
    return {'channel': 'stable', 'latestVersion': version}


def plugin_updates():
    plugins = herdr_json(['plugin', 'list', '--json'])['plugins']

    def check(plugin):
        origin = plugin.get('source')
        if not isinstance(origin, dict) or origin.get('kind') != 'github':
            return None
        result = {'pluginID': plugin['plugin_id'], 'source': '',
                  'installedCommit': origin.get('resolved_commit'), 'availableCommit': None,
                  'trackingRef': None, 'error': None,
                  'installedVersion': plain_version(plugin.get('version')), 'availableVersion': None}
        try:
            source = '/'.join([origin['owner'], origin['repo']] + ([origin['subdir']] if origin.get('subdir') else []))
            result['source'] = source
            installed = result['installedCommit']
            if not isinstance(installed, str) or not re.fullmatch('[0-9a-fA-F]{40}', installed):
                raise RuntimeError('The installed plugin revision is unknown. Reinstall it to enable update checks.')
            ref = origin.get('requested_ref')
            # Install the exact preflight SHA, but retain any selected branch/tag
            # separately. Older app installs with no saved ref follow default HEAD.
            if ref and re.fullmatch('[0-9a-fA-F]{40}', ref):
                path = plugin_tracking_path(plugin['plugin_id'], source, installed)
                ref = json.loads(path.read_text()).get('trackingRef') if path.is_file() else None
            result['trackingRef'] = ref
            valid_source(source, ref)
            result['installedCommit'] = installed.lower()
            result['availableCommit'] = remote_plugin_commit(source, ref)
            if result['availableCommit'] != result['installedCommit']:
                result['availableVersion'] = remote_plugin_version(source, result['availableCommit'])
        except Exception as error:
            result['error'] = str(error)
        return result

    with ThreadPoolExecutor(max_workers=4) as pool:
        return {'updates': [result for result in pool.map(check, plugins) if result is not None]}


def keybinding_state(config, plugin, action):
    """Verify postconditions, never a saved 'button was clicked' flag.

    Plugins may declare metadata.msam.actions.<id>.keybindings. Legacy Ferry
    uses its published binding contract. Unknown actions stay unverified.
    """
    checks = action.get('checks', [])
    if not checks and plugin == 'shadowfax.ferry' and action['id'] == 'install-keybindings':
        checks = [{'key': 'prefix+m', 'command': 'shadowfax.ferry.open'}]
    if not checks:
        return {'state': 'unverified', 'detail': 'This plugin does not declare a setup check.'}
    keys = config.get('keys', {})
    commands = keys.get('command', [])
    missing = []
    for check in checks:
        key, command = check['key'], check['command']
        occupied = [x for x in commands if x.get('key') == key]
        builtin = any(v == key or isinstance(v, list) and key in v for k, v in keys.items() if k not in ('command', 'prefix'))
        if builtin or len(occupied) > 1 or any(x.get('command') != command or x.get('type') != 'plugin_action' for x in occupied):
            return {'state': 'conflict', 'detail': key + ' is assigned to another command.'}
        if not occupied:
            missing.append(key)
    if missing:
        return {'state': 'missing', 'detail': ', '.join(missing) + ' is not configured.'}
    return {'state': 'ready', 'detail': 'Key bindings verified on this host.'}


def herdr_config_path():
    """Herdr's config file. On Windows it is under %APPDATA%, not ~/.config."""
    override = os.environ.get('HERDR_CONFIG_PATH', '').strip()
    if override:
        return Path(override)
    if SYSTEM == 'windows':
        return Path(os.environ.get('APPDATA') or str(HOME_DIR / 'AppData/Roaming')) / 'herdr/config.toml'
    return Path(os.environ.get('XDG_CONFIG_HOME') or str(HOME_DIR / '.config')) / 'herdr/config.toml'


FILE_VIEWER = 'herdr-file-viewer'
TRANSFER_MARKER = '# Added by MSAM'
# What the viewer starts for `O` on a Windows host. Kept to plain ASCII: Windows
# PowerShell reads a script without a byte order mark in the system code page.
WINDOWS_SEND_SCRIPT = r"""# msam-send -- queue a file for transfer to the iPad (AI Manager).
#
# Installed by AI Manager and set as the herdr-file-viewer plugin's `open`
# command, so pressing O on a file in the viewer queues it. The viewer passes
# the selected path as the last argument and starts no shell.
$folder = Join-Path $env:USERPROFILE '.msam'
[void][System.IO.Directory]::CreateDirectory($folder)
$utf8 = New-Object System.Text.UTF8Encoding($false)
foreach ($argument in $args) {
    try { $path = [System.IO.Path]::GetFullPath([string]$argument) } catch { continue }
    # Only a file that is there: the iPad can do nothing with a folder.
    if (-not [System.IO.File]::Exists($path)) { continue }
    [System.IO.File]::AppendAllText((Join-Path $folder 'outbox'), $path + "`n", $utf8)
}
"""


def file_viewer_bindings():
    # Herdr wants every action id unique, so the viewer's Windows actions carry a suffix.
    suffix = '-windows' if SYSTEM == 'windows' else ''
    return [{'key': 'prefix+f', 'command': FILE_VIEWER + '.open-file-viewer' + suffix},
            {'key': 'prefix+shift+f', 'command': FILE_VIEWER + '.open-file-viewer-tab' + suffix}]


def windows_send_script():
    return HOME_DIR / '.local/bin/msam-send.ps1'


def send_command():
    """The viewer's `open` value that queues a file for the iPad on this host."""
    if SYSTEM == 'windows':
        # The viewer splits this on spaces, keeps what is in double quotes together and starts no shell.
        return 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{}"'.format(windows_send_script())
    return 'msam-send'


def send_installed():
    return windows_send_script().is_file() if SYSTEM == 'windows' else bool(executable('msam-send'))


def file_viewer_config():
    """The viewer's own config file, in the folder Herdr gives the plugin."""
    lines = run([executable('herdr'), 'plugin', 'config-dir', FILE_VIEWER]).stdout.split('\n')
    directory = next((line.strip() for line in reversed(lines) if line.strip()), '')
    if not directory:
        raise RuntimeError('Herdr did not say where the file viewer keeps its config.')
    return Path(directory) / 'config.toml'


def transfer_state(config):
    """Whether pressing O in the file viewer sends the file to the iPad, checked on the host."""
    state = keybinding_state(config, FILE_VIEWER, {'id': 'msam-file-transfer', 'checks': file_viewer_bindings()})
    if state['state'] != 'ready':
        return state
    opened = read_toml(file_viewer_config()).get('open')
    if opened not in (None, send_command()):
        return {'state': 'conflict', 'detail': 'The file viewer has another open command configured.'}
    if opened is None or not send_installed():
        return {'state': 'missing', 'detail': 'File transfer command is not configured.'}
    return state


def toml_string(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'


def read_text(path):
    return path.read_bytes().decode('utf-8-sig') if path.is_file() else ''


def write_text(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + '.msam-new')
    temporary.write_bytes(text.encode('utf-8'))
    os.replace(str(temporary), str(path))


def setup_file_transfer():
    """Windows: bind the viewer's keys, install the send script and point `open` at it.

    Unix hosts are set up by the app with shell commands. Nothing a person chose
    is replaced: a key or an `open` command that is already taken is an error.
    """
    if SYSTEM != 'windows':
        raise RuntimeError('This setup step is for Windows hosts.')
    if not executable('herdr'):
        raise RuntimeError('Herdr is not installed on this host')
    toml = toml_module()

    path = herdr_config_path()
    text = read_text(path)
    config = toml.loads(text)
    state = keybinding_state(config, FILE_VIEWER, {'id': 'msam-file-transfer', 'checks': file_viewer_bindings()})
    if state['state'] == 'conflict':
        raise RuntimeError(state['detail'])
    bound = {(x.get('key'), x.get('command')) for x in config.get('keys', {}).get('command', [])}
    titles = ['open file viewer in split', 'open file viewer in tab']
    stanzas = ['[[keys.command]]\nkey = {}\ntype = "plugin_action"\ncommand = {}\ndescription = {}\n'.format(
                   toml_string(binding['key']), toml_string(binding['command']), toml_string(title))
               for binding, title in zip(file_viewer_bindings(), titles)
               if (binding['key'], binding['command']) not in bound]
    if stanzas:
        newline = '\r\n' if '\r\n' in text else '\n'
        added = '\n'.join([TRANSFER_MARKER + ': ' + FILE_VIEWER] + stanzas).replace('\n', newline)
        updated = text + ('' if not text or text.endswith('\n') else newline) + (newline if text else '') + added
        toml.loads(updated)  # never leave Herdr a config it cannot read
        write_text(path, updated)

    script = windows_send_script()
    script.parent.mkdir(parents=True, exist_ok=True)
    script.write_bytes(WINDOWS_SEND_SCRIPT.replace('\n', '\r\n').encode('ascii'))

    viewer = file_viewer_config()
    text = read_text(viewer)
    opened = toml.loads(text).get('open')
    if opened not in (None, send_command()):
        raise RuntimeError('The file viewer already has an open command, so it was left alone: ' + str(viewer))
    if opened is None:
        # At the top: a key written after a [table] header would belong to that table.
        newline = '\r\n' if '\r\n' in text else '\n'
        updated = (TRANSFER_MARKER + ': press O on a file in the viewer to send it to the iPad.' + newline
                   + 'open = ' + toml_string(send_command()) + newline + (newline if text else '') + text)
        toml.loads(updated)
        write_text(viewer, updated)

    # A server that is not running reads the config when it starts.
    run([executable('herdr'), 'server', 'reload-config'], timeout=30, check=False)
    return {'transfer': dict(transfer_state(toml.loads(read_text(path))),
                             keys='bound' if stanzas else 'already', configPath=str(viewer))}


# The one command the metrics collector runs as root on a Mac: its CPU's power
# comes from `powermetrics`, which is for root. The arguments are part of the
# sudo rule, so they must stay what `MAC_POWERMETRICS` in msam-metrics.py says.
POWERMETRICS = ['/usr/bin/powermetrics', '-n', '1', '-i', '100', '--samplers', 'cpu_power']
POWER_RULE_FILE = '/etc/sudoers.d/msam-powermetrics'


def power_rule(user, uid):
    # sudo also takes "#501" for an account, which needs no quoting whatever the name.
    who = user if re.fullmatch(r'[A-Za-z_][A-Za-z0-9_-]*', user or '') else '#{}'.format(uid)
    return '{} ALL=(root) NOPASSWD: {}'.format(who, ' '.join(POWERMETRICS))


def power_grant_command(user, uid):
    """A command for a terminal on this Mac: asks for an administrator's
    password, then lets `user` run the one power-reading command as root.

    The rule is checked before it is put in place: a file sudo cannot parse
    would stop sudo from working at all."""
    lines = ['# AI Manager: lets its host service read the CPU power figure.',
             '# Only this exact command. Delete this file to undo.',
             power_rule(user, uid)]
    script = '; '.join([
        'set -e',
        'rule=$(/usr/bin/mktemp /tmp/msam-sudoers.XXXXXX)',
        'trap \'/bin/rm -f "$rule"\' EXIT',
        'printf "%s\\n" {} > "$rule"'.format(' '.join(shlex.quote(line) for line in lines)),
        '/usr/sbin/visudo -cf "$rule" > /dev/null',
        '/usr/bin/install -o 0 -g 0 -m 0440 "$rule" ' + POWER_RULE_FILE,
        'echo "CPU power reading is allowed now. You can close this."',
    ])
    return 'sudo /bin/sh -c ' + shlex.quote(script)


def power_access():
    """Whether this host's CPU power can be read, and what would allow it.

    Nothing can give itself root: the rule needs an administrator's password
    once. So for `missing` the app runs `command` in a terminal, where the
    password is typed at sudo's own prompt."""
    if SYSTEM != 'macos' or not Path(POWERMETRICS[0]).exists() or not executable('sudo'):
        return {'power': {'state': 'unsupported', 'command': None}}
    if run(['sudo', '-n'] + POWERMETRICS, timeout=20, check=False).returncode == 0:
        return {'power': {'state': 'ready', 'command': None}}
    import getpass
    return {'power': {'state': 'missing', 'command': power_grant_command(getpass.getuser(), os.getuid())}}


def plugin_setup_status():
    plugins = herdr_json(['plugin', 'list', '--json']).get('plugins', [])
    config = read_toml(herdr_config_path())
    results = []
    for plugin in plugins:
        plugin_id = plugin['plugin_id']
        declarations = {}
        root = plugin.get('plugin_root')
        manifest = {}
        if root:
            manifest = read_toml(Path(root) / 'herdr-plugin.toml')
            declarations = manifest.get('metadata', {}).get('msam', {}).get('actions', {})
        actions = []
        for action in plugin.get('actions', []):
            if action.get('contexts'):
                continue
            declaration = declarations.get(action['id'], {})
            if 'keybind' not in (action['id'] + ' ' + action.get('title', '')).lower() and not declaration:
                continue
            check = dict(action, checks=declaration.get('keybindings', []))
            state = keybinding_state(config, plugin_id, check)
            if state['state'] == 'ready' and root:
                bindings = check.get('checks', [])
                if not bindings and plugin_id == 'shadowfax.ferry':
                    bindings = [{'command': 'shadowfax.ferry.open'}]
                for binding in bindings:
                    target_id = binding['command'][len(plugin_id) + 1:]
                    target = next((x for x in manifest.get('actions', []) if x.get('id') == target_id), {})
                    command = target.get('command', [])
                    if not command:
                        state = {'state': 'unverified', 'detail': 'The configured action is missing from the installed plugin.'}
                        break
                    binary = Path(root) / command[0] if command and command[0].startswith('./') else None
                    if (binary is not None and (not binary.is_file() or SYSTEM != 'windows' and not os.access(str(binary), os.X_OK))) or (binary is None and not executable(command[0])):
                        state = {'state': 'unverified', 'detail': 'The plugin executable is missing or cannot run. Reinstall the plugin.'}
                        break
            if not plugin.get('enabled', True):
                state = {'state': 'disabled', 'detail': 'Enable the plugin before configuring it.'}
            actions.append(dict(state, id=action['id']))
        if plugin_id == FILE_VIEWER:
            transfer = transfer_state(config)
            if not plugin.get('enabled', True):
                transfer = {'state': 'disabled', 'detail': 'Enable the plugin before configuring file transfer.'}
            actions.append(dict(transfer, id='msam-file-transfer'))
        results.append({'pluginID': plugin_id, 'actions': actions})
    return {'plugins': results}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('operation', choices=['agents', 'install-agent', 'prepare-plugin', 'plugin-status',
                                              'plugin-updates', 'herdr-release', 'file-transfer',
                                              'power-access'])
    parser.add_argument('target', nargs='?')
    parser.add_argument('--ref')
    parser.add_argument('--tracking-ref')
    parser.add_argument('--toolchain', action='store_true')
    args = parser.parse_args()
    try:
        if args.operation == 'agents':
            result = {'agents': [agent_status(tool) for tool in AGENTS]}
        elif args.operation == 'install-agent':
            if args.target not in AGENTS:
                raise ValueError('Unknown AI agent')
            result = {'agents': [install_agent(args.target)]}
        elif args.operation == 'prepare-plugin':
            result = prepare_plugin(args.target, args.ref, args.tracking_ref, args.toolchain)
        elif args.operation == 'plugin-updates':
            result = plugin_updates()
        elif args.operation == 'herdr-release':
            result = herdr_release()
        elif args.operation == 'file-transfer':
            result = setup_file_transfer()
        elif args.operation == 'power-access':
            result = power_access()
        else:
            result = plugin_setup_status()
        print('MSAM_SOFTWARE=' + json.dumps(result), flush=True)
    except Exception as error:
        print('MSAM_SOFTWARE=' + json.dumps({'error': str(error)}), flush=True)
        raise SystemExit(1)


if __name__ == '__main__':
    main()
