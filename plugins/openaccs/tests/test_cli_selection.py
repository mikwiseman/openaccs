import copy
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1] / 'scripts'))
from cli_runtime import CLIEngine
from runtime import Runtime, TaskError

MODEL = 'claude-opus-5-5'


class SelectionIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = Path(self.tmp.name).resolve()
        self.repo = self.home / 'repo'; self.repo.mkdir()
        self.rows = [self.row('personal', 'personal-org'), self.row('team', 'team-org')]
        self.proofs = {r['id']: self.proof(r) for r in self.rows}
        self.executions = []
        self.probes = []
        owner = self
        class Session:
            pid = 123
            def __init__(self, directory, args, **kwargs): self.args = args
            def preflight(self, row):
                self.row = row; owner.probes.append(row['id'])
                return copy.deepcopy(owner.proofs[row['id']])
            def execute(self, prompt):
                owner.executions.append(self.row['id'])
                return {'text': 'verified', 'isError': False, 'nativeCompletionVerified': True}
            def close(self): return True
        self.engine = CLIEngine(home=self.home, runtime=Runtime(root=self.home / 'tasks'),
            accounts_reader=lambda refresh=False: self.rows, session_factory=Session, adapters={})
        for row in self.rows:
            directory = self.home / row['id']; directory.mkdir()
            (directory / '.claude.json').write_text(json.dumps({'oauthAccount': row['membership']}))
            row['cliConfigDir'] = str(directory)
        (self.home / '.claude').mkdir()
        (self.home / '.claude.json').write_text(json.dumps({'oauthAccount': self.rows[0]['membership']}))
        self.args = {'taskId': 'review', 'worktree': str(self.repo), 'sourceRevision': 'fixture-v1',
            'prompt': 'Review this fixture', 'mode': 'read', 'model': MODEL, 'effort': 'max',
            'speed': 'standard', 'timeoutSeconds': 30, 'maxTurns': 2}

    def tearDown(self): self.tmp.cleanup()

    def row(self, name, org):
        return {'id': name, 'provider': 'claude', 'membership': {'accountUuid': 'same-person', 'organizationUuid': org}}

    def proof(self, row):
        return {'identity': dict(row['membership'], subscriptionType='max', verification='native_cli_profile_and_status'),
            'windows': [{'kind': 'fiveHour', 'leftPercent': 50}, {'kind': 'weekly', 'leftPercent': 75}],
            'quota': {'status': 'known', 'fiveHourLimit': 'present', 'observedAt': time.time()},
            'models': [{'model': MODEL, 'efforts': ['high', 'max']}],
            'settings': {'model': MODEL, 'effort': 'max', 'speed': 'standard'}}

    def test_selected_is_native_membership_and_preserves_requested_model(self):
        result = self.engine.run(self.args)
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(self.executions, ['personal'])
        self.assertEqual(result['selection']['policy'], 'selected')
        self.assertEqual(result['request']['model'], MODEL)

    def test_auto_prefers_weekly_only_and_repeat_does_not_reselect_or_run(self):
        p = self.proofs['team']; p['identity']['subscriptionType'] = 'ultra'
        p['windows'] = [{'kind': 'weekly', 'leftPercent': 36}]
        p['quota']['fiveHourLimit'] = 'absent'
        result = self.engine.run(dict(self.args, accountId='auto'))
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(self.executions, ['team'])
        self.assertEqual(result['selection']['accountId'], 'team')
        self.proofs['team']['windows'][0]['leftPercent'] = 0
        probes = len(self.probes)
        self.assertEqual(self.engine.run(dict(self.args, accountId='auto'))['id'], result['id'])
        self.assertEqual(len(self.probes), probes)
        self.assertEqual(self.executions, ['team'])

    def test_selected_unknown_quota_executes_without_rotating(self):
        self.proofs['personal'].update(windows=[], quota={'status': 'unknown', 'fiveHourLimit': 'unknown'})
        result = self.engine.run(dict(self.args, accountId='personal'))
        self.assertEqual(result['state'], 'completed')
        self.assertEqual(result['quota']['status'], 'unknown')
        self.assertEqual(self.executions, ['personal'])

    def test_exact_known_exhausted_never_sends(self):
        self.proofs['personal']['windows'][0]['leftPercent'] = 0
        result = self.engine.run(dict(self.args, accountId='personal'))
        self.assertEqual(result['state'], 'blocked')
        self.assertIn('quota_exhausted', result['blockedBy'])
        self.assertEqual(self.executions, [])

    def test_auto_rechecks_quota_before_dispatch(self):
        original = self.engine.select
        def select(*args, **kwargs):
            selected = original(*args, **kwargs)
            self.proofs[selected['accountId']]['windows'][0]['leftPercent'] = 0
            return selected
        self.engine.select = select
        result = self.engine.run(dict(self.args, accountId='auto'))
        self.assertEqual(result['state'], 'blocked')
        self.assertEqual(self.executions, [])

    def test_unsupported_effort_and_provider_are_not_silently_changed(self):
        with self.assertRaises(TaskError): self.engine.select(MODEL, effort='ultra')
        with self.assertRaises(TaskError): self.engine.select('unknown-model')
        self.assertEqual(self.executions, [])

    def test_custom_current_config_resolves_exact_organization(self):
        with patch.dict(os.environ, {'CLAUDE_CONFIG_DIR': self.rows[1]['cliConfigDir']}):
            selected = self.engine.select(MODEL, account_id='selected')
        self.assertEqual(selected['accountId'], 'team')

    def test_unknown_login_does_not_fall_back_to_other_account(self):
        (self.home / '.claude.json').write_text(json.dumps({'oauthAccount': {'accountUuid': 'other', 'organizationUuid': 'other'}}))
        with self.assertRaises(TaskError): self.engine.run(self.args)
        self.assertEqual(self.executions, [])

    def usage_snapshot(self):
        return dict(self.rows[0], asOf=time.time(), windows=[{'kind': 'weekly', 'leftPercent': 36}],
            membership=dict(self.rows[0]['membership'], verified=True,
                observedAccountUuid='same-person', observedOrganizationUuid='personal-org'))

    def test_fresh_exact_membership_usage_supplements_native_unknown(self):
        p = dict(self.proofs['personal'], windows=[], quota={'status': 'unknown'})
        p['identity'] = dict(p['identity'], nativePlan='Claude Ultra')
        result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
        self.assertEqual(result['quota']['status'], 'known')
        self.assertEqual(result['quota']['fiveHourLimit'], 'absent')
        self.assertEqual(result['quota']['source'], 'openaccs_membership_usage')
        self.assertEqual(result['windows'][0]['leftPercent'], 36)

    def test_desktop_weekly_only_does_not_guess_unlimited_for_max(self):
        p = dict(self.proofs['personal'], windows=[], quota={'status': 'unknown'})
        result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
        self.assertEqual(result['quota']['fiveHourLimit'], 'unknown')

    def test_auxiliary_usage_never_crosses_membership_or_hides_exhaustion(self):
        p = dict(self.proofs['personal'], windows=[{'kind': 'fiveHour', 'leftPercent': 0}],
                 quota={'status': 'unknown', 'observedAt': time.time()})
        result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
        self.assertEqual(result['quota']['fiveHourLimit'], 'present')
        self.assertIn({'kind': 'fiveHour', 'leftPercent': 0}, result['windows'])
        for change in ({'asOf': time.time()-301}, {'error': 'network failed'}, {'needsSignIn': True},
                       {'membership': dict(self.usage_snapshot()['membership'], organizationUuid='team-org')},
                       {'membership': dict(self.usage_snapshot()['membership'], observedOrganizationUuid='team-org')},
                       {'windows': [{'kind': 'weekly', 'leftPercent': float('nan')}]},
                       {'membership': dict(self.usage_snapshot()['membership'], verified=False)}):
            with self.subTest(change=change):
                snapshot = dict(self.usage_snapshot(), **change)
                self.assertEqual(self.engine.supplement_quota(self.rows[0], p, [snapshot]), p)

    def test_merging_new_usage_does_not_refresh_old_native_constraints(self):
        p = dict(self.proofs['personal'], windows=[{'kind': 'weekly', 'leftPercent': 0}],
                 quota={'status': 'unknown', 'observedAt': time.time()-600})
        result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
        self.assertEqual(result['windows'], [{'kind': 'weekly', 'leftPercent': 36}])

    def test_merged_limits_keep_oldest_fresh_observation(self):
        observed = time.time()-250
        p = dict(self.proofs['personal'], windows=[{'kind': 'fiveHour', 'leftPercent': 20}],
                 quota={'status': 'unknown', 'observedAt': observed})
        result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
        self.assertEqual(result['quota']['observedAt'], observed)
        self.assertIn({'kind': 'fiveHour', 'leftPercent': 20}, result['windows'])

    def test_auxiliary_global_labels_keep_caps_and_weekly_measurements(self):
        p = dict(self.proofs['personal'], windows=[], quota={'status': 'unknown'})
        p['identity'] = dict(p['identity'], nativePlan='Claude Ultra')
        snapshot = self.usage_snapshot()
        snapshot['windows'] = [{'kind': 'weekly', 'label': 'all models', 'leftPercent': 80},
                               {'kind': 'fiveHour', 'label': 'global', 'leftPercent': 80}]
        result = self.engine.supplement_quota(self.rows[0], p, [snapshot])
        self.assertEqual(result['quota']['status'], 'known')
        self.assertEqual(result['quota']['fiveHourLimit'], 'present')

    def test_native_asof_and_small_clock_skew_keep_fresh_exhaustion(self):
        for changes in ({'asOf': time.time(), 'quota': {'status': 'unknown'}},
                        {'quota': {'status': 'unknown', 'observedAt': time.time()+10}}):
            p = dict(self.proofs['personal'], windows=[{'kind': 'weekly', 'leftPercent': 0}], **changes)
            result = self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()])
            self.assertIn({'kind': 'weekly', 'leftPercent': 0}, result['windows'])

    def test_known_native_quota_is_not_replaced_with_other_surface(self):
        p = self.proofs['personal']
        self.assertEqual(self.engine.supplement_quota(self.rows[0], p, [self.usage_snapshot()]), p)

    def test_preflight_failure_keeps_actual_reason(self):
        class Unsupported:
            pid = 123
            def __init__(self, *args, **kwargs): pass
            def preflight(self, row): raise TaskError('Native CLI does not advertise the requested model and effort')
            def close(self): return True
        self.engine.session_factory = Unsupported
        result = self.engine.run(dict(self.args, accountId='personal'))
        self.assertEqual(result['state'], 'blocked')
        self.assertIn('requested model and effort', result['error'])
        self.assertNotIn('cli_login_plan', result['error'])


if __name__ == '__main__': unittest.main()
