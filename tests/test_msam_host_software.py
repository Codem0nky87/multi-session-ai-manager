import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[1] / 'app/MultiSessionAIManager/Resources/msam-host-software.py'
spec = importlib.util.spec_from_file_location('software', SOURCE)
software = importlib.util.module_from_spec(spec)
spec.loader.exec_module(software)


class PluginUpdateTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        state = patch.object(software, 'STATE', Path(temporary.name))
        state.start()
        self.addCleanup(state.stop)

    def plugin(self, name='one', commit='a' * 40, ref=None, subdir=None):
        return {'plugin_id': name, 'source': {'kind': 'github', 'owner': 'owner', 'repo': name,
                'resolved_commit': commit, 'requested_ref': ref, 'subdir': subdir}}

    def check(self, plugins, remote='b' * 40):
        with patch.object(software, 'herdr_json', return_value={'plugins': plugins}), \
             patch.object(software, 'download', return_value=json.dumps({'sha': remote}).encode()), \
             patch.object(software, 'ensure_tools', side_effect=AssertionError('Checks must not install tools')):
            return software.plugin_updates()['updates']

    def test_changed_and_unchanged_revisions_are_distinguished(self):
        updates = self.check([self.plugin('old'), self.plugin('current', commit='b' * 40)])
        self.assertEqual(updates[0]['installedCommit'], 'a' * 40)
        self.assertEqual(updates[0]['availableCommit'], 'b' * 40)
        self.assertEqual(updates[1]['installedCommit'], updates[1]['availableCommit'])

    def test_exact_commits_used_by_app_installs_check_upstream_head(self):
        with patch.object(software, 'herdr_json', return_value={'plugins': [self.plugin(ref='a' * 40)]}), \
             patch.object(software, 'download', return_value=json.dumps({'sha': 'b' * 40}).encode()) as fetch:
            result = software.plugin_updates()['updates'][0]
        self.assertIsNone(result['trackingRef'])
        self.assertTrue(fetch.call_args_list[0].args[0].endswith('/commits/HEAD'))

    def test_named_ref_and_subdirectory_are_retained(self):
        with patch.object(software, 'herdr_json', return_value={'plugins': [self.plugin(ref='release/stable', subdir='viewer')]}), \
             patch.object(software, 'download', return_value=json.dumps({'sha': 'b' * 40}).encode()) as fetch:
            result = software.plugin_updates()['updates'][0]
        self.assertEqual(result['source'], 'owner/one/viewer')
        self.assertEqual(result['trackingRef'], 'release/stable')
        self.assertTrue(fetch.call_args_list[0].args[0].endswith('/commits/release%2Fstable'))

    def test_local_plugins_do_not_make_network_requests(self):
        with patch.object(software, 'herdr_json', return_value={'plugins': [{'plugin_id': 'local', 'source': {'kind': 'local'}}]}), \
             patch.object(software, 'download', side_effect=AssertionError('Local plugin')):
            self.assertEqual(software.plugin_updates(), {'updates': []})

    def test_one_repository_failure_does_not_hide_other_updates(self):
        def fetch(url):
            if '/bad/' in url:
                raise RuntimeError('Repository unavailable')
            return json.dumps({'sha': 'b' * 40}).encode()
        with patch.object(software, 'herdr_json', return_value={'plugins': [self.plugin('bad'), self.plugin('good')]}), \
             patch.object(software, 'download', side_effect=fetch):
            results = software.plugin_updates()['updates']
        self.assertIn('Repository unavailable', results[0]['error'])
        self.assertIsNone(results[0]['availableCommit'])
        self.assertEqual(results[1]['availableCommit'], 'b' * 40)

    def test_untrusted_source_and_unknown_installed_commit_are_not_updateable(self):
        invalid = self.plugin()
        invalid['source']['repo'] = '../bad'
        for plugin in [invalid, self.plugin(commit=None)]:
            with patch.object(software, 'herdr_json', return_value={'plugins': [plugin]}), \
                 patch.object(software, 'download', side_effect=AssertionError('Invalid input')):
                result = software.plugin_updates()['updates'][0]
            self.assertTrue(result['error'])
            self.assertIsNone(result['availableCommit'])

    def test_invalid_remote_revision_is_reported_as_an_error(self):
        result = self.check([self.plugin()], remote='bad; command')[0]
        self.assertTrue(result['error'])
        self.assertIsNone(result['availableCommit'])

    def test_hexadecimal_tag_names_are_not_treated_as_commit_pins(self):
        with patch.object(software, 'herdr_json', return_value={'plugins': [self.plugin(ref='deadbeef')]}), \
             patch.object(software, 'download', return_value=json.dumps({'sha': 'b' * 40}).encode()):
            self.assertEqual(software.plugin_updates()['updates'][0]['trackingRef'], 'deadbeef')

    def test_private_repository_and_rate_limit_fallback_reads_git_refs(self):
        for code in [403, 404, 429]:
            with self.subTest(code=code), \
                 patch.object(software, 'download', side_effect=software.urllib.error.HTTPError('url', code, 'unavailable', {}, None)), \
                 patch.object(software, 'executable', return_value='/bin/git'), \
                 patch.object(software, 'run', return_value=subprocess.CompletedProcess([], 0, stdout='b' * 40 + '\tHEAD\n')) as git:
                self.assertEqual(software.remote_plugin_commit('owner/repo'), 'b' * 40)
                self.assertIn('ls-remote', git.call_args.args[0])

    def test_annotated_tag_fallback_uses_the_commit_not_the_tag_object(self):
        output = 'a' * 40 + '\trefs/tags/v1\n' + 'b' * 40 + '\trefs/tags/v1^{}\n'
        for ref in ['v1', 'refs/tags/v1']:
            with self.subTest(ref=ref), \
                 patch.object(software, 'download', side_effect=software.urllib.error.HTTPError('url', 403, 'limited', {}, None)), \
                 patch.object(software, 'executable', return_value='/bin/git'), \
                 patch.object(software, 'run', return_value=subprocess.CompletedProcess([], 0, stdout=output)):
                self.assertEqual(software.remote_plugin_commit('owner/repo', ref), 'b' * 40)

    def test_named_ref_survives_installing_the_exact_preflight_commit(self):
        with patch.object(software, 'plugin_metadata', return_value=({'id': 'one'}, {}, 'b' * 40)), \
             patch.object(software, 'ensure_tools', return_value=[]):
            plan = software.prepare_plugin('owner/one', 'b' * 40, tracking_ref='release/stable')
        self.assertEqual(plan['ref'], 'b' * 40)
        result = self.check([self.plugin(commit='b' * 40, ref='b' * 40)], remote='c' * 40)[0]
        self.assertEqual(result['trackingRef'], 'release/stable')
        self.assertEqual(result['availableCommit'], 'c' * 40)
        # A failed install or a different revision/repository cannot inherit it.
        self.assertIsNone(self.check([self.plugin(ref='a' * 40)])[0]['trackingRef'])
        self.assertIsNone(self.check([self.plugin(name='other', commit='b' * 40, ref='b' * 40)])[0]['trackingRef'])

    def test_manual_named_ref_install_keeps_its_selection(self):
        with patch.object(software, 'plugin_metadata', return_value=({'id': 'one'}, {}, 'b' * 40)), \
             patch.object(software, 'ensure_tools', return_value=[]):
            software.prepare_plugin('owner/one', 'v1')
            self.assertEqual(self.check([self.plugin(commit='b' * 40, ref='b' * 40)])[0]['trackingRef'], 'v1')
            # Explicitly reinstalling the commit resets the earlier selection.
            software.prepare_plugin('owner/one', 'b' * 40)
            self.assertIsNone(self.check([self.plugin(commit='b' * 40, ref='b' * 40)])[0]['trackingRef'])


class PluginVersionTests(unittest.TestCase):
    """What the app shows next to Update: the installed version and the one upstream."""

    def plugin(self, version='1.17.0', commit='a' * 40, subdir=None):
        return {'plugin_id': 'viewer', 'version': version,
                'source': {'kind': 'github', 'owner': 'owner', 'repo': 'viewer', 'resolved_commit': commit,
                           'requested_ref': commit, 'subdir': subdir}}

    def check(self, plugin, manifest='version = "1.18.0"\n', remote='b' * 40):
        requested = []

        def fetch(url, *args, **kwargs):
            requested.append(url)
            if url.startswith('https://api.github.com/'):
                return json.dumps({'sha': remote}).encode()
            if isinstance(manifest, Exception):
                raise manifest
            return manifest.encode()

        with patch.object(software, 'herdr_json', return_value={'plugins': [plugin]}), \
             patch.object(software, 'download', side_effect=fetch), \
             patch.object(software, 'STATE', Path(tempfile.mkdtemp())):
            return software.plugin_updates()['updates'][0], requested

    def test_an_update_names_the_installed_and_the_upstream_version(self):
        result, requested = self.check(self.plugin())
        self.assertEqual(result['installedVersion'], '1.17.0')
        self.assertEqual(result['availableVersion'], '1.18.0')
        self.assertEqual(requested[-1],
                         'https://raw.githubusercontent.com/owner/viewer/' + 'b' * 40 + '/herdr-plugin.toml')

    def test_a_plugin_in_a_subfolder_reads_its_own_manifest(self):
        _, requested = self.check(self.plugin(subdir='viewer-plugin'))
        self.assertTrue(requested[-1].endswith('/' + 'b' * 40 + '/viewer-plugin/herdr-plugin.toml'))

    def test_a_plugin_several_folders_down_is_checked_like_any_other(self):
        # Herdr reports the folder as one path, and its marketplace lists plugins
        # that sit two and more folders down.
        result, requested = self.check(self.plugin(subdir='plugins/herdr'))
        self.assertIsNone(result['error'])
        self.assertEqual(result['source'], 'owner/viewer/plugins/herdr')
        self.assertEqual(result['availableVersion'], '1.18.0')
        self.assertTrue(requested[-1].endswith('/' + 'b' * 40 + '/plugins/herdr/herdr-plugin.toml'))

    def test_a_current_plugin_costs_no_manifest_request(self):
        result, requested = self.check(self.plugin(commit='b' * 40))
        self.assertEqual(len(requested), 1)
        self.assertEqual(result['installedVersion'], '1.17.0')
        self.assertIsNone(result['availableVersion'])

    def test_an_unreadable_upstream_manifest_still_offers_the_update(self):
        for manifest in [software.urllib.error.HTTPError('url', 404, 'missing', {}, None),
                         RuntimeError('network unreachable'), 'this is not = = toml', 'name = "no version"\n']:
            with self.subTest(manifest=str(manifest)[:30]):
                result, _ = self.check(self.plugin(), manifest=manifest)
                self.assertIsNone(result['availableVersion'])
                self.assertIsNone(result['error'])
                self.assertEqual(result['availableCommit'], 'b' * 40)

    def test_only_a_plain_version_string_is_passed_on(self):
        for manifest in ['version = 5\n', 'version = ""\n', 'version = "1.0 <b>bold</b>"\n',
                         'version = "' + '9' * 60 + '"\n']:
            with self.subTest(manifest=manifest[:30]):
                self.assertIsNone(self.check(self.plugin(), manifest=manifest)[0]['availableVersion'])
        self.assertEqual(self.check(self.plugin(), manifest='version = "2.0.0-rc.1+build5"\n')[0]['availableVersion'],
                         '2.0.0-rc.1+build5')

    def test_a_plugin_without_a_version_reports_none(self):
        plugin = self.plugin()
        del plugin['version']
        self.assertIsNone(self.check(plugin)[0]['installedVersion'])


class PluginFolderTests(unittest.TestCase):
    """A repository may keep its plugin in a folder, any number of folders down."""

    def github(self, manifest_path):
        """A public repository whose only manifest is at `manifest_path`."""
        def download(url, *args, **kwargs):
            if url == 'https://api.github.com/repos/owner/repo':
                return json.dumps({'default_branch': 'main'}).encode()
            if url == 'https://api.github.com/repos/owner/repo/commits/main':
                return json.dumps({'sha': 'c' * 40}).encode()
            if url == 'https://raw.githubusercontent.com/owner/repo/' + 'c' * 40 + '/' + manifest_path:
                return b'id = "browser"\nname = "Browser"\n'
            raise urllib.error.HTTPError(url, 404, 'Not Found', None, None)
        return download

    def test_the_manifest_is_read_from_the_folder_the_source_names(self):
        with patch.object(software, 'download', side_effect=self.github('plugins/herdr/herdr-plugin.toml')):
            manifest, files, commit = software.plugin_metadata('owner/repo/plugins/herdr')
        self.assertEqual(manifest['id'], 'browser')
        self.assertEqual(commit, 'c' * 40)
        self.assertEqual(files, {})

    def test_a_source_may_name_a_folder_several_levels_down(self):
        software.valid_source('owner/repo/plugins/herdr', None)
        software.valid_source('owner/repo/a/b/c/d/e', None)

    def test_a_folder_path_cannot_climb_out_or_carry_anything_but_names(self):
        endless = 'owner/repo/' + '/'.join(['x'] * 40)
        for source in ['owner/repo/a/../b', 'owner/repo//a', 'owner/repo/a/', 'owner/repo/a b', 'owner/repo/a;id', endless]:
            with self.assertRaises(ValueError, msg=source):
                software.valid_source(source, None)

    def test_a_repository_with_no_manifest_where_asked_says_where_a_plugin_can_be(self):
        # GitHub answers 404 for the manifest, as it does for a private repository,
        # so the check falls back to git, which finds the repository but no manifest.
        def run(args, timeout=120, check=True):
            if 'show' in args:
                result = subprocess.CompletedProcess(
                    args, 128, stdout="fatal: path 'herdr-plugin.toml' does not exist in '" + 'c' * 40 + "'\n")
                if check:
                    raise RuntimeError(result.stdout)
                return result
            return subprocess.CompletedProcess(args, 0, stdout='c' * 40 + '\n')

        with patch.object(software, 'download', side_effect=self.github('herdr-plugin/herdr-plugin.toml')), \
             patch.object(software, 'ensure_tools', return_value=[]), \
             patch.object(software, 'executable', return_value='/usr/bin/git'), \
             patch.object(software, 'run', side_effect=run):
            with self.assertRaises(RuntimeError) as raised:
                software.plugin_metadata('owner/repo')
        message = str(raised.exception)
        self.assertIn('owner/repo has no herdr-plugin.toml at its top level', message)
        self.assertIn('owner/repo/folder', message)
        self.assertNotIn('fatal:', message)


class HerdrReleaseTests(unittest.TestCase):
    """Whether Herdr itself has a newer release than the one installed on the host."""

    def release(self, status, manifest='{"version": "0.9.5", "notes": "…"}'):
        requested = []

        def fetch(url, *args, **kwargs):
            requested.append(url)
            return manifest.encode()

        with patch.object(software, 'executable', return_value='/usr/bin/herdr'), \
             patch.object(software, 'run', return_value=subprocess.CompletedProcess([], 0, stdout=status)) as herdr, \
             patch.object(software, 'download', side_effect=fetch):
            result = software.herdr_release()
        self.assertEqual(herdr.call_args.args[0], ['/usr/bin/herdr', 'status', '--json'])
        return result, requested

    def test_the_stable_channel_reports_the_latest_release(self):
        result, requested = self.release('{"client": {"version": "0.9.4", "channel": "stable"}}')
        self.assertEqual(result, {'channel': 'stable', 'latestVersion': '0.9.5'})
        self.assertEqual(requested, ['https://herdr.dev/latest.json'])

    def test_text_around_the_status_does_not_hide_it(self):
        result, _ = self.release('warning: slow start\n{"client": {"channel": "stable"}}\ntrailing note\n')
        self.assertEqual(result['latestVersion'], '0.9.5')

    def test_an_older_herdr_that_names_no_channel_is_on_stable(self):
        result, requested = self.release('{"client": {"version": "0.8.2"}}')
        self.assertEqual(result, {'channel': 'stable', 'latestVersion': '0.9.5'})

    def test_a_preview_build_has_no_release_to_compare_with(self):
        result, requested = self.release('{"client": {"version": "0.9.4", "channel": "preview"}}')
        self.assertEqual(result, {'channel': 'preview', 'latestVersion': None})
        self.assertEqual(requested, [])

    def test_a_release_list_without_a_plain_version_is_an_error(self):
        for manifest in ['{}', '{"version": 9}', '{"version": "0.9.5; rm -rf ~"}', '{"version": "latest"}', 'not json']:
            with self.subTest(manifest=manifest), self.assertRaises(Exception):
                self.release('{"client": {"channel": "stable"}}', manifest=manifest)

    def test_a_host_without_herdr_says_so(self):
        with patch.object(software, 'executable', return_value=None), \
             patch.object(software, 'download', side_effect=AssertionError('nothing to compare with')):
            with self.assertRaisesRegex(RuntimeError, 'not installed'):
                software.herdr_release()

    def test_the_command_line_offers_the_check(self):
        import contextlib
        import io
        output = io.StringIO()
        with patch.object(software, 'herdr_release', return_value={'channel': 'stable', 'latestVersion': '0.9.5'}), \
             patch.object(software.sys, 'argv', ['software.py', 'herdr-release']), \
             contextlib.redirect_stdout(output):
            software.main()
        self.assertEqual(output.getvalue().strip(), 'MSAM_SOFTWARE={"channel": "stable", "latestVersion": "0.9.5"}')


class SoftwareTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        state = patch.object(software, 'STATE', Path(temporary.name))
        state.start()
        self.addCleanup(state.stop)

    def test_rust_plugin_prerequisites_are_checked_before_build(self):
        manifest = {'build': [{'command': ['cargo', 'build', '--release']}]}
        required = software.plugin_dependencies(manifest, {'Cargo.toml': '', 'Cargo.lock': 'openssl-sys'})
        for tool in ['git', 'cargo', 'rustc', 'cc', 'pkg-config', 'openssl-dev']:
            self.assertIn(tool, required)

    def test_platform_builds_do_not_install_foreign_tools(self):
        manifest = {'build': [{'platforms': ['windows'], 'command': ['windows-only-builder']},
                              {'platforms': ['linux'], 'command': ['npm', 'run', 'build']}]}
        with patch.object(software, 'SYSTEM', 'linux'):
            self.assertEqual(software.plugin_dependencies(manifest, {}), ['git', 'npm'])

    def test_missing_dependencies_installed_once_and_rechecked(self):
        with patch.object(software, 'has_tool', side_effect=[True, False, True]) as probe, \
             patch.object(software, 'package_install') as install:
            result = software.ensure_tools(['git', 'make', 'make'])
        install.assert_called_once_with('make')
        self.assertEqual(probe.call_count, 3)
        self.assertEqual(result[-1]['status'], 'installed')

    def test_dependency_install_without_a_working_tool_fails(self):
        with patch.object(software, 'has_tool', return_value=False), patch.object(software, 'package_install'):
            with self.assertRaisesRegex(RuntimeError, 'did not verify'):
                software.ensure_tools(['make'])

    def test_unknown_dependency_blocks_before_any_install(self):
        with patch.object(software, 'plugin_metadata', return_value=({'id': 'p', 'build': [{'command': ['unknown-tool']}]}, {}, 'a'*40)), \
             patch.object(software, 'ensure_tools') as install:
            with self.assertRaisesRegex(RuntimeError, 'unknown-tool'):
                software.prepare_plugin('owner/plugin')
            install.assert_not_called()

    def test_preflight_returns_exact_revision_and_plugin_identity(self):
        with patch.object(software, 'plugin_metadata', return_value=({'id': 'ferry'}, {}, 'a'*40)), \
             patch.object(software, 'ensure_tools', return_value=[{'tool': 'git', 'status': 'present'}]):
            result = software.prepare_plugin('owner/ferry', 'release')
        self.assertEqual(result['ref'], 'a'*40)
        self.assertEqual(result['pluginID'], 'ferry')

    def test_invalid_sources_and_refs_cannot_escape_repository(self):
        for source, ref in [('a/../b', None), ('a/b', '--upload-pack=evil'), ('a/b', '../secret'), ('a/$(id)', None)]:
            with self.assertRaises(ValueError):
                software.valid_source(source, ref)

    def test_healthy_cli_install_is_idempotent(self):
        status = {'id': 'codex', 'installed': True, 'version': '1.0', 'path': '/bin/codex'}
        with patch.object(software, 'agent_status', return_value=status), patch.object(software, 'installer_script') as install:
            self.assertEqual(software.install_agent('codex'), status)
            install.assert_not_called()

    def test_failed_version_probe_is_not_marked_installed(self):
        result = subprocess.CompletedProcess([], 1, stdout='broken 1.0.0')
        with patch.object(software, 'executable', return_value='/bin/codex'), patch.object(software, 'run', return_value=result):
            self.assertFalse(software.agent_status('codex')['installed'])

    def test_successful_installer_still_requires_version_verification(self):
        status = {'installed': False, 'path': None, 'error': None}
        with patch.object(software, 'agent_status', return_value=status), patch.object(software, 'ensure_tools'), \
             patch.object(software, 'installer_script'), patch.object(software, 'SYSTEM', 'linux'):
            with self.assertRaisesRegex(RuntimeError, 'did not verify'):
                software.install_agent('claude')

    def ferry(self, config):
        return software.keybinding_state(config, 'shadowfax.ferry', {'id': 'install-keybindings'})['state']

    def test_ferry_becomes_ready_only_after_correct_binding_exists(self):
        self.assertEqual(self.ferry({}), 'missing')
        binding = {'key': 'prefix+m', 'type': 'plugin_action', 'command': 'shadowfax.ferry.open'}
        config = {'keys': {'command': [binding]}}
        self.assertEqual(self.ferry(config), 'ready')
        config['keys']['command'] = []
        self.assertEqual(self.ferry(config), 'missing')

    def test_wrong_type_and_custom_or_builtin_key_conflicts_are_detected(self):
        for binding in [{'key': 'prefix+m', 'type': 'shell', 'command': 'shadowfax.ferry.open'},
                        {'key': 'prefix+m', 'type': 'plugin_action', 'command': 'another.plugin'}]:
            self.assertEqual(self.ferry({'keys': {'command': [binding]}}), 'conflict')
        self.assertEqual(self.ferry({'keys': {'new_tab': ['prefix+m']}}), 'conflict')

    def test_unknown_actions_are_unverified_not_actionable(self):
        result = software.keybinding_state({}, 'plugin', {'id': 'setup'})
        self.assertEqual(result['state'], 'unverified')

    def test_declared_checks_are_dynamic_for_other_plugins(self):
        action = {'id': 'setup', 'checks': [{'key': 'prefix+a', 'command': 'example.open'}]}
        config = {'keys': {'command': [{'key': 'prefix+a', 'type': 'plugin_action', 'command': 'example.open'}]}}
        self.assertEqual(software.keybinding_state({}, 'example', action)['state'], 'missing')
        self.assertEqual(software.keybinding_state(config, 'example', action)['state'], 'ready')

    def test_all_binding_conflicts_are_checked_before_offering_setup(self):
        action = {'id': 'setup', 'checks': [{'key': 'prefix+a', 'command': 'example.a'},
                                          {'key': 'prefix+b', 'command': 'example.b'}]}
        config = {'keys': {'command': [{'key': 'prefix+b', 'type': 'plugin_action', 'command': 'other'}]}}
        self.assertEqual(software.keybinding_state(config, 'example', action)['state'], 'conflict')

    def test_duplicate_bindings_are_not_marked_ready(self):
        binding = {'key': 'prefix+m', 'type': 'plugin_action', 'command': 'shadowfax.ferry.open'}
        self.assertEqual(self.ferry({'keys': {'command': [binding, binding]}}), 'conflict')

    def test_config_parse_does_not_treat_comments_as_installed_bindings(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'config.toml'
            path.write_text('# command = "shadowfax.ferry.open"\n# key = "prefix+m"\n')
            self.assertEqual(self.ferry(software.read_toml(path)), 'missing')
            path.write_text('keys = [invalid')
            with self.assertRaises(ValueError):
                software.read_toml(path)

    def test_configured_binding_with_missing_plugin_binary_is_unverified(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / 'config.toml'
            config.write_text('[[keys.command]]\nkey="prefix+m"\ntype="plugin_action"\ncommand="shadowfax.ferry.open"\n')
            (root / 'herdr-plugin.toml').write_text('[[actions]]\nid="open"\ncommand=["./missing-ferry", "open"]\n')
            plugin = {'plugin_id': 'shadowfax.ferry', 'plugin_root': str(root), 'enabled': True,
                      'actions': [{'id': 'install-keybindings', 'title': 'Install Ferry keybinding'}]}
            with patch.dict(os.environ, {'HERDR_CONFIG_PATH': str(config)}), \
                 patch.object(software, 'herdr_json', return_value={'plugins': [plugin]}):
                status = software.plugin_setup_status()['plugins'][0]['actions'][0]
                self.assertEqual(status['state'], 'unverified')
                self.assertIn('executable', status['detail'])


class ScriptedBuildTests(unittest.TestCase):
    """A plugin that builds with a script of its own is not held up for a compiler."""

    # The shape of a plugin written in Rust that downloads a ready-made program.
    MANIFEST = {'id': 'viewer',
                'build': [{'platforms': ['linux', 'macos'], 'command': ['/bin/sh', 'scripts/fetch-or-build.sh']},
                          {'platforms': ['windows'], 'command': ['powershell', '-File', 'scripts/fetch-or-build.ps1']}],
                'actions': [{'id': 'open', 'platforms': ['linux', 'macos'], 'command': ['bash', 'scripts/open.sh']},
                            {'id': 'open-windows', 'platforms': ['windows'], 'command': ['powershell', '-Command', 'x']}]}
    FILES = {'Cargo.toml': '', 'Cargo.lock': ''}

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        state = patch.object(software, 'STATE', Path(temporary.name))
        state.start()
        self.addCleanup(state.stop)

    def test_a_windows_host_is_asked_for_git_and_nothing_else(self):
        with patch.object(software, 'SYSTEM', 'windows'):
            self.assertEqual(software.plugin_dependencies(self.MANIFEST, self.FILES), ['git'])

    def test_a_unix_host_is_asked_for_what_the_commands_name(self):
        with patch.object(software, 'SYSTEM', 'linux'):
            self.assertEqual(software.plugin_dependencies(self.MANIFEST, self.FILES), ['git', 'bash'])

    def test_the_toolchain_is_part_of_it_once_asked_for(self):
        with patch.object(software, 'SYSTEM', 'windows'):
            self.assertEqual(software.plugin_dependencies(self.MANIFEST, self.FILES, toolchain=True),
                             ['git', 'cc', 'cargo', 'rustc'])

    def test_only_the_missing_part_of_the_toolchain_is_deferred(self):
        with patch.object(software, 'SYSTEM', 'windows'), \
             patch.object(software, 'has_tool', side_effect=lambda tool: tool == 'cc'):
            self.assertEqual(software.deferred_toolchain(self.MANIFEST, self.FILES), ['cargo', 'rustc'])

    def test_a_build_step_that_calls_the_build_tool_still_needs_it_first(self):
        manifest = {'build': [{'command': ['cargo', 'build', '--release']}]}
        self.assertEqual(software.build_kind(manifest), 'tool')
        self.assertIn('cc', software.plugin_dependencies(manifest, self.FILES))
        with patch.object(software, 'has_tool', return_value=False):
            self.assertEqual(software.deferred_toolchain(manifest, self.FILES), [])

    def test_a_plugin_that_builds_nothing_needs_no_toolchain_at_all(self):
        manifest = {'actions': [{'id': 'open', 'command': ['./open']}]}
        self.assertEqual(software.plugin_dependencies(manifest, self.FILES), ['git'])
        self.assertEqual(software.plugin_dependencies(manifest, self.FILES, toolchain=True), ['git'])
        with patch.object(software, 'has_tool', return_value=False):
            self.assertEqual(software.deferred_toolchain(manifest, self.FILES), [])

    def prepare(self, **arguments):
        with patch.object(software, 'SYSTEM', 'windows'), \
             patch.object(software, 'plugin_metadata', return_value=(self.MANIFEST, self.FILES, 'a' * 40)), \
             patch.object(software, 'has_tool', side_effect=lambda tool: tool == 'git'), \
             patch.object(software, 'package_install', side_effect=RuntimeError('no installer')) as install:
            try:
                return software.prepare_plugin('owner/viewer', **arguments), install
            except RuntimeError as error:
                return error, install

    def test_preparing_installs_no_compiler_and_says_what_it_left_out(self):
        result, install = self.prepare()
        install.assert_not_called()
        self.assertEqual(result['deferred'], ['cc', 'cargo', 'rustc'])
        self.assertEqual([x['tool'] for x in result['dependencies']], ['git'])

    def test_preparing_with_the_toolchain_installs_it(self):
        result, install = self.prepare(toolchain=True)
        install.assert_called_once_with('cc')
        self.assertIsInstance(result, RuntimeError)

    def test_the_command_line_passes_the_toolchain_request_on(self):
        with patch.object(software, 'prepare_plugin', return_value={'ok': True}) as prepare, \
             patch('sys.argv', ['software.py', 'prepare-plugin', 'owner/viewer', '--ref', 'main', '--toolchain']), \
             patch('builtins.print'):
            software.main()
        prepare.assert_called_once_with('owner/viewer', 'main', None, True)

    def test_a_windows_host_without_winget_is_told_what_to_install(self):
        with patch.object(software, 'SYSTEM', 'windows'), patch.object(software, 'executable', return_value=None):
            with self.assertRaisesRegex(RuntimeError, 'Visual Studio C\\+\\+ build tools.*no winget'):
                software.package_install('cc')


class WindowsFileTransferTests(unittest.TestCase):
    """Setting up host to iPad transfer on a Windows host, run here with Windows' rules."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name) / 'home'
        self.herdr = self.home / 'AppData/Roaming/herdr/config.toml'
        self.viewer = self.home / 'plugin-config/herdr-file-viewer/config.toml'
        self.commands = []

        def run(args, timeout=120, check=True):
            self.commands.append([str(x) for x in args[1:]])
            output = str(self.viewer.parent) + '\n' if 'config-dir' in args else ''
            return subprocess.CompletedProcess(args, 0, stdout=output)

        for target, value in [('SYSTEM', 'windows'), ('HOME_DIR', self.home), ('STATE', self.home / 'state'),
                              ('run', run), ('executable', lambda name: 'herdr.exe' if name == 'herdr' else None)]:
            patcher = patch.object(software, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        environment = patch.dict(os.environ, {'APPDATA': str(self.home / 'AppData/Roaming')})
        environment.start()
        self.addCleanup(environment.stop)
        os.environ.pop('HERDR_CONFIG_PATH', None)

    def state(self):
        plugin = {'plugin_id': 'herdr-file-viewer', 'enabled': True, 'actions': []}
        with patch.object(software, 'herdr_json', return_value={'plugins': [plugin]}):
            return software.plugin_setup_status()['plugins'][0]['actions'][0]

    def test_herdr_keeps_its_config_under_appdata_on_windows(self):
        self.assertEqual(software.herdr_config_path(), self.herdr)
        with patch.dict(os.environ, {'HERDR_CONFIG_PATH': '/elsewhere/config.toml'}):
            self.assertEqual(software.herdr_config_path(), Path('/elsewhere/config.toml'))
        with patch.object(software, 'SYSTEM', 'linux'), patch.dict(os.environ, {'XDG_CONFIG_HOME': ''}):
            self.assertEqual(software.herdr_config_path(), self.home / '.config/herdr/config.toml')

    def test_setup_is_offered_and_no_longer_refused(self):
        status = self.state()
        self.assertEqual(status['id'], 'msam-file-transfer')
        self.assertEqual(status['state'], 'missing')

    def test_setup_binds_the_windows_actions_and_points_the_viewer_at_the_script(self):
        result = software.setup_file_transfer()['transfer']
        self.assertEqual(result['state'], 'ready')
        self.assertEqual(result['configPath'], str(self.viewer))
        keys = software.read_toml(self.herdr)['keys']['command']
        self.assertEqual([(x['key'], x['type'], x['command']) for x in keys],
                         [('prefix+f', 'plugin_action', 'herdr-file-viewer.open-file-viewer-windows'),
                          ('prefix+shift+f', 'plugin_action', 'herdr-file-viewer.open-file-viewer-tab-windows')])
        script = self.home / '.local/bin/msam-send.ps1'
        self.assertIn(b"AppendAllText", script.read_bytes())
        self.assertEqual(software.read_toml(self.viewer)['open'],
                         'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{}"'.format(script))
        self.assertIn(['server', 'reload-config'], self.commands)
        self.assertEqual(self.state()['state'], 'ready')

    def test_running_it_again_changes_nothing(self):
        software.setup_file_transfer()
        before = self.herdr.read_bytes(), self.viewer.read_bytes()
        self.assertEqual(software.setup_file_transfer()['transfer']['keys'], 'already')
        self.assertEqual((self.herdr.read_bytes(), self.viewer.read_bytes()), before)

    def test_what_is_already_in_the_configs_is_kept(self):
        self.herdr.parent.mkdir(parents=True)
        self.herdr.write_bytes(b'onboarding = false\r\n\r\n[ui]\r\nsidebar_width = 30')
        self.viewer.parent.mkdir(parents=True)
        self.viewer.write_text('hide_dotfiles = true\n\n[keys]\nquit = "q"\n')
        self.assertEqual(software.setup_file_transfer()['transfer']['state'], 'ready')
        herdr = software.read_toml(self.herdr)
        self.assertEqual((herdr['onboarding'], herdr['ui']['sidebar_width'], len(herdr['keys']['command'])), (False, 30, 2))
        # The file had Windows line ends and keeps them throughout.
        self.assertNotIn(b'\n', self.herdr.read_bytes().replace(b'\r\n', b''))
        viewer = software.read_toml(self.viewer)
        # `open` is a key of the file itself, not of the [keys] table it ends with.
        self.assertEqual((viewer['hide_dotfiles'], viewer['keys']), (True, {'quit': 'q'}))
        self.assertTrue(viewer['open'].startswith('powershell.exe '))

    def test_a_key_someone_bound_to_something_else_is_left_alone(self):
        self.herdr.parent.mkdir(parents=True)
        original = '[[keys.command]]\nkey = "prefix+f"\ntype = "shell"\ncommand = "fzf"\n'
        self.herdr.write_text(original)
        self.assertEqual(self.state()['state'], 'conflict')
        with self.assertRaisesRegex(RuntimeError, 'prefix\\+f is assigned to another command'):
            software.setup_file_transfer()
        self.assertEqual(self.herdr.read_text(), original)
        self.assertFalse(self.viewer.exists())

    def test_an_open_command_someone_chose_is_left_alone(self):
        self.viewer.parent.mkdir(parents=True)
        self.viewer.write_text('open = "notepad.exe"\n')
        with self.assertRaisesRegex(RuntimeError, 'already has an open command'):
            software.setup_file_transfer()
        self.assertEqual(self.viewer.read_text(), 'open = "notepad.exe"\n')
        self.assertEqual(self.state()['state'], 'conflict')

    def test_a_config_herdr_could_not_read_afterwards_is_not_written(self):
        self.herdr.parent.mkdir(parents=True)
        original = 'keys = { command = [] }\n'  # an inline table cannot be added to
        self.herdr.write_text(original)
        with self.assertRaises(Exception):
            software.setup_file_transfer()
        self.assertEqual(self.herdr.read_text(), original)

    def test_a_disabled_viewer_is_not_set_up(self):
        plugin = {'plugin_id': 'herdr-file-viewer', 'enabled': False, 'actions': []}
        with patch.object(software, 'herdr_json', return_value={'plugins': [plugin]}):
            self.assertEqual(software.plugin_setup_status()['plugins'][0]['actions'][0]['state'], 'disabled')

    def test_a_unix_host_is_not_set_up_this_way(self):
        with patch.object(software, 'SYSTEM', 'linux'):
            with self.assertRaisesRegex(RuntimeError, 'Windows'):
                software.setup_file_transfer()
            self.assertEqual(software.send_command(), 'msam-send')
            self.assertEqual(software.file_viewer_bindings()[0]['command'], 'herdr-file-viewer.open-file-viewer')

    def test_the_send_script_is_plain_ascii(self):
        # Windows PowerShell reads a script without a byte order mark in the system code page.
        software.WINDOWS_SEND_SCRIPT.encode('ascii')


class PowerAccessTests(unittest.TestCase):
    """A Mac gives its CPU's power only to root. The app can have an administrator
    allow that one command; nothing can add the rule without their password."""

    def access(self, system='macos', sudo_exit=1):
        ran = []

        def run(args, timeout=120, check=True):
            ran.append(args)
            return subprocess.CompletedProcess(args, sudo_exit, '')

        with patch.object(software, 'SYSTEM', system), patch.object(software, 'run', side_effect=run), \
                patch.object(software, 'executable', return_value='/usr/bin/sudo'), \
                patch.object(software.Path, 'exists', return_value=True), \
                patch('getpass.getuser', return_value='casey'), patch.object(software.os, 'getuid', return_value=501):
            return software.power_access()['power'], ran

    def test_other_systems_have_nothing_to_allow(self):
        for system in ('linux', 'windows'):
            access, ran = self.access(system=system)
            self.assertEqual(access, {'state': 'unsupported', 'command': None})
            self.assertEqual(ran, [], 'sudo is not asked there')

    def test_a_mac_whose_sudo_already_allows_it_is_ready(self):
        access, ran = self.access(sudo_exit=0)
        self.assertEqual(access, {'state': 'ready', 'command': None})
        self.assertEqual(ran, [['sudo', '-n', '/usr/bin/powermetrics', '-n', '1', '-i', '100',
                                '--samplers', 'cpu_power']])

    def test_a_mac_whose_sudo_refuses_gets_a_command_for_the_terminal(self):
        access, _ = self.access()
        self.assertEqual(access['state'], 'missing')
        words = __import__('shlex').split(access['command'])
        self.assertEqual(words[:3], ['sudo', '/bin/sh', '-c'], 'no password travels in the command: sudo asks')
        self.assertEqual(len(words), 4)
        script = words[3]
        subprocess.run(['sh', '-n', '-c', script], check=True)
        self.assertIn("'casey ALL=(root) NOPASSWD: /usr/bin/powermetrics -n 1 -i 100 --samplers cpu_power'", script)
        self.assertNotIn('NOPASSWD: ALL', script)
        self.assertLess(script.index('visudo -cf'), script.index('/usr/bin/install'),
                        'a rule sudo cannot parse must never be put in place')
        self.assertIn(' /etc/sudoers.d/msam-powermetrics', script)

    def test_the_file_the_command_writes_is_the_comment_and_the_one_rule(self):
        access, _ = self.access()
        script = __import__('shlex').split(access['command'])[3]
        with tempfile.TemporaryDirectory() as folder:
            target = Path(folder) / 'rule'
            line = next(part for part in script.split('; ') if part.startswith('printf'))
            subprocess.run(['sh', '-c', 'rule={}; {}'.format(target, line)], check=True)
            written = target.read_text().splitlines()
        self.assertEqual(len(written), 3)
        self.assertTrue(written[0].startswith('# ') and written[1].startswith('# '))
        self.assertEqual(written[2], 'casey ALL=(root) NOPASSWD: /usr/bin/powermetrics -n 1 -i 100 --samplers cpu_power')

    def test_an_account_name_sudo_would_misread_is_given_by_number(self):
        self.assertEqual(software.power_rule('casey.o brien', 502).split(' ', 1)[0], '#502')
        self.assertEqual(software.power_rule('', 503).split(' ', 1)[0], '#503')
        self.assertEqual(software.power_rule('build_agent-2', 504).split(' ', 1)[0], 'build_agent-2')

    def test_the_rule_allows_exactly_what_the_metrics_collector_runs(self):
        source = SOURCE.with_name('msam-metrics.py')
        metrics_spec = importlib.util.spec_from_file_location('metrics_for_power', source)
        metrics = importlib.util.module_from_spec(metrics_spec)
        metrics_spec.loader.exec_module(metrics)
        self.assertEqual(Path(software.POWERMETRICS[0]).name, metrics.MAC_POWERMETRICS[0])
        self.assertEqual(software.POWERMETRICS[1:], metrics.MAC_POWERMETRICS[1:])


if __name__ == '__main__':
    unittest.main()
