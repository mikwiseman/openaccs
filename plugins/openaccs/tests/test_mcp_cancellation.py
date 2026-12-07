import json
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import tempfile
import time
import unittest


class CancellationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.addCleanup(self.tmp.cleanup)
        (self.root / 'repo').mkdir()
        (self.root / '.claude').mkdir()
        (self.root / '.claude.json').write_text(json.dumps({'oauthAccount': {
            'accountUuid': '11111111-1111-4111-8111-111111111111',
            'organizationUuid': '22222222-2222-4222-8222-222222222222'}}))
        scripts = Path(__file__).resolve().parents[1] / 'scripts'
        bootstrap = self.root / 'server.py'
        bootstrap.write_text('''import json, signal, sys
from pathlib import Path
sys.path.insert(0, SCRIPTS)
sys.path.insert(0, TESTS)
import mcp_server
from cli_runtime import CLIEngine, NativeSession
from runtime import Runtime
from test_cli_runtime import row, proof
ROOT = Path(ROOT_PATH)
runtime = Runtime(root=ROOT/'state')
class Session(NativeSession):
    def __init__(self, directory, args, **kwargs):
        super().__init__(directory, args, executable=sys.executable, **kwargs)
    def preflight(self, requested):
        init = {'type':'system','subtype':'init','session_id':self.session_id,'model':self.args['model'],'fast_mode_state':'off'}
        done = {'type':'result','subtype':'success','session_id':self.session_id,'result':'finished','is_error':False,'fast_mode_state':'off'}
        script = 'import sys,time;sys.stdin.readline();print('+repr(json.dumps(init))+',flush=True);'
        script += 'print('+repr(json.dumps(done))+',flush=True)' if self.args['prompt']=='complete' else 'time.sleep(60)'
        self.executable = sys.executable
        self.arguments = lambda: ['-c',script]
        self.start()
        self.proof = proof()
        return self.proof
original_call = mcp_server.call
def call(name, args, ignored):
    engine = CLIEngine(home=ROOT, runtime=runtime, accounts_reader=lambda refresh=False:[row()], session_factory=Session, adapters={})
    if name=='cli_run': return engine.run(args)
    if name=='cli_result': return engine.result(args['taskId'])
    return original_call(name,args,runtime)
mcp_server.call = call
mcp_server.WORKER_COMMAND = [sys.executable,__file__,'--request-worker']
if '--request-worker' in sys.argv:
    mcp_server.worker()
else:
    mcp_server.main()
'''.replace('SCRIPTS', repr(str(scripts))).replace('TESTS', repr(str(Path(__file__).parent)))
            .replace('ROOT_PATH', repr(str(self.root))))
        self.server = subprocess.Popen([sys.executable, str(bootstrap)], stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        self.buffer = b''
        self.addCleanup(self.stop)
        self.request = {'jsonrpc':'2.0','id':10,'method':'tools/call','params':{'name':'cli_run','arguments':{
            'taskId':'wait','accountId':'33333333-3333-4333-8333-333333333333',
            'worktree':str(self.root/'repo'),'sourceRevision':'fixture','prompt':'wait',
            'mode':'read','model':'claude-fable-5-1','effort':'max','speed':'standard'}}}

    def stop(self):
        if self.server.poll() is None:
            self.server.terminate()
            try: self.server.wait(timeout=8)
            except subprocess.TimeoutExpired: self.server.kill(); self.server.wait(timeout=2)
        for p in (self.root/'state').glob('*.json'):
            task = json.loads(p.read_text())
            if task.get('pid'):
                try: os.killpg(task['pid'], signal.SIGKILL)
                except ProcessLookupError: pass
        for stream in (self.server.stdin, self.server.stdout, self.server.stderr):
            stream.close()

    def send(self, request):
        self.server.stdin.write((json.dumps(request)+'\n').encode())
        self.server.stdin.flush()

    def receive(self, timeout=5):
        until = time.monotonic()+timeout
        while b'\n' not in self.buffer:
            remaining = until-time.monotonic()
            self.assertGreater(remaining, 0, 'MCP did not respond while a CLI task was running')
            ready, _, _ = select.select([self.server.stdout], [], [], remaining)
            self.assertTrue(ready, 'MCP did not respond while a CLI task was running')
            data = os.read(self.server.stdout.fileno(), 65536)
            self.assertTrue(data, 'MCP server exited unexpectedly')
            self.buffer += data
        line, self.buffer = self.buffer.split(b'\n',1)
        return json.loads(line)

    def task(self):
        path = self.root/'state/cli-wait.json'
        return json.loads(path.read_text()) if path.exists() else {}

    def start_run(self):
        self.send(self.request)
        until = time.monotonic()+5
        while time.monotonic()<until:
            task = self.task()
            if task.get('state')=='running': return task
            time.sleep(.02)
        self.fail('Fixture native child did not start: '+json.dumps(self.task()))

    def assert_stopped(self):
        until = time.monotonic()+6
        while time.monotonic()<until:
            task = self.task()
            if task.get('state')=='interrupted': break
            time.sleep(.02)
        self.assertEqual(task['state'], 'interrupted')
        self.assertTrue(task['processStopped'])
        self.assertFalse(task['leaseHeld'])
        with self.assertRaises(ProcessLookupError): os.killpg(task['pid'], 0)

    def test_ping_and_result_stay_responsive_and_cancel_stops_owned_child(self):
        self.start_run()
        self.send({'jsonrpc':'2.0','id':20,'method':'ping'})
        self.assertEqual(self.receive()['id'],20)
        self.send({'jsonrpc':'2.0','id':30,'method':'tools/call','params':{'name':'cli_result','arguments':{'taskId':'wait'}}})
        readback=self.receive()
        self.assertEqual(readback['id'],30)
        self.assertEqual(json.loads(readback['result']['content'][0]['text'])['state'],'running')
        self.send({'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':10}})
        self.assert_stopped()
        self.send({'jsonrpc':'2.0','id':40,'method':'ping'})
        while self.receive()['id']!=40: pass

    def test_disconnect_stops_owned_child(self):
        self.start_run()
        self.server.stdin.close()
        self.assert_stopped()
        self.server.wait(timeout=5)

    def test_server_termination_stops_owned_child(self):
        self.start_run()
        self.server.terminate()
        self.assert_stopped()
        self.server.wait(timeout=5)

    def test_native_completion_without_limits_returns_result(self):
        self.request['params']['arguments']['prompt']='complete'
        self.send(self.request)
        response=self.receive()
        task=json.loads(response['result']['content'][0]['text'])
        self.assertEqual(task['state'],'completed')
        self.assertEqual(task['request']['timeoutSeconds'],0)
        self.assertTrue(task['nativeCompletionVerified'])
        self.assertTrue(task['processStopped'])
        self.assertFalse(task['leaseHeld'])


if __name__ == '__main__': unittest.main()
