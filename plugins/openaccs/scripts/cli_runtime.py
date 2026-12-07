"""Exact-account CLI execution. Native clients own credentials; no desktop control."""
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import selectors
import shlex
import signal
import subprocess
import time
import threading
import uuid

from runtime import (Runtime, TaskError, MODEL, MAX_RECORD, MAX_FILE, absolute_path,
                     bounded_text, digest, file_bytes, source_revision, timestamp, accounts_from_cli)
from account_selection import select_account, quota_blockers, is_global_window


class CLIStopped(TaskError):
    pass


class CLISetupTimeout(TaskError):
    pass


class NativeControlRefused(TaskError):
    """The live native process answered, but does not provide this control operation."""


def clean_environment(directory, home, source=None):
    source = os.environ if source is None else source
    prefixes = ('ANTHROPIC_', 'CLAUDE_', 'CLAUDECODE', 'AWS_', 'BEDROCK_', 'VERTEX_', 'GOOGLE_', 'AZURE_', 'OPENAI_', 'CODEX_')
    env = {k: v for k, v in source.items() if not k.startswith(prefixes) and k not in ('BASH_ENV', 'ENV', 'NODE_OPTIONS', 'PYTHONPATH')}
    env['HOME'] = str(home)
    # Even setting this to ~/.claude changes the native macOS Keychain namespace.
    if str(directory) != str(home / '.claude'):
        env['CLAUDE_CONFIG_DIR'] = str(directory)
    env['CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC'] = '1'
    return env


def native_executable(home):
    candidate = home / '.local/bin/claude'
    if candidate.is_file() and os.access(candidate, os.X_OK):
        resolved = candidate.resolve()
        if not resolved.is_relative_to(home / '.codex'):
            return str(resolved)
    versions = home / '.local/share/claude/versions'
    found = [p for p in versions.glob('*') if all(x.isdigit() for x in p.name.split('.')) and p.is_file() and os.access(p, os.X_OK)]
    if not found: raise TaskError('Claude Code CLI is not installed')
    return str(max(found, key=lambda p: tuple(map(int, p.name.split('.')))))


def metadata(directory, home):
    path = home / '.claude.json' if str(directory) == str(home / '.claude') else directory / '.claude.json'
    try:
        value = json.loads(file_bytes(path, MAX_FILE)).get('oauthAccount', {})
        return {k: value.get(k) for k in ('accountUuid', 'organizationUuid', 'emailAddress', 'organizationName')}
    except (OSError, ValueError, TaskError):
        return {}


def verify_identity(meta, status, native, row):
    expected = row.get('membership') or {}
    actual = (meta.get('accountUuid'), meta.get('organizationUuid'))
    wanted = (expected.get('accountUuid'), expected.get('organizationUuid'))
    equal = lambda a, b: bool(a and b) and str(a).casefold() == str(b).casefold()
    if not all(equal(a, b) for a, b in zip(actual, wanted)):
        raise TaskError('CLI identity does not match requested account and organization')
    if not (status.get('loggedIn') is True and status.get('authMethod') == 'claude.ai'
            and status.get('apiProvider') == 'firstParty' and not status.get('apiKeySource')
            and status.get('subscriptionType') in ('pro', 'max', 'ultra', 'team', 'enterprise')):
        raise TaskError('A saved Claude.ai subscription login is required; API credentials are not allowed')
    if not equal(status.get('orgId'), actual[1]):
        raise TaskError('Native CLI organization disagrees with the saved profile')
    email = meta.get('emailAddress')
    if not equal(email, status.get('email')) or not equal(email, native.get('email')):
        raise TaskError('Native CLI email disagrees with the saved profile')
    if expected.get('email') and not equal(email, expected['email']):
        raise TaskError('CLI email does not match the requested membership')
    if not equal(meta.get('organizationName'), native.get('organization')):
        raise TaskError('Native initialized organization disagrees with the saved profile')
    if native.get('apiProvider') != 'firstParty':
        raise TaskError('Native initialized provider is not Claude.ai')
    return {'accountUuid': actual[0], 'organizationUuid': actual[1], 'email': email,
            'organizationName': meta.get('organizationName'), 'subscriptionType': status['subscriptionType'],
            'nativePlan': native.get('subscriptionType'),
            'verification': 'native_cli_profile_and_status', 'serverIdentityRevalidated': False}


def verify_standard_speed(event):
    if event.get('fast_mode_state') != 'off':
        raise TaskError('Native Claude CLI has not confirmed Standard speed')
    return 'off'


def usage_report(body):
    """Keep telemetry separate from authentication; missing limits are never unlimited."""
    quota = {'status': 'unknown', 'fiveHourLimit': 'unknown',
             'observedAt': datetime.now(timezone.utc).isoformat()}
    if not isinstance(body, dict) or body.get('rate_limits_available') is not True:
        return [], dict(quota, reason='usage_unavailable')
    limits = body.get('rate_limits')
    if not isinstance(limits, dict) or not limits:
        return [], dict(quota, reason='limits_not_reported')
    windows = []
    invalid = []
    def add(value, kind, label=None):
        if value is None: return
        if not isinstance(value, dict):
            invalid.append(kind); return
        used = value.get('utilization')
        if type(used) not in (int, float) or not math.isfinite(used) or not 0 <= used <= 100:
            invalid.append(kind); return
        item = {'kind': kind, 'usedPercent': used, 'leftPercent': 100 - used}
        if label: item['label'] = label
        if value.get('resets_at'): item['resetsAt'] = value['resets_at']
        windows.append(item)
    add(limits.get('five_hour'), 'fiveHour')
    add(limits.get('seven_day'), 'weekly')
    add(limits.get('seven_day_opus'), 'weekly', 'Opus')
    add(limits.get('seven_day_sonnet'), 'weekly', 'Sonnet')
    scoped = limits.get('model_scoped')
    if scoped is not None and not isinstance(scoped, list):
        invalid.append('model_scoped')
    else:
        for item in scoped or []:
            add(item, 'weekly', (item.get('display_name') or 'unknown') if isinstance(item, dict) else 'unknown')
    global_kinds = {w['kind'] for w in windows if not w.get('label')}
    if invalid:
        # Preserve any valid exhausted window even when another part of the report is broken.
        quota['reason'] = 'invalid_limits'
    elif global_kinds:
        quota['status'] = 'known'
        quota['fiveHourLimit'] = 'present' if 'fiveHour' in global_kinds else 'absent'
    else:
        quota['reason'] = 'global_limits_not_reported'
    return windows, quota


def usage_windows(body):
    return usage_report(body)[0]


def native_models(native):
    models = {}
    for item in native.get('models') or []:
        if not isinstance(item, dict): continue
        model = item.get('resolvedModel') or item.get('value')
        efforts = item.get('supportedEffortLevels')
        if isinstance(model, str) and isinstance(efforts, list):
            models[model] = {'model': model, 'efforts': [e for e in efforts if isinstance(e, str)]}
    return list(models.values())


class NativeSession:
    """One process: initialize, verify identity/quota, then and only then submit."""
    def __init__(self, directory, args, home=None, executable=None):
        self.home = Path(home or Path.home())
        self.directory = Path(directory)
        self.args = args
        self.executable = executable or native_executable(self.home)
        self.organization = args.get('organizationUuid')
        self.process = None
        self.pid = None
        self.stderr = None
        self.selector = None
        self.buffer = b''
        self.session_id = str(uuid.uuid4())
        self.deadline = None
        self.execution_deadline = None
        self.executing = False
        self.native_init = None
        self.proof = None

    def arguments(self):
        settings = {'forceLoginMethod': 'claudeai', 'fastMode': False,
                    'disableAllHooks': True, 'alwaysThinkingEnabled': True}
        if self.organization: settings['forceLoginOrgUUID'] = self.organization
        tools = 'Read,Glob,Grep' if self.args['mode'] == 'read' else 'Read,Glob,Grep,Edit,Write,Bash'
        # Bash in write mode still needs normal approval. No bypass permission mode.
        allowed = 'Read,Glob,Grep' if self.args['mode'] == 'read' else 'Read,Glob,Grep,Edit,Write'
        arguments = ['--safe-mode', '--restricted', '--setting-sources', '', '--settings', json.dumps(settings),
                '--strict-mcp-config', '--mcp-config', '{"mcpServers":{}}', '--disable-slash-commands',
                '--tools', tools, '--allowedTools', allowed, '--permission-mode', 'manual',
                '--model', self.args['model'], '--effort', self.args['effort'],
                '--session-id', getattr(self, 'session_id', str(uuid.uuid4())),
                '-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--no-session-persistence']
        if self.args.get('maxTurns', 0):
            arguments += ['--max-turns', str(self.args['maxTurns'])]
        return arguments

    def start(self):
        # Auth/setup remain bounded. execute() removes this deadline for normal runs.
        now = time.monotonic()
        timeout = self.args.get('timeoutSeconds', 0)
        self.execution_deadline = now + timeout if timeout else None
        self.deadline = now + min(timeout or 60, 60)
        # Diagnostics were never read. Discard them without limiting the run or growing a file.
        self.stderr = open(os.devnull, 'wb')
        try:
            self.process = subprocess.Popen([self.executable] + self.arguments(), cwd=self.args['worktree'],
                env=clean_environment(self.directory, self.home), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=self.stderr, start_new_session=True)
            self.pid = self.process.pid
            self.selector = selectors.DefaultSelector()
            self.selector.register(self.process.stdout, selectors.EVENT_READ)
        except OSError as exc:
            self.close(); raise TaskError('Could not start the native Claude CLI') from exc

    def send(self, message):
        try:
            self.process.stdin.write((json.dumps(message) + '\n').encode()); self.process.stdin.flush()
        except (BrokenPipeError, OSError) as exc:
            raise TaskError('Native Claude CLI closed before completing the request') from exc

    def next_event(self):
        while True:
            if self.deadline is not None and time.monotonic() >= self.deadline:
                if not self.executing: raise CLISetupTimeout('Native Claude CLI setup timed out')
                raise CLIStopped('CLI task reached its time limit')
            if b'\n' in self.buffer:
                line, self.buffer = self.buffer.split(b'\n', 1)
                if not line.strip(): continue
                try: event = json.loads(line)
                except ValueError as exc: raise TaskError('Native Claude CLI returned invalid JSON') from exc
                if not isinstance(event, dict): raise TaskError('Native Claude CLI returned invalid event')
                if event.get('type') == 'control_request':
                    # Noninteractive permissions fail closed. Never approve an unbounded tool request.
                    self.send({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': event.get('request_id'),
                              'response': {'behavior': 'deny', 'message': 'This operation requires explicit permission outside the bounded CLI task.'}}})
                    continue
                return event
            wait = .2 if self.deadline is None else min(.2, max(0, self.deadline - time.monotonic()))
            ready = self.selector.select(wait)
            if not ready:
                if self.process.poll() is not None: raise TaskError('Native Claude CLI exited without a complete response')
                continue
            chunk = os.read(self.process.stdout.fileno(), 65536)
            if not chunk: raise TaskError('Native Claude CLI exited without a complete response')
            self.buffer += chunk
            line_end = self.buffer.find(b'\n')
            if (line_end if line_end >= 0 else len(self.buffer)) > MAX_RECORD:
                raise TaskError('Native Claude CLI output exceeded the bounded limit')

    def control(self, subtype, **options):
        request_id = 'openaccs-' + str(uuid.uuid4())
        self.send({'type': 'control_request', 'request_id': request_id, 'request': {'subtype': subtype, **options}})
        while True:
            event = self.next_event()
            response = event.get('response') or {}
            if event.get('type') == 'control_response' and response.get('request_id') == request_id:
                if response.get('subtype') != 'success':
                    raise NativeControlRefused('Native Claude CLI refused the ' + subtype + ' request')
                return response.get('response') or {}

    def preflight(self, row):
        self.organization = row['membership']['organizationUuid']
        self.start()
        native = self.control('initialize')
        self.native_init = native
        verify_standard_speed(native)
        model = next((m for m in native.get('models', []) if m.get('resolvedModel') == self.args['model']
                      or m.get('value') == self.args['model']), None)
        if not self.args.get('_probeOnly') and (not model or self.args['effort'] not in model.get('supportedEffortLevels', [])):
            raise TaskError('Native CLI does not advertise the requested model and effort')
        # Startup reconciles native login metadata. Never trust auth status before initialization:
        # it can still describe the previous organization from an older login.
        settings = {'forceLoginMethod': 'claudeai', 'forceLoginOrgUUID': self.organization, 'fastMode': False}
        try:
            status = subprocess.run([self.executable, '--safe-mode', '--setting-sources', '', '--settings', json.dumps(settings), 'auth', 'status'],
                env=clean_environment(self.directory, self.home), cwd=self.args['worktree'],
                stdin=subprocess.DEVNULL, capture_output=True, timeout=min(20, max(1, self.deadline - time.monotonic())))
            if status.returncode or len(status.stdout) > MAX_RECORD: raise ValueError()
            auth = json.loads(status.stdout)
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            raise TaskError('Native Claude CLI authentication status is unavailable') from exc
        identity = verify_identity(metadata(self.directory, self.home), auth, native.get('account') or {}, row)
        try:
            windows, quota = usage_report(self.control('get_usage', skip_behaviors=True))
        except NativeControlRefused:
            windows, quota = usage_report(None)
            quota['reason'] = 'usage_request_refused'
        self.proof = {'identity': identity, 'windows': windows, 'quota': quota, 'models': native_models(native),
                      'settings': {'model': self.args['model'], 'effort': self.args['effort'], 'speed': 'standard',
                                   'verification': 'native_initialize_and_explicit_flags', 'fastMode': False,
                                   'fastModeState': native['fast_mode_state'], 'effortVerification': 'explicit_cli_flag',
                                   'configDirectory': str(self.directory)}}
        return self.proof

    def execute(self, prompt):
        if not self.proof: raise TaskError('Native CLI preflight is required before a task prompt')
        self.deadline = self.execution_deadline
        self.executing = True
        self.send({'type': 'user', 'message': {'role': 'user', 'content': prompt}, 'parent_tool_use_id': None,
                   'session_id': self.session_id})
        actual_session = None
        actual_model = None
        effort_verification = 'explicit_cli_flag'
        while True:
            event = self.next_event()
            if event.get('type') == 'system' and event.get('subtype') == 'init':
                actual_session = event.get('session_id'); actual_model = event.get('model')
                if actual_session != self.session_id or actual_model != self.args['model'] or ('effort' in event and event['effort'] != self.args['effort']):
                    raise TaskError('Native CLI settings mismatch: ' + json.dumps({'expected': {'sessionId': self.session_id, 'model': self.args['model'], 'effort': self.args['effort']}, 'observed': {'sessionId': actual_session, 'model': actual_model, 'effort': event.get('effort'), 'fastModeState': event.get('fast_mode_state')}}, sort_keys=True))
                verify_standard_speed(event)
                if 'effort' in event: effort_verification = 'native_system_init'
            if event.get('type') == 'assistant':
                message = event.get('message') or {}
                model = message.get('model')
                if model == '<synthetic>':
                    if event.get('session_id') not in (None, self.session_id):
                        raise TaskError('Native CLI provider response belongs to another session')
                    # The native CLI emits quota/auth failures as synthetic assistant
                    # messages, not model responses. Preserve the refusal and stop;
                    # neither this message nor a neutral synthetic reply proves completion.
                    text = '\n'.join(part['text'] for part in message.get('content', [])
                                     if isinstance(part, dict) and part.get('type') == 'text'
                                     and isinstance(part.get('text'), str))
                    code = event.get('error') or event.get('apiError') or 'synthetic_response'
                    return {'text': text or 'The native provider returned no model response',
                            'sessionId': self.session_id, 'model': actual_model, 'isError': True,
                            'subtype': 'provider_error', 'nativeCompletionVerified': False,
                            'providerError': {'code': code, 'reason': event.get('apiError'),
                                              'status': event.get('apiErrorStatus')},
                            'settingsVerification': 'native_initialize_and_explicit_flags',
                            'effortVerification': effort_verification}
                if model and model != self.args['model']:
                    raise TaskError('Native CLI used an unexpected model')
            if event.get('type') == 'result':
                verify_standard_speed(event)
                if event.get('session_id') != self.session_id or actual_session != self.session_id or actual_model != self.args['model']:
                    raise TaskError('Native CLI result lacks matching session and model evidence')
                usage = event.get('modelUsage') or {}
                if usage and any(model != self.args['model'] for model in usage):
                    raise TaskError('Native CLI result includes an unexpected model')
                return {'text': event.get('result') or '', 'sessionId': self.session_id, 'model': actual_model,
                        'isError': bool(event.get('is_error')), 'subtype': event.get('subtype'),
                        'numTurns': event.get('num_turns'), 'durationMs': event.get('duration_ms'),
                        'permissionDenials': event.get('permission_denials') or [],
                        'nativeCompletionVerified': event.get('subtype') == 'success' and not event.get('is_error'),
                        'settingsVerification': 'native_initialize_and_explicit_flags', 'effortVerification': effort_verification}

    def close(self):
        stopped = True
        if self.process:
            try:
                if self.process.stdin and not self.process.stdin.closed: self.process.stdin.close()
                # Stream-json can wait for more turns after result. Stop only our process group.
                try: self.process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    try: os.killpg(self.process.pid, signal.SIGTERM)
                    except ProcessLookupError: pass
                    try: self.process.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        try: os.killpg(self.process.pid, signal.SIGKILL)
                        except ProcessLookupError: pass
                        self.process.wait(timeout=2)
                # A child may outlive its CLI parent; never leave a tool subprocess behind.
                try: os.killpg(self.process.pid, signal.SIGKILL)
                except ProcessLookupError: pass
            except (OSError, subprocess.TimeoutExpired): stopped = False
            if self.process.stdout: self.process.stdout.close()
        if self.selector: self.selector.close()
        if self.stderr: self.stderr.close()
        return stopped


class CLIEngine:
    def __init__(self, home=None, runtime=None, accounts_reader=None, session_factory=NativeSession, adapters=None, quota_reader=None):
        self.home = Path(home or Path.home()).expanduser().resolve()
        self.support = self.home / 'Library/Application Support/OpenAccs'
        self.runtime = runtime or Runtime(root=self.support / 'Tasks')
        self.accounts_reader = accounts_reader or self.saved_accounts
        self.session_factory = session_factory
        self.quota_reader = quota_reader or (lambda: accounts_from_cli(False) if self.home == Path.home().resolve() else [])
        if adapters is None:
            try:
                from codex_cli import CodexAdapter
                adapters = {'codex': CodexAdapter(home=self.home)}
            except ImportError: adapters = {}
        self.adapters = adapters

    def saved_accounts(self, refresh=False):
        try: stored = json.loads(file_bytes(self.support / 'accounts.json'))
        except (OSError, ValueError, TaskError) as exc: raise TaskError('OpenAccs saved accounts are unavailable') from exc
        if not isinstance(stored, list): raise TaskError('OpenAccs saved accounts are invalid')
        rows = []
        for saved in stored:
            if saved.get('provider') != 'claude': continue
            info = saved.get('claude') or {}
            member = {k: info[k] for k in ('accountUuid', 'organizationUuid', 'email', 'organizationName') if info.get(k)}
            # Desktop discovery persists the canonical membership. Historical session
            # folders cannot establish which organization this saved row represents.
            rows.append({'id': saved['id'], 'provider': 'claude', 'label': saved.get('label'),
                         'membership': member, 'cliConfigDir': info.get('cliConfigDir')})
        return rows

    def directories(self, rows):
        dirs = [Path(row['cliConfigDir']) for row in rows if row.get('cliConfigDir')]
        root = self.support / 'Claude Code'
        dirs += list(root.glob('*')) if root.is_dir() else []
        dirs += list((self.support / 'Claude').glob('*/Code'))
        dirs.append(self.home / '.claude')
        result = []
        for path in dirs:
            # Preserve the literal config path because it selects the Keychain namespace.
            if path.is_absolute() and path.is_dir() and str(path) not in result and path.resolve() == path:
                result.append(str(path))
        return result

    def login_plan(self, account_id):
        rows = self.accounts_reader(False)
        row = next((r for r in rows if r.get('id') == account_id), None)
        if row is None:
            for adapter in self.adapters.values():
                matches = [r for r in adapter.accounts(False) if r.get('id') == account_id]
                if matches: return adapter.login_plan(account_id)
            raise TaskError('Exact saved account ID is unavailable')
        member = row.get('membership') or {}
        if not member.get('accountUuid') or not member.get('organizationUuid'):
            raise TaskError('Add an exact organization membership before connecting its CLI')
        directory = str(self.support / 'Claude Code' / ('cli-' + account_id))
        settings = json.dumps({'forceLoginMethod': 'claudeai', 'forceLoginOrgUUID': member['organizationUuid']}, separators=(',', ':'))
        executable = native_executable(self.home)
        argv = ['env', 'CLAUDE_CONFIG_DIR=' + directory, executable, '--setting-sources', '', '--settings', settings, 'auth', 'login', '--claudeai']
        if member.get('email'): argv += ['--email', member['email']]
        return {'accountId': account_id, 'provider': 'claude', 'membership': member, 'configDirectory': directory,
                'command': 'mkdir -p ' + shlex.quote(directory) + ' && ' + shlex.join(argv), 'argv': argv,
                'requiresInteractiveLogin': True, 'changesDesktopLogin': False,
                'note': 'Sign in through the native CLI once. The organization is preselected, not enforced. Native identity is checked before execution; this command never transfers credentials.'}

    def _probe_args(self, directory):
        return {'mode': 'read', 'model': MODEL, 'effort': 'max', 'speed': 'standard', 'maxTurns': 1,
                'timeoutSeconds': 60, 'worktree': str(directory), '_probeOnly': True}

    @staticmethod
    def same_membership(row, identity):
        expected = row.get('membership') or {}
        return all(expected.get(k) and identity.get(k)
                   and str(expected[k]).casefold() == str(identity[k]).casefold()
                   for k in ('accountUuid', 'organizationUuid'))

    def candidates(self, row, rows):
        # Empty login folders are not authenticated profiles. Never start a native client
        # there while merely looking for a usable account.
        return [directory for directory in self.directories(rows)
                if self.same_membership(row, metadata(Path(directory), self.home))]

    def supplement_quota(self, row, proof, snapshots=None):
        """Reuse fresh, exactly attributed OpenAccs usage when native telemetry is absent.

        This reads numbers only; desktop identity never substitutes for CLI auth.
        """
        if proof.get('quota', {}).get('status') != 'unknown': return proof
        if snapshots is None:
            try: snapshots = self.quota_reader()
            except (TaskError, OSError, ValueError): return proof
        for snapshot in snapshots:
            if not isinstance(snapshot, dict): continue
            member = snapshot.get('membership') or {}
            observed = {'accountUuid': member.get('observedAccountUuid'),
                        'organizationUuid': member.get('observedOrganizationUuid')}
            measured = timestamp(snapshot.get('asOf'))
            if (snapshot.get('id') != row['id'] or snapshot.get('error') or snapshot.get('needsSignIn')
                    or member.get('verified') is not True or not self.same_membership(row, member)
                    or not self.same_membership(row, observed) or measured is None
                    or not -30 <= time.time() - measured <= 300): continue
            windows = snapshot.get('windows') or []
            global_kinds = {w.get('kind') for w in windows if isinstance(w, dict) and is_global_window(w)}
            if 'weekly' not in global_kinds: continue
            if any(not isinstance(w, dict) or type(w.get('leftPercent')) not in (int, float)
                   or not math.isfinite(w['leftPercent']) or not 0 <= w['leftPercent'] <= 100 for w in windows): continue
            # Preserve fresh native constraints without rejuvenating old exhausted caps.
            native_observed = timestamp(proof.get('quota', {}).get('observedAt', proof.get('asOf')))
            native_fresh = native_observed is not None and -30 <= time.time() - native_observed <= 300
            native_windows = list(proof.get('windows') or []) if native_fresh else []
            combined = list(windows) + native_windows
            observed = min(measured, native_observed) if native_windows else measured
            has_five_hour = any(w.get('kind') == 'fiveHour' and is_global_window(w) for w in combined if isinstance(w, dict))
            # Older desktop snapshots omit malformed fields. Only the verified Ultra
            # plan can establish no five-hour cap from that normalized weekly-only data.
            ultra = 'ultra' in str(proof.get('identity', {}).get('nativePlan') or '').lower()
            return dict(proof, windows=combined, quota={'status': 'known', 'source': 'openaccs_membership_usage',
                'observedAt': observed, 'fiveHourLimit': 'present' if has_five_hour else 'absent' if ultra else 'unknown'})
        return proof

    def selected_account_id(self, provider, rows):
        if provider == 'claude':
            directory = Path(os.environ.get('CLAUDE_CONFIG_DIR') or self.home / '.claude').expanduser()
            who = metadata(directory, self.home)
            matches = [r['id'] for r in rows if r.get('provider') == provider and self.same_membership(r, who)]
        else:
            from codex_cli import identity_at, matches as matches_codex
            directory = Path(os.environ.get('CODEX_HOME') or self.home / '.codex').expanduser()
            who = identity_at(directory)
            matches = [r['id'] for r in rows if r.get('provider') == provider and matches_codex(r, who)]
        return matches[0] if len(matches) == 1 else None

    @staticmethod
    def provider_for_model(model):
        if model.startswith('claude-'): return 'claude'
        if model.startswith(('gpt-', 'o1', 'o3', 'o4')): return 'codex'
        raise TaskError('Use an explicit native Claude or Codex model identifier')

    def select(self, model, effort='max', account_id='auto'):
        provider = self.provider_for_model(model)
        rows = self.accounts(True, provider=provider)['accounts']
        if account_id == 'selected':
            account_id = self.selected_account_id(provider, rows)
            if not account_id: raise TaskError('The selected native CLI login has no exact saved membership; choose an account UUID or connect it first')
        return select_account(rows, provider=provider, model=model, effort=effort,
                              account_id=None if account_id == 'auto' else account_id)

    def accounts(self, refresh=False, provider=None):
        rows = self.accounts_reader(False)
        if provider and provider != 'claude': rows = []
        result = [dict(row, cliReady=False, execution='cli', blockedBy=['cli_sign_in_required']) for row in rows]
        snapshots = None
        for item in result:
            if not all((item.get('membership') or {}).get(k) for k in ('accountUuid', 'organizationUuid')):
                item['blockedBy'] = ['membership_identity_missing']
                continue
            directory = Path(item.get('cliConfigDir') or self.support / 'Claude Code' / ('cli-' + item['id']))
            who = metadata(directory, self.home)
            if all(who.get(k) for k in ('accountUuid', 'organizationUuid')) and not self.same_membership(item, who):
                item.update(cliAuthentication='wrong_membership', blockedBy=['cli_wrong_membership'],
                            error='The saved CLI profile belongs to another membership. Connect the intended membership.')
        # Probe a directory at most once. A profile record can select a candidate but
        # cannot establish readiness; only native initialization/auth/usage can do so.
        for directory in self.directories(rows):
            who = metadata(Path(directory), self.home)
            matching = [item for item in result if self.same_membership(item, who)
                        and item.get('cliAuthentication') != 'verified']
            if not matching: continue
            for item in matching:
                for key in ('identity', 'windows', 'settings', 'asOf', 'error', 'quota', 'models'): item.pop(key, None)
                item.update(cliReady=False, cliConfigDir=directory, cliAuthentication='unverified', blockedBy=['cli_verification_required'])
            if not refresh: continue
            session = None
            try:
                session = self.session_factory(Path(directory), self._probe_args(directory), home=self.home)
                proof = session.preflight(matching[0])
                if proof.get('quota', {}).get('status') == 'unknown' and snapshots is None:
                    try: snapshots = self.quota_reader()
                    except (TaskError, OSError, ValueError): snapshots = []
                for item in matching:
                    current = self.supplement_quota(item, proof, snapshots)
                    blocked = quota_blockers(dict(item, **current, asOf=time.time()), '')
                    item.update(current, cliReady=not blocked, cliAuthentication='verified',
                                asOf=datetime.now(timezone.utc).isoformat(), blockedBy=blocked)
            except TaskError as exc:
                for item in matching:
                    item.update(cliReady=False, cliAuthentication='verification_failed', blockedBy=['cli_verification_failed'], error=str(exc))
            finally:
                if session and not session.close():
                    raise TaskError('Native CLI probe could not be stopped; no account can be reported ready')
        for item in result:
            if item['blockedBy'] in (['cli_sign_in_required'], ['cli_wrong_membership']):
                try: item['loginCommand'] = self.login_plan(item['id'])['command']
                except TaskError: pass
        for name, adapter in self.adapters.items():
            if provider is None or provider == name: result += adapter.accounts(refresh)
        for name in {r['provider'] for r in result}:
            selected = self.selected_account_id(name, result)
            for item in result:
                if item['provider'] == name: item['isSelected'] = item['id'] == selected
        return {'accounts': result, 'execution': 'cli'}

    @staticmethod
    def gate_row(row, proof):
        member = dict(row['membership'], verified=True, selected=True,
                      observedAccountUuid=proof['identity'].get('accountUuid'),
                      observedOrganizationUuid=proof['identity'].get('organizationUuid'))
        return dict(row, membership=member, windows=proof['windows'], asOf=time.time(), needsSignIn=False)

    def _request(self, args):
        task_id = bounded_text(args.get('taskId'), 'taskId', 64)
        if not task_id.startswith('cli-'): task_id = 'cli-' + task_id
        self.runtime.path(task_id)
        worktree = Path(bounded_text(args.get('worktree'), 'worktree', 4096)).expanduser().resolve()
        if not worktree.is_dir() or worktree in (Path('/'), self.home): raise TaskError('Use an existing scoped worktree')
        request = {key: bounded_text(args.get(key), key, 65536 if key == 'prompt' else 256)
                   for key in ('sourceRevision', 'prompt', 'model', 'effort', 'speed', 'mode')}
        request['accountId'] = bounded_text(args.get('accountId', 'selected'), 'accountId', 256)
        request['worktree'] = str(worktree)
        if request['mode'] not in ('read', 'write'): raise TaskError('Use read or write mode')
        if request['effort'] not in ('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra') or request['speed'] != 'standard':
            raise TaskError('Use an explicit supported effort and Standard speed')
        for key in ('timeoutSeconds', 'maxTurns'):
            value = args.get(key, 0)
            if type(value) is not int or value < 0: raise TaskError('Invalid ' + key)
            request[key] = value
        return task_id, request

    def run(self, args):
        task_id, request = self._request(args)
        with self.runtime.locked():
            if self.runtime.path(task_id).exists():
                existing = self.runtime.read(task_id)
                if existing.get('execution') != 'cli' or existing.get('request') != request:
                    raise TaskError('Task ID already belongs to a different request')
                return existing
        selection = None
        account_id = request['accountId']
        if account_id in ('auto', 'selected'):
            selection = self.select(request['model'], effort=request['effort'], account_id=account_id)
            account_id = selection['accountId']
        rows = self.accounts_reader(False)
        row = next((r for r in rows if r.get('id') == account_id), None)
        adapter = None
        if row is None:
            for provider, candidate in self.adapters.items():
                matches = [r for r in candidate.accounts(False) if r.get('id') == account_id]
                if matches: row = matches[0]; adapter = candidate; break
        if row is None: raise TaskError('Exact saved account ID is unavailable')
        revision = source_revision(request['worktree'], request['sourceRevision'])
        task = {'id': task_id, 'execution': 'cli', 'provider': row['provider'], 'request': request, 'target': row,
                'selection': selection or {'accountId': account_id, 'policy': 'selected', 'reason': 'Explicit account'},
                'state': 'preflight', 'attempt': 1, 'createdAt': time.time(), 'source': revision, 'round': 0,
                'nativeLaunchPerformed': False, 'nativeCompletionVerified': False, 'leaseHeld': False, 'artifacts': [],
                'outputDirectory': str(self.runtime.root / task_id / 'artifacts')}
        with self.runtime.locked():
            if self.runtime.path(task_id).exists(): raise TaskError('Task ID was claimed concurrently')
            self.runtime.reserve(task)
            output = Path(task['outputDirectory']); output.mkdir(parents=True, exist_ok=True, mode=0o700)
            if output.resolve() != output: raise TaskError('Task output must not traverse symlinks')
            self.runtime.save(task)
        session = None
        stopped = True
        result = None
        previous_handler = None
        terminated = False
        if threading.current_thread() is threading.main_thread():
            previous_handler = signal.getsignal(signal.SIGTERM)
            def terminate(signum, frame):
                raise SystemExit(128 + signum)
            signal.signal(signal.SIGTERM, terminate)
        try:
            proof = None
            if adapter:
                session = adapter.open(row, request)
                proof = session.preflight(row)
                blocked = sorted(set(proof.get('blockedBy', []) + quota_blockers(dict(row, **proof, asOf=time.time()), request['model'])))
            else:
                last_error = None
                for directory in self.candidates(row, rows):
                    session = self.session_factory(Path(directory), request, home=self.home)
                    try:
                        proof = session.preflight(row); break
                    except CLIStopped:
                        raise
                    except TaskError as exc:
                        last_error = exc
                        if not session.close():
                            raise TaskError('Native CLI process could not be stopped after preflight')
                        session = None
                if not session:
                    if last_error is not None: raise last_error
                    raise TaskError('No authenticated CLI matches the exact account and organization; use cli_login_plan')
                proof = self.supplement_quota(row, proof)
                blocked = quota_blockers(dict(row, **proof, asOf=time.time()), request['model'])
            task.update(identity=proof['identity'], windows=proof.get('windows', []), settings=proof['settings'],
                        quota=proof.get('quota', {'status': 'known' if proof.get('windows') else 'unknown'}),
                        pid=session.pid, blockedBy=blocked)
            if blocked:
                task['state'] = 'blocked'
            else:
                task.update(state='running', nativeLaunchPerformed=True)
                with self.runtime.locked(): self.runtime.save(task)
                result = session.execute(request['prompt'])
                task.update(state='failed' if result.get('isError') else 'completed', result=result,
                            nativeCompletionVerified=result.get('nativeCompletionVerified', not result.get('isError')))
        except CLISetupTimeout as exc:
            task.update(state='blocked', nativeLaunchPerformed=False, error=str(exc))
        except CLIStopped as exc:
            task.update(state='timed_out', error=str(exc))
        except TaskError as exc:
            task.update(state='failed' if task['nativeLaunchPerformed'] else 'blocked', error=str(exc))
        except SystemExit:
            terminated = True
            task.update(state='interrupted', error='CLI caller was terminated; owned process group stopped')
        except KeyboardInterrupt:
            task.update(state='interrupted', error='CLI caller was interrupted; owned process group stopped')
        except Exception:
            task.update(state='failed', error='Native CLI execution failed; inspect the recorded task without retrying automatically')
        finally:
            if session: stopped = session.close()
            if session: task['pid'] = session.pid
            task['processStopped'] = stopped
            task['leaseHeld'] = not stopped
            if not stopped: task['state'] = 'stop_required'
            task['finishedAt'] = time.time()
            evidence = {'id': task_id, 'provider': row['provider'], 'accountId': row['id'], 'state': task['state'],
                        'identity': task.get('identity'), 'settings': task.get('settings'), 'windows': task.get('windows'),
                        'result': result, 'error': task.get('error'), 'processStopped': stopped}
            artifact = output / 'result.json'
            data = json.dumps(evidence, ensure_ascii=False, indent=2).encode()
            if len(data) > MAX_FILE: data = json.dumps({'error': 'Result evidence exceeded storage limit'}).encode()
            fd = os.open(artifact, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, 'O_NOFOLLOW', 0), 0o600)
            with os.fdopen(fd, 'wb') as file: file.write(data)
            task['artifacts'] = [{'path': str(artifact), 'sha256': digest(artifact)}]
            # Keep the durable task compact; full output lives in the hashed artifact.
            if task.get('result') and len(json.dumps(task['result'])) > 65536:
                task['result'] = {k: v for k, v in task['result'].items() if k != 'text'}
                task['result']['textTruncated'] = True
            with self.runtime.locked(): self.runtime.save(task)
            if previous_handler is not None: signal.signal(signal.SIGTERM, previous_handler)
        if terminated: raise SystemExit(128 + signal.SIGTERM)
        return task

    def result(self, task_id):
        record_id = task_id if task_id.startswith('cli-') else 'cli-' + task_id
        task = self.runtime.status(record_id)
        if task.get('execution') != 'cli': raise TaskError('This is not a CLI task')
        for artifact in task.get('artifacts', []):
            if digest(artifact['path']) != artifact['sha256']: raise TaskError('CLI result artifact changed since completion')
        return task
