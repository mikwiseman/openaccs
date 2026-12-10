import copy
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
import subprocess
import signal
import time
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1] / 'scripts'))
from cli_runtime import (CLIEngine, NativeSession, CLIStopped, CLISetupTimeout, NativeControlRefused, clean_environment,
                         verify_identity, usage_report, usage_windows, verify_standard_speed)
from runtime import Runtime, TaskError

ACCOUNT = '11111111-1111-4111-8111-111111111111'
ORG = '22222222-2222-4222-8222-222222222222'
ROW_ID = '33333333-3333-4333-8333-333333333333'
TEAM_ORG = '55555555-5555-4555-8555-555555555555'
TEAM_ROW_ID = '66666666-6666-4666-8666-666666666666'
MODEL = 'claude-fable-5-1'


def row():
    return {'id': ROW_ID, 'provider': 'claude', 'label': 'Personal',
            'membership': {'accountUuid': ACCOUNT, 'organizationUuid': ORG, 'email': 'test@example.com'}}


def proof():
    return {'identity': {'accountUuid': ACCOUNT, 'organizationUuid': ORG, 'email': 'test@example.com'},
            'windows': [{'kind': 'fiveHour', 'leftPercent': 100}, {'kind': 'weekly', 'leftPercent': 75}],
            'settings': {'model': MODEL, 'effort': 'max', 'speed': 'standard', 'verification': 'native_initialize_and_explicit_flags'}}


class FakeSession:
    def __init__(self, directory, args, home=None, executable=None):
        self.args = args; self.directory = directory; self.pid = 123; self.executed = False; self.closed = False
    def preflight(self, requested): return copy.deepcopy(proof())
    def execute(self, prompt):
        self.executed = True
        return {'text': 'fixture answer', 'sessionId': '44444444-4444-4444-8444-444444444444',
                'model': MODEL, 'isError': False, 'exitCode': 0}
    def close(self): self.closed = True; return True


class IsolationTests(unittest.TestCase):
    def test_clean_environment_removes_provider_and_nested_cli_overrides(self):
        source = {'PATH': '/bin', 'HOME': '/tmp/home', 'ANTHROPIC_API_KEY': 'never-output',
                  'CLAUDE_CONFIG_DIR': '/wrong', 'CLAUDE_CODE_OAUTH_TOKEN': 'never-output',
                  'AWS_ACCESS_KEY_ID': 'never-output', 'GOOGLE_APPLICATION_CREDENTIALS': '/wrong',
                  'CLAUDECODE': '1'}
        result = clean_environment(Path('/tmp/home/.claude'), Path('/tmp/home'), source)
        self.assertNotIn('CLAUDE_CONFIG_DIR', result)
        self.assertNotIn('ANTHROPIC_API_KEY', result)
        self.assertNotIn('CLAUDE_CODE_OAUTH_TOKEN', result)
        self.assertNotIn('CLAUDECODE', result)
        self.assertEqual(clean_environment(Path('/tmp/custom'), Path('/tmp/home'), source)['CLAUDE_CONFIG_DIR'], '/tmp/custom')

    def test_account_org_email_mismatch_and_api_billing_are_rejected(self):
        metadata = {'accountUuid': ACCOUNT, 'organizationUuid': ORG, 'emailAddress': 'test@example.com', 'organizationName': 'Personal Org'}
        status = {'loggedIn': True, 'authMethod': 'claude.ai', 'apiProvider': 'firstParty', 'email': 'test@example.com', 'orgId': ORG, 'subscriptionType': 'max'}
        native = {'email': 'test@example.com', 'organization': 'Personal Org', 'subscriptionType': 'Claude Max', 'apiProvider': 'firstParty'}
        self.assertEqual(verify_identity(metadata, status, native, row())['accountUuid'], ACCOUNT)
        for key, value in [('organizationUuid', 'different'), ('accountUuid', 'different')]:
            bad = dict(metadata, **{key: value})
            with self.assertRaises(TaskError): verify_identity(bad, status, native, row())
        for changes in ({'orgId': 'different'}, {'email': 'other@example.com'}, {'loggedIn': False},
                        {'apiKeySource': 'env'}, {'subscriptionType': 'api'}):
            with self.assertRaises(TaskError): verify_identity(metadata, dict(status, **changes), native, row())
        with self.assertRaises(TaskError): verify_identity(metadata, status, dict(native, organization='Team Org'), row())

    def test_native_usage_preserves_reported_windows_without_requiring_five_hour(self):
        body = {'rate_limits_available': True, 'rate_limits': {'five_hour': {'utilization': 3}, 'seven_day': {'utilization': 25},
                'model_scoped': [{'display_name': 'Fable', 'utilization': 100}]}}
        self.assertEqual(usage_windows(body)[-1]['leftPercent'], 0)
        weekly = {'rate_limits_available': True, 'rate_limits': {'five_hour': None, 'seven_day': {'utilization': 25}}}
        self.assertEqual(usage_windows(weekly), [{'kind': 'weekly', 'usedPercent': 25, 'leftPercent': 75}])
        self.assertEqual(usage_windows({'rate_limits_available': False}), [])
        self.assertEqual(usage_windows({'rate_limits_available': True, 'rate_limits': None}), [])

    def test_native_subscription_plans_are_not_limited_to_max_and_team(self):
        metadata = {'accountUuid': ACCOUNT, 'organizationUuid': ORG, 'emailAddress': 'test@example.com', 'organizationName': 'Personal Org'}
        status = {'loggedIn': True, 'authMethod': 'claude.ai', 'apiProvider': 'firstParty', 'email': 'test@example.com', 'orgId': ORG}
        native = {'email': 'test@example.com', 'organization': 'Personal Org', 'subscriptionType': 'Claude Ultra', 'apiProvider': 'firstParty'}
        for plan in ('pro', 'max', 'ultra', 'team', 'enterprise'):
            with self.subTest(plan=plan):
                identity = verify_identity(metadata, dict(status, subscriptionType=plan), native, row())
                self.assertEqual(identity['subscriptionType'], plan)
                self.assertEqual(identity['nativePlan'], 'Claude Ultra')

    def test_broken_quota_fields_never_hide_a_known_exhausted_window(self):
        for invalid in (True, float('nan'), -1, 101, '10'):
            with self.subTest(invalid=invalid):
                windows, quota = usage_report({'rate_limits_available': True, 'rate_limits': {
                    'five_hour': {'utilization': invalid}, 'seven_day': {'utilization': 100}}})
                self.assertEqual(windows, [{'kind': 'weekly', 'usedPercent': 100, 'leftPercent': 0}])
                self.assertEqual(quota['status'], 'unknown')
                self.assertEqual(quota['fiveHourLimit'], 'unknown')
                self.assertEqual(quota['reason'], 'invalid_limits')

    def test_empty_and_malformed_reports_never_claim_a_missing_five_hour_cap(self):
        for body in (None, [], {}, {'rate_limits_available': True, 'rate_limits': {}},
                     {'rate_limits_available': True, 'rate_limits': {'model_scoped': 'broken'}}):
            with self.subTest(body=body):
                windows, quota = usage_report(body)
                self.assertEqual(windows, [])
                self.assertEqual(quota['status'], 'unknown')
                self.assertEqual(quota['fiveHourLimit'], 'unknown')

    def test_legacy_model_windows_preserve_exhaustion(self):
        windows, quota = usage_report({'rate_limits_available': True, 'rate_limits': {
            'five_hour': {'utilization': 10}, 'seven_day': {'utilization': 20},
            'seven_day_opus': {'utilization': 100}, 'seven_day_sonnet': {'utilization': 25}}})
        self.assertEqual(quota['status'], 'known')
        self.assertEqual({w.get('label'): w['leftPercent'] for w in windows if w.get('label')},
                         {'Opus': 0, 'Sonnet': 75})

    def test_read_tools_and_settings_cannot_escape_through_project_customizations(self):
        session = NativeSession.__new__(NativeSession)
        session.args = {'mode': 'read', 'model': MODEL, 'effort': 'max', 'maxTurns': 2}
        session.organization = ORG
        command = session.arguments()
        self.assertIn('--safe-mode', command); self.assertIn('--restricted', command)
        self.assertEqual(command[command.index('--tools')+1], 'Read,Glob,Grep')
        self.assertIn('--strict-mcp-config', command)
        self.assertEqual(command[command.index('--setting-sources')+1], '')
        settings = json.loads(command[command.index('--settings')+1])
        self.assertIs(settings['fastMode'], False)
        self.assertNotIn('--dangerously-skip-permissions', command)

    def test_claude_turn_cap_is_opt_in(self):
        session = NativeSession.__new__(NativeSession)
        session.organization = ORG
        for turns in (None, 0, 100):
            session.args = {'mode': 'read', 'model': MODEL, 'effort': 'max'}
            if turns is not None: session.args['maxTurns'] = turns
            command = session.arguments()
            if turns:
                self.assertEqual(command[command.index('--max-turns')+1], '100')
            else:
                self.assertNotIn('--max-turns', command)


class NativeExecutionTests(unittest.TestCase):
    def preflight_session(self, usage, model='claude-opus-5-5', probe=False):
        session = NativeSession(Path('/tmp/home/.claude'), {'worktree': '/tmp', 'mode': 'read', 'model': model,
                                'effort': 'max', 'timeoutSeconds': 30, 'maxTurns': 1, '_probeOnly': probe},
                                home='/tmp/home', executable='/bin/true')
        session.start = lambda: None
        session.deadline = time.monotonic() + 30
        native = {'account': {'email': 'test@example.com', 'organization': 'Personal Org',
                              'subscriptionType': 'Claude Ultra', 'apiProvider': 'firstParty'},
                  'fast_mode_state': 'off', 'models': [{'value': 'opus', 'resolvedModel': 'claude-opus-5-5',
                                                       'supportedEffortLevels': ['low', 'max']}]}
        def control(name, **options):
            if name == 'initialize': return native
            if isinstance(usage, Exception): raise usage
            return usage
        session.control = control
        status = {'loggedIn': True, 'authMethod': 'claude.ai', 'apiProvider': 'firstParty',
                  'email': 'test@example.com', 'orgId': ORG, 'subscriptionType': 'max'}
        meta = {'accountUuid': ACCOUNT, 'organizationUuid': ORG, 'emailAddress': 'test@example.com', 'organizationName': 'Personal Org'}
        completed = subprocess.CompletedProcess([], 0, stdout=json.dumps(status).encode())
        with patch('cli_runtime.metadata', return_value=meta), patch('cli_runtime.subprocess.run', return_value=completed):
            return session.preflight(row())

    def test_native_preflight_keeps_identity_when_limits_are_not_reported(self):
        report = self.preflight_session({'rate_limits_available': True, 'rate_limits': None})
        self.assertEqual(report['identity']['accountUuid'], ACCOUNT)
        self.assertEqual(report['identity']['nativePlan'], 'Claude Ultra')
        self.assertEqual(report['windows'], [])
        self.assertEqual(report['quota']['status'], 'unknown')
        self.assertEqual(report['quota']['fiveHourLimit'], 'unknown')
        self.assertEqual(report['models'], [{'model': 'claude-opus-5-5', 'efforts': ['low', 'max']}])

    def test_native_preflight_distinguishes_weekly_only_from_unknown(self):
        report = self.preflight_session({'rate_limits_available': True,
                    'rate_limits': {'five_hour': None, 'seven_day': {'utilization': 20}}})
        self.assertEqual(report['quota']['status'], 'known')
        self.assertEqual(report['quota']['fiveHourLimit'], 'absent')
        self.assertEqual(report['windows'][0]['leftPercent'], 80)

    def test_account_probe_does_not_require_fable_when_native_catalog_differs(self):
        report = self.preflight_session({'rate_limits_available': False}, model=MODEL, probe=True)
        self.assertEqual(report['identity']['accountUuid'], ACCOUNT)
        with self.assertRaisesRegex(TaskError, 'model and effort'):
            self.preflight_session({'rate_limits_available': False}, model=MODEL)

    def test_quota_timeout_cannot_turn_into_a_ready_session(self):
        with self.assertRaises(CLIStopped): self.preflight_session(CLIStopped('time limit'))

    def test_quota_refusal_is_unknown_but_transport_errors_still_block(self):
        report = self.preflight_session(NativeControlRefused('unsupported control'))
        self.assertEqual(report['quota']['reason'], 'usage_request_refused')
        self.assertEqual(report['quota']['status'], 'unknown')
        with self.assertRaisesRegex(TaskError, 'closed'):
            self.preflight_session(TaskError('Native CLI closed'))

    def test_standard_speed_requires_native_off_readback(self):
        self.assertEqual(verify_standard_speed({'fast_mode_state': 'off'}), 'off')
        for value in ('on', 'cooldown', None, False):
            with self.assertRaises(TaskError): verify_standard_speed({'fast_mode_state': value})

    def session(self, events):
        session = NativeSession.__new__(NativeSession)
        session.proof = proof(); session.session_id = '44444444-4444-4444-8444-444444444444'
        session.args = {'model': MODEL, 'effort': 'max'}
        session.execution_deadline = None
        session.send = lambda message: None
        iterator = iter(events); session.next_event = lambda: next(iterator)
        return session

    def test_actual_model_session_effort_and_speed_must_match(self):
        init = {'type': 'system', 'subtype': 'init', 'session_id': '44444444-4444-4444-8444-444444444444',
                'model': MODEL, 'effort': 'max', 'fast_mode_state': 'off'}
        result = {'type': 'result', 'session_id': init['session_id'], 'subtype': 'success', 'result': 'Done',
                  'is_error': False, 'fast_mode_state': 'off', 'modelUsage': {MODEL: {'inputTokens': 10}}}
        self.assertTrue(self.session([init, result]).execute('review')['nativeCompletionVerified'])
        without_effort = {k:v for k,v in init.items() if k != 'effort'}
        self.assertEqual(self.session([without_effort, result]).execute('review')['effortVerification'], 'explicit_cli_flag')
        for key, value in [('model', 'fallback'), ('session_id', 'other'), ('effort', 'low'), ('fast_mode_state', 'on')]:
            with self.assertRaises(TaskError): self.session([dict(init, **{key:value}), result]).execute('review')
        with self.assertRaises(TaskError): self.session([init, dict(result, fast_mode_state='on')]).execute('review')
        with self.assertRaises(TaskError): self.session([init, dict(result, modelUsage={'fallback':{}})]).execute('review')
        with self.assertRaises(TaskError): self.session([result]).execute('review')

    def test_synthetic_provider_rejection_preserves_the_actual_failure(self):
        init = {'type': 'system', 'subtype': 'init', 'session_id': '44444444-4444-4444-8444-444444444444',
                'model': MODEL, 'effort': 'max', 'fast_mode_state': 'off'}
        error = {'type': 'assistant', 'session_id': init['session_id'], 'error': 'rate_limit',
                 'apiError': 'usage_limit_reached', 'apiErrorStatus': 429, 'isApiErrorMessage': True,
                 'message': {'model': '<synthetic>', 'role': 'assistant',
                             'content': [{'type': 'text', 'text': "You've hit your 5-hour limit"}]}}
        answer = self.session([init, error]).execute('review')
        self.assertTrue(answer['isError'])
        self.assertFalse(answer['nativeCompletionVerified'])
        self.assertEqual(answer['text'], "You've hit your 5-hour limit")
        self.assertEqual(answer['providerError']['code'], 'rate_limit')
        self.assertEqual(answer['providerError']['reason'], 'usage_limit_reached')
        with self.assertRaisesRegex(TaskError, 'unexpected model'):
            self.session([init, dict(error, message=dict(error['message'], model='claude-other'))]).execute('review')
        with self.assertRaisesRegex(TaskError, 'session'):
            self.session([init, dict(error, session_id='another-session')]).execute('review')

    def test_synthetic_non_error_response_can_never_claim_success(self):
        init = {'type': 'system', 'subtype': 'init', 'session_id': '44444444-4444-4444-8444-444444444444',
                'model': MODEL, 'effort': 'max', 'fast_mode_state': 'off'}
        event = {'type': 'assistant', 'message': {'model': '<synthetic>',
                 'content': [{'type': 'text', 'text': 'No response requested.'}]}}
        answer = self.session([init, event]).execute('review')
        self.assertTrue(answer['isError'])
        self.assertFalse(answer['nativeCompletionVerified'])

    def test_timeout_closes_real_owned_process_group(self):
        with tempfile.TemporaryDirectory() as directory:
            session = NativeSession(Path(directory), {'worktree':directory, 'timeoutSeconds':.1}, executable=sys.executable)
            session.arguments = lambda: ['-c', 'import time; time.sleep(60)']
            session.start()
            session.executing = True
            with self.assertRaises(CLIStopped): session.next_event()
            self.assertTrue(session.close())
            self.assertIsNotNone(session.process.returncode)
            with self.assertRaises(ProcessLookupError): os.killpg(session.pid, 0)

    def test_unlimited_claude_completes_after_old_deadline_with_real_child(self):
        with tempfile.TemporaryDirectory() as directory:
            args = {'worktree': directory, 'timeoutSeconds': 0, 'maxTurns': 0,
                    'mode': 'read', 'model': MODEL, 'effort': 'max'}
            session = NativeSession(Path(directory), args, executable=sys.executable)
            init = {'type': 'system', 'subtype': 'init', 'session_id': session.session_id,
                    'model': MODEL, 'effort': 'max', 'fast_mode_state': 'off'}
            result = {'type': 'result', 'session_id': session.session_id, 'subtype': 'success',
                      'result': 'Finished', 'is_error': False, 'fast_mode_state': 'off', 'num_turns': 25}
            script = 'import sys; sys.stdin.readline(); print(' + repr(json.dumps(init)) + ', flush=True); print(' + repr(json.dumps(result)) + ', flush=True)'
            session.arguments = lambda: ['-c', script]
            session.start()
            try:
                self.assertGreater(session.deadline, time.monotonic())
                self.assertLessEqual(session.deadline-time.monotonic(), 60)
                session.proof = proof()
                with patch('cli_runtime.time.monotonic', return_value=time.monotonic()+900):
                    answer = session.execute('Complete the task')
                self.assertTrue(answer['nativeCompletionVerified'])
                self.assertEqual(answer['text'], 'Finished')
                self.assertIsNone(session.deadline)
            finally:
                self.assertTrue(session.close())
            self.assertIsNotNone(session.process.returncode)

    def test_unlimited_claude_can_still_be_cancelled(self):
        with tempfile.TemporaryDirectory() as directory:
            session = NativeSession(Path(directory), {'worktree':directory, 'timeoutSeconds':0}, executable=sys.executable)
            session.arguments = lambda: ['-c', 'import time; time.sleep(60)']
            session.start(); session.deadline = None
            self.assertTrue(session.close())
            self.assertIsNotNone(session.process.returncode)
            with self.assertRaises(ProcessLookupError): os.killpg(session.pid, 0)


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.home = Path(self.tmp.name).resolve()
        self.worktree = self.home / 'repo'; self.worktree.mkdir()
        self.root = self.home / 'state'; self.runtime = Runtime(root=self.root)
        self.sessions = []
        def factory(directory, args, **kwargs):
            s = FakeSession(directory, args, **kwargs); self.sessions.append(s); return s
        self.engine = CLIEngine(home=self.home, runtime=self.runtime, accounts_reader=lambda refresh=False:[row()], session_factory=factory, adapters={})
        self.args = {'taskId': 'fixture', 'accountId': ROW_ID, 'worktree': str(self.worktree), 'sourceRevision': 'fixture-v1',
                     'prompt': 'Review fixture', 'mode': 'read', 'model': MODEL, 'effort': 'max', 'speed': 'standard', 'timeoutSeconds': 30, 'maxTurns': 2}
        (self.home / '.claude').mkdir()
        (self.home / '.claude.json').write_text(json.dumps({'oauthAccount': {'accountUuid': ACCOUNT, 'organizationUuid': ORG}}))

    def tearDown(self): self.tmp.cleanup()

    def test_execution_limits_default_to_unlimited_and_explicit_limits_are_optional(self):
        args = {k:v for k,v in self.args.items() if k not in ('timeoutSeconds', 'maxTurns')}
        _, request = self.engine._request(args)
        self.assertEqual((request['timeoutSeconds'], request['maxTurns']), (0, 0))
        _, explicit = self.engine._request(dict(args, timeoutSeconds=3600, maxTurns=100))
        self.assertEqual((explicit['timeoutSeconds'], explicit['maxTurns']), (3600, 100))
        for key in ('timeoutSeconds', 'maxTurns'):
            for value in (-1, True, '0', None, 1.5):
                with self.subTest(key=key, value=value), self.assertRaises(TaskError):
                    self.engine._request(dict(args, **{key:value}))

    def test_unlimited_request_retains_idempotency_and_releases_ownership(self):
        args = {k:v for k,v in self.args.items() if k not in ('timeoutSeconds', 'maxTurns')}
        result = self.engine.run(args)
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(result['request']['timeoutSeconds'], 0)
        self.assertEqual(result['request']['maxTurns'], 0)
        self.assertFalse(result['leaseHeld'])
        count = len(self.sessions)
        self.assertEqual(self.engine.run(dict(args, timeoutSeconds=0, maxTurns=0))['id'], result['id'])
        self.assertEqual(len(self.sessions), count)

    def test_setup_timeout_is_blocked_without_claiming_execution(self):
        with patch.object(FakeSession, 'preflight', side_effect=CLISetupTimeout('Native CLI setup timed out')):
            result = self.engine.run(dict(self.args, timeoutSeconds=0))
        self.assertEqual(result['state'], 'blocked')
        self.assertFalse(result['nativeLaunchPerformed'])
        self.assertTrue(result['processStopped'])
        self.assertFalse(result['leaseHeld'])

    def test_saved_membership_never_comes_from_session_folders(self):
        self.engine.support.mkdir(parents=True)
        profile = self.home / 'desktop'
        saved = {'id': ROW_ID, 'provider': 'claude', 'label': 'Personal',
                 'claude': {'accountUuid': ACCOUNT, 'dataDir': str(profile)}}
        (self.engine.support / 'accounts.json').write_text(json.dumps([saved]))
        for org in (ORG, TEAM_ORG):
            (profile / 'claude-code-sessions' / ACCOUNT / org).mkdir(parents=True)
            self.assertNotIn('organizationUuid', self.engine.saved_accounts()[0]['membership'])
        self.engine.accounts_reader = self.engine.saved_accounts
        self.assertEqual(self.engine.accounts(True)['accounts'][0]['blockedBy'], ['membership_identity_missing'])
        with self.assertRaises(TaskError): self.engine.login_plan(ROW_ID)
        self.assertEqual(self.sessions, [])

    def test_first_verified_config_is_not_overwritten_by_another_stale_config(self):
        connected = self.engine.support / 'Claude Code' / ('cli-' + ROW_ID)
        connected.mkdir(parents=True)
        (connected / '.claude.json').write_text((self.home / '.claude.json').read_text())
        class StaleDefault(FakeSession):
            def preflight(child, requested):
                if child.directory == self.home / '.claude': raise TaskError('Expired native login')
                return proof()
        self.engine.session_factory = StaleDefault
        account = self.engine.accounts(True)['accounts'][0]
        self.assertTrue(account['cliReady'])
        self.assertEqual(account['blockedBy'], [])
        self.assertEqual(account['cliConfigDir'], str(connected))
        self.assertNotIn('error', account)

    def test_failed_refresh_cannot_reuse_successful_usage(self):
        self.assertTrue(self.engine.accounts(True)['accounts'][0]['cliReady'])
        class Revoked(FakeSession):
            def preflight(self, requested): raise TaskError('Native CLI usage is unavailable')
        self.engine.session_factory = Revoked
        account = self.engine.accounts(True)['accounts'][0]
        self.assertFalse(account['cliReady'])
        self.assertEqual(account['blockedBy'], ['cli_verification_failed'])
        self.assertNotIn('windows', account)
        self.assertNotIn('asOf', account)

    def test_failed_candidate_does_not_poison_a_verified_candidate(self):
        stale = self.engine.support / 'Claude Code' / ('cli-' + ROW_ID)
        stale.mkdir(parents=True)
        (stale / '.claude.json').write_text((self.home / '.claude.json').read_text())
        class StaleIsolated(FakeSession):
            def preflight(child, requested):
                if child.directory == stale: raise TaskError('Expired native login')
                return proof()
        self.engine.session_factory = StaleIsolated
        account = self.engine.accounts(True)['accounts'][0]
        self.assertTrue(account['cliReady'])
        self.assertEqual(account['blockedBy'], [])
        self.assertNotIn('error', account)

    def test_desktop_selection_does_not_choose_cli_membership(self):
        personal = row()
        personal['membership'].update(selected=True, observedOrganizationUuid=ORG)
        team = copy.deepcopy(personal)
        team.update(id=TEAM_ROW_ID, label='Team')
        team['membership'].update(organizationUuid=TEAM_ORG, selected=False)
        self.engine.accounts_reader = lambda refresh=False: [personal, team]
        (self.home / '.claude.json').write_text(json.dumps({'oauthAccount': {'accountUuid': ACCOUNT, 'organizationUuid': TEAM_ORG}}))
        class Team(FakeSession):
            def preflight(self, requested):
                p = proof(); p['identity']['organizationUuid'] = TEAM_ORG; return p
        self.engine.session_factory = Team
        with patch('cli_runtime.native_executable', return_value='/native/claude'):
            accounts = self.engine.accounts(True)['accounts']
            plans = [self.engine.login_plan(item['id']) for item in accounts]
        self.assertFalse(accounts[0]['cliReady'])
        self.assertTrue(accounts[1]['cliReady'])
        self.assertNotEqual(plans[0]['configDirectory'], plans[1]['configDirectory'])
        for plan in plans:
            self.assertFalse(Path(plan['configDirectory']).exists())
            self.assertTrue(plan['requiresInteractiveLogin'])

    def test_wrong_membership_in_dedicated_cli_config_is_explicit(self):
        connected = self.engine.support / 'Claude Code' / ('cli-' + ROW_ID)
        connected.mkdir(parents=True)
        (connected / '.claude.json').write_text(json.dumps({'oauthAccount': {'accountUuid': ACCOUNT, 'organizationUuid': TEAM_ORG}}))
        (self.home / '.claude.json').unlink()
        with patch('cli_runtime.native_executable', return_value='/native/claude'):
            account = self.engine.accounts(True)['accounts'][0]
        self.assertFalse(account['cliReady'])
        self.assertEqual(account['blockedBy'], ['cli_wrong_membership'])
        self.assertEqual(account['cliAuthentication'], 'wrong_membership')
        self.assertIn('loginCommand', account)
        self.assertEqual(self.sessions, [])

    def test_personal_and_team_use_separate_native_configs_and_quotas(self):
        personal = row()
        team = copy.deepcopy(personal)
        team.update(id=TEAM_ROW_ID, label='Team')
        team['membership']['organizationUuid'] = TEAM_ORG
        self.engine.accounts_reader = lambda refresh=False: [personal, team]
        (self.home / '.claude.json').unlink()
        for account in (personal, team):
            directory = self.engine.support / 'Claude Code' / ('cli-' + account['id'])
            directory.mkdir(parents=True)
            (directory / '.claude.json').write_text(json.dumps({'oauthAccount': account['membership']}))
        class PerMembership(FakeSession):
            def preflight(self, requested):
                p = proof(); p['identity'] = dict(requested['membership'])
                p['windows'][0]['leftPercent'] = 90 if requested['id'] == ROW_ID else 35
                return p
        self.engine.session_factory = PerMembership
        accounts = self.engine.accounts(True)['accounts']
        self.assertTrue(all(account['cliReady'] for account in accounts))
        self.assertEqual([account['windows'][0]['leftPercent'] for account in accounts], [90, 35])
        self.assertNotEqual(accounts[0]['cliConfigDir'], accounts[1]['cliConfigDir'])
        self.assertEqual([account['membership']['organizationUuid'] for account in accounts], [ORG, TEAM_ORG])
        self.assertFalse(any(account['cliReady'] for account in self.engine.accounts(False)['accounts']))

    def test_active_job_keeps_its_identity_when_desktop_selection_changes(self):
        saved = row()
        saved['membership'].update(selected=True, observedOrganizationUuid=ORG)
        self.engine.accounts_reader = lambda refresh=False: [copy.deepcopy(saved)]
        class DesktopChanged(FakeSession):
            def execute(child, prompt):
                saved['membership'].update(selected=False, observedOrganizationUuid=TEAM_ORG)
                return super().execute(prompt)
        self.engine.session_factory = DesktopChanged
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(result['target']['membership']['organizationUuid'], ORG)
        self.assertEqual(result['identity']['organizationUuid'], ORG)
        self.assertEqual(self.engine.result('fixture')['identity']['organizationUuid'], ORG)

    def test_run_records_exact_identity_and_is_idempotent(self):
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'completed'); self.assertFalse(result['leaseHeld'])
        self.assertEqual(result['identity']['organizationUuid'], ORG)
        self.assertTrue(self.sessions[-1].closed)
        count = len(self.sessions)
        self.assertEqual(self.engine.run(self.args)['id'], result['id'])
        self.assertEqual(len(self.sessions), count)
        readback = self.engine.result('fixture')
        self.assertEqual(readback['result']['text'], 'fixture answer')
        with self.assertRaises(TaskError): self.engine.run(dict(self.args, prompt='different'))

    def test_desktop_writer_blocks_cli_without_mutating_original(self):
        desktop = {'id': 'desktop-owned', 'request': {'worktree': str(self.worktree), 'mode': 'write'}, 'leaseHeld': True, 'state': 'observed'}
        with self.runtime.locked(): self.runtime.save(desktop)
        before = self.runtime.path('desktop-owned').read_bytes()
        with self.assertRaises(TaskError): self.engine.run(self.args)
        self.assertEqual(self.runtime.path('desktop-owned').read_bytes(), before)
        self.assertFalse(any(s.executed for s in self.sessions))

    def test_exhausted_quota_never_sends_or_rotates(self):
        class Empty(FakeSession):
            def preflight(self, requested):
                p = proof(); p['windows'][0]['leftPercent'] = 0; return p
        self.engine.session_factory = Empty
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'blocked'); self.assertFalse(result['leaseHeld'])
        self.assertIn('quota_exhausted', result['blockedBy'])
        self.assertFalse(result['nativeLaunchPerformed'])

    def test_result_artifact_tampering_detected(self):
        result = self.engine.run(self.args)
        Path(result['artifacts'][0]['path']).write_text('{}')
        with self.assertRaises(TaskError): self.engine.result('fixture')

    def test_foreign_account_and_missing_auth_never_execute(self):
        class Wrong(FakeSession):
            def preflight(self, requested): raise TaskError('CLI identity does not match requested membership')
        self.engine.session_factory = Wrong
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'blocked'); self.assertFalse(result['nativeLaunchPerformed'])
        with self.assertRaises(TaskError): self.engine.run(dict(self.args, taskId='unknown', accountId='best'))

    def test_failed_preflight_and_failed_cleanup_keeps_lease(self):
        class Unstopped(FakeSession):
            def preflight(self, requested): raise TaskError('Cannot verify login')
            def close(self): self.closed = True; return False
        self.engine.session_factory = Unstopped
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'stop_required')
        self.assertTrue(result['leaseHeld'])
        self.assertFalse(result['processStopped'])
        self.assertFalse(result['nativeLaunchPerformed'])

    def test_interrupted_preflight_still_closes_child(self):
        class Interrupted(FakeSession):
            def preflight(self, requested): raise KeyboardInterrupt()
        made = []
        def create(*args, **kwargs):
            child = Interrupted(*args, **kwargs); made.append(child); return child
        self.engine.session_factory = create
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'interrupted')
        self.assertTrue(made[0].closed)
        self.assertFalse(result['leaseHeld'])

    def test_timeout_stops_executor_and_never_retries(self):
        class TimedOut(FakeSession):
            def execute(self, prompt): self.executed = True; raise CLIStopped('Timeout')
        made = []
        def create(*args, **kwargs):
            child = TimedOut(*args, **kwargs); made.append(child); return child
        self.engine.session_factory = create
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'timed_out')
        self.assertEqual(len(made), 1); self.assertTrue(made[0].closed)
        self.assertFalse(result['leaseHeld']); self.assertFalse(result['nativeCompletionVerified'])

    def test_discovery_does_not_launch_and_empty_login_dirs_are_skipped(self):
        empty = self.engine.support / 'Claude Code' / 'cli-empty'; empty.mkdir(parents=True)
        listing = self.engine.accounts(False)
        self.assertFalse(listing['accounts'][0]['cliReady'])
        self.assertEqual(listing['accounts'][0]['blockedBy'], ['cli_verification_required'])
        self.assertEqual(len(self.sessions), 0)
        self.engine.accounts(True)
        self.assertEqual(len(self.sessions), 1)
        self.assertEqual(str(self.sessions[0].directory), str(self.home / '.claude'))

    def test_sigterm_closes_child_and_saves_interrupted_record(self):
        class Terminated(FakeSession):
            def execute(self, prompt): os.kill(os.getpid(), signal.SIGTERM)
        made = []
        def create(*args, **kwargs):
            child = Terminated(*args, **kwargs); made.append(child); return child
        self.engine.session_factory = create
        previous = signal.getsignal(signal.SIGTERM)
        with self.assertRaises(SystemExit): self.engine.run(self.args)
        result = self.engine.result('fixture')
        self.assertEqual(result['state'], 'interrupted')
        self.assertTrue(made[0].closed); self.assertFalse(result['leaseHeld'])
        self.assertEqual(signal.getsignal(signal.SIGTERM), previous)

    def test_accounts_failed_cleanup_cannot_be_ready(self):
        class Unstopped(FakeSession):
            def close(self): return False
        self.engine.session_factory = Unstopped
        with self.assertRaises(TaskError): self.engine.accounts(True)

    def test_non_cli_record_is_not_returned_as_cli_result(self):
        with self.runtime.locked(): self.runtime.save({'id':'fixture','request':{'worktree':str(self.worktree),'mode':'read'},'state':'released'})
        with self.assertRaises(TaskError): self.engine.result('fixture')


if __name__ == '__main__': unittest.main()
