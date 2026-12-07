"""Native Codex CLI adapter. Existing profiles own their auth; no token copying."""
import base64
from collections import deque
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re
import selectors
import shlex
import signal
import subprocess
import time

from runtime import TaskError, MAX_RECORD, file_bytes

MODEL = 'gpt-6-astra'


def safe_error(value):
    """Keep actionable provider diagnostics, never raw headers, payloads or tokens."""
    value = value if isinstance(value, dict) else {}
    message = str(value.get('message') or 'Native Codex failed without an error message')[:8192]
    message = re.sub(r'(?i)\bBearer\s+[^\s,;]+', 'Bearer [redacted]', message)
    message = re.sub(r'\b(?:sk-|eyJ)[A-Za-z0-9_.-]+', '[redacted]', message)
    message = re.sub(r'(?i)((?:access_token|refresh_token|id_token|api_key|authorization|cookie)[\s\"\x27]*[:=][\s\"\x27]*)[^\s\"\x27,;]+', r'\1[redacted]', message)
    message = re.sub(r'(https?://[^\s?]+)\?[^\s]+', r'\1?[redacted]', message)
    info = value.get('codexErrorInfo', value.get('code'))
    detail = {}
    if isinstance(info, dict) and len(info) == 1:
        code, detail = next(iter(info.items()))
    else: code = info
    if not isinstance(code, (str, int)) or not re.fullmatch(r'[A-Za-z0-9_-]{1,80}', str(code)):
        code = 'native_error'
    result = {'message': message[:2048], 'code': code}
    status = detail.get('httpStatusCode') if isinstance(detail, dict) else None
    if type(status) is int and 100 <= status <= 599: result['httpStatusCode'] = status
    return result


def identity_at(directory):
    """Read only nonsecret identity claims. Never return or persist bearer tokens."""
    try:
        root = json.loads(file_bytes(Path(directory) / 'auth.json', MAX_RECORD))
        if root.get('auth_mode') != 'chatgpt' or root.get('OPENAI_API_KEY'):
            return None
        tokens = root.get('tokens') or {}
        encoded = tokens.get('id_token', '').split('.')[1]
        claims = json.loads(base64.urlsafe_b64decode(encoded + '=' * (-len(encoded) % 4)))
        auth = claims.get('https://api.openai.com/auth') or {}
        account = auth.get('chatgpt_account_id')
        user = auth.get('chatgpt_user_id') or auth.get('user_id') or claims.get('sub')
        if not account or not user or tokens.get('account_id') != account:
            return None
        return {'accountId': account, 'userId': user, 'email': claims.get('email'),
                'plan': auth.get('chatgpt_plan_type')}
    except (TaskError, OSError, ValueError, IndexError, TypeError, AttributeError):
        return None


def matches(row, identity):
    expected = row.get('codex') or {}
    return bool(identity and all(expected.get(k) and identity.get(k) == expected[k]
                                 for k in ('accountId', 'userId')))


def verify_probe(row, account, usage):
    expected = row.get('codex') or {}
    native = account.get('account') or {}
    routing = account.get('workspaceRouting') or {}
    if native.get('type') != 'chatgpt':
        raise TaskError('Native Codex must use ChatGPT subscription authentication')
    if routing.get('chatgptAccountId') != expected.get('accountId') or usage.get('accountId') != expected.get('accountId'):
        raise TaskError('Native Codex backend account does not match the requested workspace')
    if routing.get('backendOrigin') not in (None, 'https://chatgpt.com'):
        raise TaskError('Native Codex backend origin is not supported')
    if expected.get('email') and native.get('email') != expected['email']:
        raise TaskError('Native Codex email does not match the requested account')
    if usage.get('ordinaryUsageAllowed') is not True:
        raise TaskError('Native Codex has not authorized ordinary included usage')
    buckets = usage.get('rateLimitsByLimitId') or {}
    if not isinstance(buckets, dict): raise TaskError('Native Codex usage is invalid')
    buckets = dict(buckets)
    main = usage.get('rateLimits') or {}
    if not isinstance(main, dict) or not main: raise TaskError('Native Codex usage is unavailable')
    if main not in buckets.values(): buckets[main.get('limitId') or 'codex'] = main
    if not isinstance(buckets, dict) or not buckets:
        raise TaskError('Native Codex usage is unavailable')
    windows = []
    for bucket_id, bucket in buckets.items():
        if not isinstance(bucket, dict) or bucket.get('spendControlReached') or bucket.get('rateLimitReachedType'):
            raise TaskError('Native Codex reports an account usage restriction')
        found = False
        for key in ('primary', 'secondary'):
            window = bucket.get(key)
            if window is None: continue
            used = window.get('usedPercent') if isinstance(window, dict) else None
            if type(used) not in (int, float) or not math.isfinite(used) or not 0 <= used <= 100:
                raise TaskError('Native Codex quota contains an invalid percentage')
            found = True
            minutes = window.get('windowDurationMins')
            value = {'kind': 'weekly' if minutes == 10080 else 'fiveHour' if minutes == 300 else key,
                     'usedPercent': used, 'leftPercent': 100 - used, 'limitId': bucket_id}
            if window.get('resetsAt') is not None: value['resetsAt'] = window['resetsAt']
            windows.append(value)
        if not found: raise TaskError('Native Codex quota windows are unavailable')
    identity = dict(expected, verification='native_account_and_backend_usage', serverIdentityRevalidated=True)
    if isinstance(native.get('planType'), str) and native['planType']:
        identity['plan'] = native['planType']
    return identity, windows


def quota_metadata(windows):
    """Only a validated global weekly-only response proves the five-hour cap absent."""
    global_kinds = {window['kind'] for window in windows if window.get('limitId') in (None, 'codex')}
    five_hour = 'present' if 'fiveHour' in global_kinds else 'absent' if global_kinds == {'weekly'} else 'unknown'
    return {'status': 'known', 'source': 'native_codex', 'observedAt': datetime.now(timezone.utc).isoformat(),
            'fiveHourLimit': five_hour}


class CodexAdapter:
    def __init__(self, home=None, executable=None):
        self.home = Path(home or Path.home()).expanduser().resolve()
        self.executable = executable
        self.support = self.home / 'Library/Application Support/OpenAccs'

    def binary(self):
        if self.executable: return str(self.executable)
        for path in (self.home / '.local/bin/codex', Path('/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex')):
            if path.is_file() and os.access(path, os.X_OK): return str(path.resolve())
        raise TaskError('Codex CLI is not installed')

    def saved(self):
        try: rows = json.loads(file_bytes(self.support / 'accounts.json'))
        except (TaskError, OSError, ValueError) as exc: raise TaskError('OpenAccs saved accounts are unavailable') from exc
        if not isinstance(rows, list): raise TaskError('OpenAccs saved accounts are invalid')
        return [{k: row[k] for k in ('id', 'provider', 'label', 'codex') if k in row}
                for row in rows if row.get('provider') == 'codex']

    def profile_home(self, row):
        info = row['codex']
        key = hashlib.sha256((info['userId'] + '\0' + info['accountId']).encode()).hexdigest()[:16]
        return self.home / '.openaccs/codex' / key / 'Home'

    def config_dir(self, row):
        for directory in (self.profile_home(row), self.home / '.codex'):
            if directory.resolve() == directory and matches(row, identity_at(directory)):
                return directory
        return None

    def environment(self, directory):
        source = os.environ
        forbidden = ('OPENAI_API_KEY', 'CODEX_API_KEY', 'OPENAI_BASE_URL', 'OPENAI_API_BASE',
                     'CODEX_CHATGPT_BASE_URL', 'AZURE_OPENAI_API_KEY')
        if any(source.get(key) for key in forbidden):
            raise TaskError('API credentials or backend overrides are not allowed for subscription CLI tasks')
        prefixes = ('CODEX_', 'OPENAI_', 'ANTHROPIC_', 'CLAUDE_', 'CLAUDECODE', 'AWS_', 'AZURE_', 'VERTEX_', 'GOOGLE_')
        env = {key: value for key, value in source.items()
               if not key.startswith(prefixes) and key not in ('BASH_ENV', 'ENV', 'NODE_OPTIONS', 'PYTHONPATH')}
        env.update(HOME=str(self.home), CODEX_HOME=str(directory))
        return env

    def login_plan(self, account_id):
        row = next((r for r in self.saved() if r['id'] == account_id), None)
        if not row: raise TaskError('Exact saved Codex account ID is unavailable')
        directory = self.profile_home(row)
        argv = ['env', 'CODEX_HOME=' + str(directory), self.binary(), 'login', '-c', 'cli_auth_credentials_store="file"',
                '-c', 'forced_login_method="chatgpt"', '-c', 'forced_chatgpt_workspace_id=' + json.dumps(row['codex']['accountId'])]
        return {'accountId': account_id, 'provider': 'codex', 'identity': row['codex'],
                'configDirectory': str(directory), 'argv': argv,
                'command': 'mkdir -p ' + shlex.quote(str(directory)) + ' && ' + shlex.join(argv),
                'requiresInteractiveLogin': True, 'changesDesktopLogin': False,
                'note': 'Use the native ChatGPT sign-in once in this existing account profile; no credentials are copied.'}

    def accounts(self, refresh=False):
        rows = []
        for row in self.saved():
            item = dict(row, execution='cli', cliReady=False, blockedBy=['cli_sign_in_required'])
            directory = self.config_dir(row)
            if directory:
                item.update(cliConfigDir=str(directory), blockedBy=['limits_not_checked'])
                if refresh:
                    session = self.open(row, {'worktree': str(directory), 'mode': 'read', 'model': MODEL,
                                             'effort': 'max', 'speed': 'standard', 'timeoutSeconds': 60, 'maxTurns': 1})
                    try:
                        proof = session.preflight(row, require_model=False)
                        # Listing accounts chooses no model. A later run must explicitly select
                        # one of these advertised model/effort pairs and revalidate it.
                        proof.pop('modelAvailable', None)
                        proof['settings'] = {key: value for key, value in proof['settings'].items() if key not in ('model', 'effort')}
                        ready = bool(proof['models'])
                        item.update(proof, cliReady=ready, requiresModelSelection=True,
                                    blockedBy=[] if ready else ['model_catalog_unavailable'],
                                    asOf=datetime.now(timezone.utc).isoformat())
                    except TaskError as exc: item.update(blockedBy=['cli_verification_failed'], error=str(exc))
                    finally:
                        if not session.close(): item.update(cliReady=False, blockedBy=['cli_process_stop_unverified'])
            if not directory:
                try: item['loginCommand'] = self.login_plan(row['id'])['command']
                except TaskError: pass
            rows.append(item)
        return rows

    def open(self, row, args):
        if not isinstance(args.get('model'), str) or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}', args['model']):
            raise TaskError('An explicit Codex model is required')
        if not isinstance(args.get('effort'), str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,32}', args['effort']):
            raise TaskError('An explicit Codex reasoning effort is required')
        if args.get('speed') != 'standard': raise TaskError('Standard speed is required')
        if args.get('mode') not in ('read', 'write'): raise TaskError('Use read or write mode')
        directory = self.config_dir(row)
        if not directory: raise TaskError('No existing Codex profile matches the exact requested account')
        return CodexSession(self, row, args, directory)


class CodexSession:
    """One native CLI stdio server from authenticated preflight through completion."""
    def __init__(self, adapter, row, args, directory):
        self.adapter, self.row, self.args, self.directory = adapter, row, args, directory
        self.process = self.pid = self.stderr = self.selector = None
        self.buffer = b''
        self.next_id = 0
        self.disabled = []
        self.pending = deque()
        self.proof = self.thread_id = None
        # Authentication and setup remain bounded even when execution has no deadline.
        now = time.monotonic()
        timeout = args.get('timeoutSeconds', 0)
        self.execution_deadline = now + timeout if timeout else None
        self.deadline = now + min(timeout or 60, 60)
        self.executing = False

    def overrides(self):
        sandbox = 'read-only' if self.args['mode'] == 'read' else 'workspace-write'
        values = {'model': self.args['model'], 'model_reasoning_effort': self.args['effort'], 'service_tier': 'default', 'model_provider': 'openai',
                  'forced_login_method': 'chatgpt', 'forced_chatgpt_workspace_id': self.row['codex']['accountId'],
                  'cli_auth_credentials_store': 'file', 'approval_policy': 'never', 'sandbox_mode': sandbox,
                  'chatgpt_base_url': 'https://chatgpt.com/backend-api/',
                  'sandbox_workspace_write.network_access': False,
                  'features.hooks': False, 'features.fast_mode': False, 'features.ultrafast_mode': False,
                  'features.multi_agent': False, 'features.remote_plugin': False, 'features.tool_suggest': False,
                  'apps._default.enabled': False, 'analytics.enabled': False}
        result = [key + '=' + json.dumps(value) for key, value in values.items()]
        return result + self.disabled

    def command(self):
        result = [self.adapter.binary(), 'app-server', '--stdio']
        for setting in self.overrides(): result += ['-c', setting]
        return result

    def start(self):
        self.buffer = b''
        self.stderr = open(os.devnull, 'wb')
        try:
            self.process = subprocess.Popen(self.command(), cwd=self.args['worktree'], env=self.adapter.environment(self.directory),
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr, start_new_session=True)
            self.pid = self.process.pid
            self.selector = selectors.DefaultSelector(); self.selector.register(self.process.stdout, selectors.EVENT_READ)
        except OSError as exc:
            self.close(); raise TaskError('Could not start native Codex CLI') from exc
        self.call('initialize', {'clientInfo': {'name': 'openaccs_cli', 'version': '0.2.1'}})
        self.send({'method': 'initialized', 'params': {}})

    def send(self, value):
        try:
            self.process.stdin.write((json.dumps(value) + '\n').encode()); self.process.stdin.flush()
        except (OSError, BrokenPipeError) as exc: raise TaskError('Native Codex CLI closed unexpectedly') from exc

    def next_event(self):
        return self.pending.popleft() if self.pending else self.read_wire()

    def read_wire(self):
        while True:
            if self.deadline is not None and time.monotonic() >= self.deadline:
                from cli_runtime import CLISetupTimeout, CLIStopped
                if not self.executing: raise CLISetupTimeout('Native Codex CLI setup timed out')
                raise CLIStopped('Codex CLI task reached its time limit')
            if b'\n' in self.buffer:
                line, self.buffer = self.buffer.split(b'\n', 1)
                if not line.strip(): continue
                try: value = json.loads(line)
                except ValueError as exc: raise TaskError('Native Codex returned invalid JSON') from exc
                if not isinstance(value, dict): raise TaskError('Native Codex returned an invalid event')
                # No interactive approvals, credential callbacks or elicitation in this bounded run.
                if 'id' in value and value.get('method'):
                    self.send({'id': value['id'], 'error': {'code': -32601, 'message': 'Interactive requests are disabled for this CLI task'}})
                    continue
                return value
            wait = .2 if self.deadline is None else min(.2, max(0, self.deadline - time.monotonic()))
            if not self.selector.select(wait):
                if self.process.poll() is not None: raise TaskError('Native Codex exited without completing the request')
                continue
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data: raise TaskError('Native Codex exited without completing the request')
            self.buffer += data
            line_end = self.buffer.find(b'\n')
            if (line_end if line_end >= 0 else len(self.buffer)) > MAX_RECORD:
                raise TaskError('Native Codex output exceeded its bounded limit')

    def call(self, method, params):
        self.next_id += 1
        request_id = self.next_id
        self.send({'id': request_id, 'method': method, 'params': params})
        while True:
            event = self.read_wire()
            if event.get('id') == request_id:
                if 'error' in event:
                    raise TaskError('Native Codex refused ' + method + ': ' + json.dumps(safe_error(event['error']), sort_keys=True))
                return event.get('result') or {}
            if event.get('method'): self.pending.append(event)

    def verify_config(self, config):
        expected = {'model': self.args['model'], 'model_reasoning_effort': self.args['effort'], 'service_tier': 'default',
                    'model_provider': 'openai', 'forced_login_method': 'chatgpt',
                    'forced_chatgpt_workspace_id': self.row['codex']['accountId'], 'cli_auth_credentials_store': 'file',
                    'approval_policy': 'never', 'sandbox_mode': 'read-only' if self.args['mode'] == 'read' else 'workspace-write'}
        if any(config.get(key) != value for key, value in expected.items()):
            raise TaskError('Native Codex effective account, model or permission settings do not match the request')
        if config.get('openai_base_url') not in (None, 'https://api.openai.com/v1') or config.get('chatgpt_base_url') != 'https://chatgpt.com/backend-api/':
            raise TaskError('Custom Codex API endpoints are not supported')
        providers = config.get('model_providers') or {}
        if providers.get('openai'):
            raise TaskError('A custom OpenAI provider configuration is not supported')
        features = config.get('features') or {}
        if any(features.get(k) is not False for k in ('hooks', 'fast_mode', 'ultrafast_mode', 'multi_agent', 'remote_plugin', 'tool_suggest')):
            raise TaskError('Native Codex did not confirm bounded runtime settings')
        if any(v.get('enabled') is not False for section in ('mcp_servers', 'plugins', 'apps')
               for v in (config.get(section) or {}).values() if isinstance(v, dict)):
            raise TaskError('Native Codex still has external connectors enabled')
        if ((config.get('apps') or {}).get('_default') or {}).get('enabled') is not False:
            raise TaskError('Native Codex apps are not disabled for this bounded task')
        if (config.get('sandbox_workspace_write') or {}).get('network_access') is not False:
            raise TaskError('Native Codex workspace network access is not disabled')

    def catalog(self):
        models, cursor = [], None
        for _ in range(10):
            page = self.call('model/list', {'includeHidden': False, 'limit': 100, 'cursor': cursor})
            for item in page.get('data') or []:
                if not isinstance(item, dict) or item.get('hidden'): continue
                model = item.get('model')
                efforts = [e.get('reasoningEffort') for e in item.get('supportedReasoningEfforts') or [] if isinstance(e, dict)]
                if isinstance(model, str) and efforts:
                    models.append({'model': model, 'displayName': item.get('displayName'),
                                   'efforts': efforts, 'isDefault': item.get('isDefault') is True,
                                   'serviceTiers': [tier.get('id') for tier in item.get('serviceTiers') or [] if isinstance(tier, dict)]})
            new_cursor = page.get('nextCursor')
            if not new_cursor: return models
            if new_cursor == cursor: break
            cursor = new_cursor
        raise TaskError('Native Codex model catalog pagination did not complete')

    def preflight(self, row, require_model=True):
        if not matches(row, identity_at(self.directory)):
            raise TaskError('Codex profile identity changed before startup')
        self.start()
        config = self.call('config/read', {'cwd': self.args['worktree'], 'includeLayers': False}).get('config') or {}
        # Empty tables merge in Codex config. Disable named entries individually, then read back.
        self.disabled = []
        for section in ('mcp_servers', 'plugins', 'apps'):
            for name in (config.get(section) or {}):
                # Codex's CLI override parser splits literal dots, not quoted TOML key paths.
                if not isinstance(name, str) or '.' in name or '=' in name or '\n' in name:
                    raise TaskError('A configured connector name cannot be safely isolated')
                self.disabled.append(section + '.' + name + '.enabled=false')
        if self.disabled:
            if not self.close(): raise TaskError('Codex preflight process did not stop')
            self.start()
            config = self.call('config/read', {'cwd': self.args['worktree'], 'includeLayers': False}).get('config') or {}
        self.verify_config(config)
        account = self.call('account/read', {'refreshToken': False})
        usage = self.call('account/rateLimits/read', {})
        if not matches(row, identity_at(self.directory)):
            raise TaskError('Codex profile identity changed during verification')
        identity, windows = verify_probe(row, account, usage)
        models = self.catalog()
        available = any(m['model'] == self.args['model'] and self.args['effort'] in m['efforts'] for m in models)
        if require_model and not available:
            raise TaskError('Requested Codex model/effort is unavailable in the native account catalog: ' + self.args['model'] + '/' + self.args['effort'])
        self.proof = {'identity': identity, 'windows': windows, 'quota': quota_metadata(windows),
            'models': models, 'modelAvailable': available, 'settings': {
            'model': self.args['model'], 'effort': self.args['effort'], 'speed': 'standard', 'serviceTier': 'default',
            'sandbox': config['sandbox_mode'], 'configDirectory': str(self.directory),
            'verification': 'native_config_and_backend_account', 'externalConnectorsEnabled': False}}
        return self.proof

    def execute(self, prompt):
        if not self.proof: raise TaskError('Codex preflight is required before a task prompt')
        if not self.proof.get('modelAvailable'):
            raise TaskError('Requested Codex model/effort is not advertised by the native account catalog')
        if not matches(self.row, identity_at(self.directory)):
            raise TaskError('Codex profile identity changed before task dispatch')
        started = self.call('thread/start', {'model': self.args['model'], 'modelProvider': 'openai',
            'cwd': self.args['worktree'], 'approvalPolicy': 'never', 'sandbox': self.proof['settings']['sandbox'],
            'serviceTier': 'default', 'ephemeral': True, 'config': {'model_reasoning_effort': self.args['effort']},
            'developerInstructions': 'Complete this one bounded task. Do not delegate, sign in, alter credentials, buy credits, or use another account. Return the result and any limitation.'})
        self.thread_id = (started.get('thread') or {}).get('id')
        sandbox = 'readOnly' if self.args['mode'] == 'read' else 'workspaceWrite'
        expected = {'model': self.args['model'], 'modelProvider': 'openai', 'reasoningEffort': self.args['effort'], 'approvalPolicy': 'never'}
        mismatches = {k: {'expected': v, 'observed': started.get(k)} for k, v in expected.items() if started.get(k) != v}
        # The native protocol normalizes an explicit Standard/default tier to null. The
        # effective config was checked as "default", and turn/start sets it explicitly again.
        if started.get('serviceTier') not in (None, 'default'):
            mismatches['serviceTier'] = {'expected': 'default', 'observed': started.get('serviceTier')}
        if not isinstance(started.get('cwd'), str) or Path(started['cwd']).resolve() != Path(self.args['worktree']).resolve():
            mismatches['cwd'] = {'expected': self.args['worktree'], 'observed': started.get('cwd')}
        if (started.get('sandbox') or {}).get('type') != sandbox:
            mismatches['sandbox'] = {'expected': sandbox, 'observed': (started.get('sandbox') or {}).get('type')}
        if not self.thread_id or mismatches:
            raise TaskError('Native Codex thread settings do not match: ' + json.dumps(mismatches, sort_keys=True))
        if (started.get('sandbox') or {}).get('networkAccess') is not False:
            raise TaskError('Native Codex task network policy is not verified')
        self.deadline = self.execution_deadline
        self.executing = True
        response = self.call('turn/start', {'threadId': self.thread_id, 'input': [{'type': 'text', 'text': prompt}],
                                           'model': self.args['model'], 'effort': self.args['effort'], 'serviceTier': 'default', 'serviceTierForTurn': 'default'})
        turn_id = (response.get('turn') or {}).get('id')
        if not turn_id: raise TaskError('Native Codex did not return an exact turn identity')
        messages = []
        while True:
            event = self.next_event()
            params = event.get('params') or {}
            if params.get('threadId') != self.thread_id: continue
            if event.get('method') == 'item/completed' and params.get('turnId') == turn_id:
                item = params.get('item') or {}
                if item.get('type') == 'agentMessage': messages.append(item.get('text') or '')
            if event.get('method') == 'turn/completed' and (params.get('turn') or {}).get('id') == turn_id:
                turn = params['turn']
                success = turn.get('status') == 'completed' and not turn.get('error')
                error = safe_error(turn.get('error')) if not success else None
                return {'text': '\n\n'.join(messages) or (error['message'] if error else ''), 'sessionId': self.thread_id, 'turnId': turn_id,
                        'model': self.args['model'], 'modelVerified': True, 'isError': not success, 'subtype': turn.get('status'),
                        'error': error,
                        'nativeServiceTier': started.get('serviceTier'), 'serviceTier': 'default',
                        'nativeCompletionVerified': success, 'settingsVerification': 'native_thread_start_readback'}

    def close(self):
        stopped = True
        if self.process:
            try:
                if self.process.stdin and not self.process.stdin.closed: self.process.stdin.close()
                try: self.process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    try: os.killpg(self.process.pid, signal.SIGTERM)
                    except ProcessLookupError: pass
                    try: self.process.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        try: os.killpg(self.process.pid, signal.SIGKILL)
                        except ProcessLookupError: pass
                        self.process.wait(timeout=2)
                try: os.killpg(self.process.pid, signal.SIGKILL)
                except ProcessLookupError: pass
            except (OSError, subprocess.TimeoutExpired): stopped = False
            if self.process.stdout: self.process.stdout.close()
        if self.selector: self.selector.close()
        if self.stderr: self.stderr.close()
        if stopped: self.process = self.selector = self.stderr = None
        return stopped
