"""以临时文件和真实本地子进程验证中控行为，不操作业务数据。"""

import os
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from config import DATA_AGENT, DATA_AGENT_WEB, load_services, read_ide
from watcher import SourceWatcher, needs_restart

# dbt 启动契约使用独立预期值，覆盖带空格的 uv 安装路径。
DBT_KEY = 'dbt'
UV_TOOL = 'uv'
UV_TEST_PATH = 'C:/Python Tools/Scripts/uv.exe'
DBT_PYTHON_PATH = 'dbt-metricflow-service/.venv/Scripts/python.exe'
DBT_MODULE_COMMAND = ('-m', 'dbt_metricflow_service.main')
UV_RUN_ARGUMENT = 'run'
WHICH_TARGET = 'config.shutil.which'


class WatcherTest(unittest.TestCase):
    """捕捉漏报增删改、生成物误报及错误清除提醒。"""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'src' / 'main.py'
        self.source.parent.mkdir()
        self.source.write_text('old', encoding='utf-8')
        self.watcher = SourceWatcher(self.root, (self.root,))

    def test_detects_added_modified_deleted_and_reverted_files(self):
        baseline = self.watcher.capture()
        self.source.write_text('new', encoding='utf-8')
        extra = self.root / 'extra.py'
        extra.write_text('added', encoding='utf-8')
        self.assertEqual(self.watcher.changes(baseline),
                         {'extra.py': '新增', 'src/main.py': '修改'})
        self.source.unlink()
        self.assertEqual(self.watcher.changes(baseline)['src/main.py'], '删除')
        extra.unlink()
        self.source.write_text('old', encoding='utf-8')
        self.assertEqual(self.watcher.changes(baseline), {})

    def test_ignores_generated_files_but_detects_dotenv_and_untracked_source(self):
        baseline = self.watcher.capture()
        for directory in ('target', '.git', 'node_modules', '.venv', '__pycache__'):
            generated = self.root / directory / 'generated.py'
            generated.parent.mkdir()
            generated.write_text('ignored', encoding='utf-8')
        (self.root / '.env.local').write_text('LOCAL=1', encoding='utf-8')
        self.assertEqual(self.watcher.changes(baseline), {'.env.local': '新增'})

    def test_touching_source_without_content_change_does_not_prompt(self):
        baseline = self.watcher.capture()
        os.utime(self.source, None)
        self.assertEqual(self.watcher.changes(baseline), {})

    def test_same_size_and_timestamp_edit_is_still_detected(self):
        baseline = self.watcher.capture()
        timestamp = self.source.stat()
        self.source.write_text('new', encoding='utf-8')
        os.utime(self.source, ns=(timestamp.st_atime_ns, timestamp.st_mtime_ns))
        self.assertEqual(self.watcher.changes(baseline), {'src/main.py': '修改'})

    def test_frontend_config_needs_restart_while_components_use_hmr(self):
        self.assertFalse(needs_restart({'src/App.tsx': '修改'}, frontend=True))
        for path in ('vite.config.ts', 'package.json', '.env.local', 'package-lock.json',
                     'tmp/local-control/settings.json'):
            self.assertTrue(needs_restart({path: '修改'}, frontend=True), path)
        self.assertTrue(needs_restart({'src/main.py': '修改'}, frontend=False))
        self.assertFalse(needs_restart({}, frontend=False))


class ConfigurationTest(unittest.TestCase):
    """验证实际启动参数边界而不是配置文件文本。"""

    def test_dbt_runs_project_python_through_uv(self):
        # 工具已安装和缺失时均经 uv 启动，并保持参数边界与项目解释器。
        root = Path(__file__).resolve().parents[3]
        for uv_path in (UV_TEST_PATH, None):
            with self.subTest(uv_path=uv_path), patch(
                    WHICH_TARGET, side_effect=lambda name: uv_path if name == UV_TOOL else None):
                spec = next(item for item in load_services(root) if item.key == DBT_KEY)
                self.assertEqual(spec.command, (
                    uv_path or UV_TOOL, UV_RUN_ARGUMENT,
                    str(root / DBT_PYTHON_PATH), *DBT_MODULE_COMMAND))

    def test_ide_macros_resolve_against_workspace_and_parent_environment(self):
        with tempfile.TemporaryDirectory(prefix='中控 space ') as directory:
            root = Path(directory)
            config = root / 'run.xml'
            config.write_text('''<component><configuration>
              <option name="WORKING_DIRECTORY" value="$PROJECT_DIR$/service"/>
              <option name="VM_PARAMETERS" value="-Xmx512m"/>
              <option name="PROGRAM_PARAMETERS" value="--server.port=9000"/>
              <envs><env name="Path" value="$PROJECT_DIR$/venv;$Path$"/>
              <env name="CONFIG" value="$PROJECT_DIR$/config.yml"/></envs>
            </configuration></component>''', encoding='utf-8')
            ide = read_ide(config, root)
            self.assertEqual(ide.cwd, root / 'service')
            self.assertEqual(ide.vm_args, ('-Xmx512m',))
            self.assertEqual(ide.args, ('--server.port=9000',))
            self.assertEqual(ide.env['CONFIG'], str(root / 'config.yml').replace('\\', '/'))
            self.assertNotIn('$Path$', ide.env['Path'])

    @unittest.skipUnless(os.name == 'nt', 'Windows IDE 参数')
    def test_windows_ide_arguments_preserve_backslashes_and_expand_macros(self):
        with tempfile.TemporaryDirectory(prefix='space ') as directory:
            root = Path(directory)
            config = root / 'run.xml'
            config.write_text(r'''<component><configuration>
              <option name="VM_PARAMETERS" value="-Dconfig=C:\work\config.yml"/>
              <option name="PROGRAM_PARAMETERS" value="--config=&quot;$PROJECT_DIR$/config file.yml&quot;"/>
            </configuration></component>''')
            ide = read_ide(config, root)
            self.assertEqual(ide.vm_args, (r'-Dconfig=C:\work\config.yml',))
            self.assertEqual(ide.args, ('--config=' + root.as_posix() + '/config file.yml',))

    def test_workspace_definitions_use_distinct_ports_and_existing_projects(self):
        root = Path(__file__).resolve().parents[3]
        services = load_services(root)
        expected = {
            'dbt', 'metric', DATA_AGENT, DATA_AGENT_WEB, 'metric-web',
            'react-agent-chat', 'react-agent-chat-web'}
        if (root / 'runtime-impl/pom.xml').is_file():
            expected.update(('runtime-impl', 'runtime-impl-web'))
        self.assertEqual({service.key for service in services}, expected)
        self.assertEqual(len({service.port for service in services}), len(services))
        for service in services:
            self.assertTrue(service.cwd.is_dir(), service.name)
            self.assertTrue(service.watch_paths, service.name)

    def test_runtime_impl_uses_its_reactor_and_a_separate_vite_port(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runtime = root / 'runtime-impl'
            for project in ('metric-platform', DATA_AGENT, 'react-agent-chat/backend', 'runtime-impl'):
                pom = root / project / 'pom.xml'
                pom.parent.mkdir(parents=True)
                pom.write_text('<project xmlns="http://maven.apache.org/POM/4.0.0"><version>2</version></project>')
            services = {spec.key: spec for spec in load_services(root)}
            self.assertIn('runtime-impl', services)
            backend = services['runtime-impl']
            self.assertEqual(backend.cwd, runtime)
            self.assertEqual(backend.build[1:], ('-f', str(runtime / 'pom.xml'), '-pl', 'backend/app',
                                                 '-am', '-Dmaven.test.skip=true', 'package'))
            self.assertEqual(backend.command[1:], ('-jar', str(runtime / 'backend/app/target/app-2.jar')))
            self.assertEqual(backend.health_url, f'http://127.0.0.1:{os.environ.get("SERVER_PORT", 8080)}/api/config')
            frontend = services['runtime-impl-web']
            self.assertTrue(frontend.frontend)
            self.assertEqual(frontend.cwd, runtime / 'frontend')
            self.assertEqual(frontend.open_url, 'http://127.0.0.1:5175/')
            self.assertEqual(frontend.command[1:], ('run', 'dev', '--', '--host', '127.0.0.1',
                                                    '--port', '5175', '--strictPort'))

    def test_port_override_updates_launch_command_and_probe_together(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for project in ('metric-platform', DATA_AGENT, 'react-agent-chat/backend'):
                path = root / project / 'pom.xml'
                path.parent.mkdir(parents=True)
                path.write_text('<project xmlns="http://maven.apache.org/POM/4.0.0"><version>1</version></project>')
            settings = root / 'tmp/local-control/settings.json'
            settings.parent.mkdir(parents=True)
            settings.write_text(json.dumps({DATA_AGENT_WEB: {'port': 5200}, DATA_AGENT: {'port': 8200},
                                            'dbt': {'port': 8300}}))
            services = {spec.key: spec for spec in load_services(root)}
            chat = services['react-agent-chat']
            self.assertEqual(chat.cwd, root / 'react-agent-chat')
            self.assertEqual(chat.command[-1], str(chat.cwd / 'backend/app/target/react-agent-chat-1.jar'))
            self.assertIn(str(chat.cwd / 'backend/pom.xml'), chat.build)
            self.assertEqual(chat.health_path, '/api/sessions')
            self.assertIn('5200', services[DATA_AGENT_WEB].command)
            self.assertIn('--server.port=8200', services[DATA_AGENT].command)
            self.assertEqual(services['dbt'].env['SERVICE_PORT'], '8300')
            self.assertIn(':5200/', services[DATA_AGENT_WEB].health_url)


if __name__ == '__main__':
    unittest.main()
