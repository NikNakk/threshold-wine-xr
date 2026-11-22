# Copyright 2026, Nick Kennedy
# SPDX-License-Identifier: LGPL-2.1-or-later
import os
import socket
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT/'scripts'/'notproton-uevr-launch.zsh'


class UevrLaunchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.compat = self.base/'compatdata'
        (self.compat/'pfx').mkdir(parents=True)
        self.calls = self.base/'calls'
        self.helper = self.base/'helper.zsh'
        self.helper.write_text(f'print -r -- "$*" >> {self.calls}\n')
        self.tool = self.base/'tool.zsh'
        self.tool.write_text('print -r -l -- "$@"; exit 7\n')

    def tearDown(self):
        self.tmp.cleanup()

    def launch(self, *args, **env):
        environment = {k: v for k, v in os.environ.items() if not k.startswith('MWXR_UEVR')}
        environment.update(STEAM_COMPAT_DATA_PATH=str(self.compat), MWXR_UEVR_HELPER=str(self.helper),
                           MWXR_UEVR_START_TIMEOUT='5', **env)
        return subprocess.run(['zsh', str(SCRIPT), 'zsh', str(self.tool), *args],
                              env=environment, capture_output=True, text=True, timeout=20)

    def wait_for_calls(self, seconds=10):
        end = time.time() + seconds
        while time.time() < end and not self.calls.exists():
            time.sleep(0.2)
        return self.calls.read_text() if self.calls.exists() else ''

    def test_runs_the_tool_command_unchanged(self):
        result = self.launch('waitforexitandrun', 'C:\\Game\\game.exe', 'argument with spaces')
        self.assertEqual(result.returncode, 7)
        self.assertEqual(result.stdout.splitlines(), ['waitforexitandrun', 'C:\\Game\\game.exe', 'argument with spaces'])

    def test_injects_once_the_game_server_is_up(self):
        path = self.base/'socket'
        server = socket.socket(socket.AF_UNIX)
        server.bind(str(path))
        try:
            self.launch('waitforexitandrun', 'game.exe', MWXR_UEVR_DIR=str(self.base), MWXR_UEVR_SOCKET=str(path))
            self.assertEqual(self.wait_for_calls().strip(), str(self.compat))
        finally:
            server.close()

    def test_leaves_other_launches_alone(self):
        path = self.base/'socket'
        server = socket.socket(socket.AF_UNIX)
        server.bind(str(path))
        try:
            # No UEVR folder, or Steam's own helper run rather than the game.
            self.launch('waitforexitandrun', 'game.exe', MWXR_UEVR_SOCKET=str(path))
            self.launch('run', 'iscriptevaluator.exe', MWXR_UEVR_DIR=str(self.base), MWXR_UEVR_SOCKET=str(path))
            self.assertEqual(self.wait_for_calls(4), '')
        finally:
            server.close()


if __name__ == '__main__':
    unittest.main()
