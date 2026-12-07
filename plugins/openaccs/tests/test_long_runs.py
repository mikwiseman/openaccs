import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).parents[1] / 'scripts'))
from cli_runtime import NativeSession
from runtime import MAX_RECORD, TaskError
import test_codex_cli as codex_fixture


class LongStreamTests(unittest.TestCase):
    def test_record_limit_applies_to_one_event_not_a_batch(self):
        fixture = codex_fixture.CodexTests()
        fixture.setUp()
        self.addCleanup(fixture.tearDown)
        claude = NativeSession(fixture.home, {'worktree':str(fixture.home)}, executable=sys.executable)
        codex = fixture.adapter.open(fixture.saved, {'worktree':str(fixture.home),'mode':'read',
            'model':'gpt-6-astra','effort':'max','speed':'standard','timeoutSeconds':0})
        first = json.dumps({'data':'x'*(MAX_RECORD-100)}).encode()
        second = json.dumps({'data':'y'*200}).encode()
        for session in (claude,codex):
            with self.subTest(provider=type(session).__name__):
                session.deadline = None
                session.selector = Mock()
                session.process = Mock()
                session.buffer = first[:-20]
                with patch('os.read', return_value=first[-20:]+b'\n'+second+b'\n'):
                    self.assertEqual(len(session.next_event()['data']),MAX_RECORD-100)
                    self.assertEqual(session.next_event()['data'],'y'*200)
                session.buffer = b''
                with patch('os.read', return_value=b'x'*(MAX_RECORD+1)):
                    with self.assertRaises(TaskError): session.next_event()

    def test_many_valid_events_and_diagnostics_do_not_end_a_run(self):
        for provider in ('claude', 'codex'):
            with self.subTest(provider=provider), tempfile.TemporaryDirectory() as directory:
                if provider == 'claude':
                    session = NativeSession(Path(directory), {'worktree': directory, 'timeoutSeconds': 0}, executable=sys.executable)
                else:
                    fixture = codex_fixture.CodexTests()
                    fixture.setUp()
                    self.addCleanup(fixture.tearDown)
                    session = fixture.adapter.open(fixture.saved, {'worktree': str(fixture.home), 'mode': 'read',
                        'model': 'gpt-6-astra', 'effort': 'max', 'speed': 'standard', 'timeoutSeconds': 0})
                event = json.dumps({'type': 'progress', 'data': 'x' * 60000})
                script = 'import sys; sys.stderr.write("x"*2000000); sys.stderr.flush();\nfor i in range(300): print(sys.argv[1], flush=True)'
                if provider == 'claude':
                    session.arguments = lambda: ['-c', script, event]
                    session.start()
                else:
                    session.command = lambda: [sys.executable, '-c', script, event]
                    with patch.object(session, 'call'), patch.object(session, 'send'):
                        session.start()
                session.deadline = None
                try:
                    for _ in range(300):
                        self.assertEqual(session.next_event()['type'], 'progress')
                    self.assertLessEqual(os.fstat(session.stderr.fileno()).st_size, 1024 * 1024)
                finally:
                    self.assertTrue(session.close())

    def test_long_explicit_limit_keeps_claude_setup_short(self):
        with tempfile.TemporaryDirectory() as directory:
            session = NativeSession(Path(directory), {'worktree': directory, 'timeoutSeconds': 86400}, executable=sys.executable)
            session.arguments = lambda: ['-c', 'import time; time.sleep(60)']
            session.start()
            try:
                self.assertLessEqual(session.deadline - time.monotonic(), 60)
            finally:
                session.close()


if __name__ == '__main__':
    unittest.main()
