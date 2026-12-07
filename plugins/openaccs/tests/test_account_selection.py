import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).parents[1] / 'scripts'))
from account_selection import quota_blockers, select_account
from runtime import TaskError

NOW = 1700000000
MODEL = 'claude-opus-5-5'


def account(id='a', *, weekly=80, five_hour=80, plan='Claude Max', provider='claude'):
    identity = {'accountUuid': id, 'organizationUuid': 'org-' + id,
                'subscriptionType': 'max', 'nativePlan': plan}
    row = {'id': id, 'provider': provider, 'cliAuthentication': 'verified', 'cliReady': True,
           'membership': {'accountUuid': id, 'organizationUuid': 'org-' + id},
           'identity': identity, 'models': [{'model': MODEL, 'efforts': ['max']}],
           'windows': [{'kind': 'weekly', 'leftPercent': weekly}], 'asOf': NOW,
           'quota': {'status': 'known', 'fiveHourLimit': 'absent' if five_hour is None else 'present',
                     'observedAt': NOW}}
    if five_hour is not None:
        row['windows'].append({'kind': 'fiveHour', 'leftPercent': five_hour})
    if provider == 'codex':
        row['codex'] = {'accountId': id, 'userId': 'user-' + id}
        row['identity'] = dict(row['codex'], plan='promax', verification='native_account_and_backend_usage',
                               serverIdentityRevalidated=True)
        row['models'] = [{'model': 'gpt-6.1-sol', 'efforts': ['max']}]
        row.pop('cliAuthentication')
    return row


def unknown(id='a', **kwargs):
    row = account(id, **kwargs)
    row['windows'] = []
    row['quota'] = {'status': 'unknown', 'fiveHourLimit': 'unknown', 'observedAt': NOW}
    return row


def choose(rows, **kwargs):
    return select_account(rows, provider='claude', model=MODEL, effort='max', now=NOW, **kwargs)


class AccountSelectionTests(unittest.TestCase):
    def test_selected_account_is_preserved_even_when_another_has_more_quota(self):
        result = choose([account('a', weekly=90), account('b', weekly=20)], account_id='b')
        self.assertEqual(result['accountId'], 'b')
        self.assertEqual(result['policy'], 'selected')
        self.assertEqual(result['label'], 'b')
        self.assertEqual(result['provider'], 'claude')
        self.assertEqual(result['model'], MODEL)
        self.assertEqual(result['effort'], 'max')

    def test_selected_authenticated_account_with_unknown_quota_is_usable(self):
        result = choose([unknown()], account_id='a')
        self.assertEqual(result['quotaStatus'], 'unknown')
        self.assertIn('provider', result['reason'].lower())

    def test_selected_exhausted_account_never_silently_switches(self):
        with self.assertRaisesRegex(TaskError, 'quota_exhausted'):
            choose([account('a', weekly=0), account('b')], account_id='a')

    def test_selected_missing_identity_does_not_run(self):
        row = unknown()
        row['identity']['organizationUuid'] = 'wrong-org'
        with self.assertRaises(TaskError): choose([row], account_id='a')

    def test_failed_native_verification_never_reuses_identity(self):
        row = account()
        row['cliAuthentication'] = 'verification_failed'
        with self.assertRaises(TaskError): choose([row])

    def test_uncertain_process_cleanup_blocks_even_with_valid_identity(self):
        row = account()
        row['blockedBy'] = ['cli_process_stop_unverified']
        with self.assertRaisesRegex(TaskError, 'cli_process_stop_unverified'): choose([row])

    def test_old_model_quota_block_is_recomputed_for_requested_model(self):
        row = account()
        row['blockedBy'] = ['quota_exhausted']
        row['windows'].append({'kind': 'weekly', 'label': 'Fable', 'leftPercent': 0})
        self.assertEqual(choose([row])['accountId'], 'a')

    def test_global_only_gate_ignores_all_model_scopes(self):
        row = account()
        row['windows'].append({'kind': 'weekly', 'label': 'Fable', 'leftPercent': 0})
        self.assertEqual(quota_blockers(row, '', NOW), [])
        row['windows'][0]['leftPercent'] = 0
        self.assertEqual(quota_blockers(row, '', NOW), ['quota_exhausted'])

    def test_healthy_weekly_only_account_beats_full_max_five_hour(self):
        result = choose([account('max', five_hour=100), account('ultra', five_hour=None, weekly=20, plan='Claude Ultra')])
        self.assertEqual(result['accountId'], 'ultra')

    def test_weekly_only_accounts_use_weekly_remaining(self):
        result = choose([account('a', five_hour=None, weekly=30), account('b', five_hour=None, weekly=60)])
        self.assertEqual(result['accountId'], 'b')

    def test_labeled_global_weekly_limit_keeps_weekly_only_priority(self):
        for label in ('global', 'all_models', 'all models'):
            for field in ('label', 'limitId'):
                with self.subTest(label=label, field=field):
                    row = account('ultra', five_hour=None, weekly=80, plan='Claude Ultra')
                    row['windows'][0][field] = label
                    self.assertEqual(choose([account('max', five_hour=100), row])['accountId'], 'ultra')

    def test_model_scoped_weekly_limit_does_not_prove_weekly_only_global_quota(self):
        row = account('ultra', five_hour=None, weekly=80, plan='Claude Ultra')
        row['windows'][0]['label'] = 'Opus'
        self.assertEqual(choose([row, account('max', five_hour=100)])['accountId'], 'max')

    def test_weekly_only_reserve_boundary_is_ten_percent(self):
        for remaining, expected in [(9.9, 'max'), (10, 'ultra')]:
            with self.subTest(remaining=remaining):
                self.assertEqual(choose([account('max'), account('ultra', five_hour=None, weekly=remaining)])['accountId'], expected)

    def test_low_weekly_only_account_is_still_usable(self):
        self.assertEqual(choose([unknown('a'), account('b', five_hour=None, weekly=2)])['accountId'], 'b')

    def test_max_accounts_rank_by_five_hour_then_weekly(self):
        rows = [account('a', five_hour=40, weekly=90), account('b', five_hour=70, weekly=20),
                account('c', five_hour=70, weekly=30)]
        self.assertEqual(choose(rows)['accountId'], 'c')

    def test_max_plan_precedes_pro_with_equal_five_hour_window(self):
        self.assertEqual(choose([account('pro', plan='Claude Pro', five_hour=100),
                                 account('max', five_hour=80)])['accountId'], 'max')

    def test_unknown_or_missing_five_hour_is_not_treated_as_no_limit(self):
        row = account('a', five_hour=None, weekly=99)
        row['quota']['fiveHourLimit'] = 'unknown'
        self.assertEqual(choose([row, account('b', five_hour=90, weekly=50)])['accountId'], 'b')

    def test_legacy_weekly_only_has_no_unlimited_priority(self):
        row = account('a', five_hour=None, weekly=99)
        row.pop('quota')
        self.assertEqual(choose([row, account('b', five_hour=90, weekly=50)])['accountId'], 'b')

    def test_measured_account_precedes_unknown_even_if_unknown_is_selected(self):
        row = unknown('a')
        row['isSelected'] = True
        self.assertEqual(choose([row, account('b')])['accountId'], 'b')

    def test_all_unknown_prefers_selected_then_stable_id(self):
        rows = [unknown('z'), unknown('b'), unknown('a')]
        self.assertEqual(choose(rows)['accountId'], 'a')
        rows[0]['isSelected'] = True
        self.assertEqual(choose(rows)['accountId'], 'z')

    def test_stale_and_far_future_quota_cannot_win_ranking(self):
        for observed in [NOW - 301, NOW + 31]:
            row = account('a', five_hour=None, weekly=100)
            row['quota']['observedAt'] = observed
            self.assertEqual(choose([row, account('b', five_hour=30)])['accountId'], 'b')

    def test_relevant_model_cap_constrains_ranking_and_exhaustion(self):
        row = account('a', five_hour=100)
        row['windows'].append({'kind': 'fiveHour', 'label': 'Opus', 'leftPercent': 20})
        self.assertEqual(choose([row, account('b', five_hour=50)])['accountId'], 'b')
        row['windows'][-1]['leftPercent'] = 0
        self.assertEqual(quota_blockers(row, MODEL, NOW), ['quota_exhausted'])

    def test_an_unrelated_model_cap_does_not_block_opus(self):
        row = account()
        row['windows'].append({'kind': 'weekly', 'label': 'Fable', 'leftPercent': 0})
        self.assertEqual(quota_blockers(row, MODEL, NOW), [])
        self.assertEqual(choose([row])['accountId'], 'a')

    def test_unknown_scope_does_not_claim_known_quota(self):
        row = account()
        row['windows'].append({'kind': 'weekly', 'label': 'Mystery model', 'leftPercent': 30})
        self.assertEqual(choose([row], account_id='a')['quotaStatus'], 'unknown')

    def test_malformed_quota_is_unknown_but_valid_exhaustion_still_blocks(self):
        for bad in [True, float('nan'), 101, '40']:
            row = account()
            row['windows'][0]['leftPercent'] = bad
            self.assertEqual(choose([row], account_id='a')['quotaStatus'], 'unknown')
        row['windows'][1]['leftPercent'] = 0
        self.assertEqual(quota_blockers(row, MODEL, NOW), ['quota_exhausted'])

    def test_model_effort_and_provider_never_fall_back_silently(self):
        rows = [account('a', provider='codex'), account('b')]
        rows[1]['models'][0]['efforts'] = ['high']
        with self.assertRaises(TaskError): choose(rows)

    def test_codex_uses_same_weekly_only_ranking_with_verified_workspace(self):
        rows = [account('a', provider='codex', weekly=20, five_hour=None), account('b', provider='codex', five_hour=100)]
        result = select_account(rows, provider='codex', model='gpt-6.1-sol', effort='max', now=NOW)
        self.assertEqual(result['accountId'], 'a')

    def test_codex_explicit_other_model_limit_does_not_block_or_hide_quota(self):
        row = account('a', provider='codex')
        row['windows'].append({'kind': 'weekly', 'limitId': 'gpt-6-astra', 'leftPercent': 0})
        result = select_account([row], provider='codex', model='gpt-6.1-sol', effort='max', now=NOW)
        self.assertEqual(result['quotaStatus'], 'known')
        self.assertEqual(quota_blockers(row, 'gpt-6.1-sol', NOW), [])

    def test_codex_requested_model_exhaustion_still_blocks(self):
        row = account('a', provider='codex')
        row['windows'].append({'kind': 'weekly', 'limitId': 'gpt-6.1-sol', 'leftPercent': 0})
        self.assertEqual(quota_blockers(row, 'gpt-6.1-sol', NOW), ['quota_exhausted'])

    def test_codex_explicit_model_scopes_require_exact_match(self):
        for other_model in ('gpt-6-astra', 'o1', 'o1-preview', 'o3', 'o4-mini'):
            with self.subTest(other_model=other_model):
                row = account('a', provider='codex')
                row['windows'].append({'kind': 'weekly', 'limitId': other_model, 'leftPercent': 0})
                self.assertEqual(quota_blockers(row, 'gpt-6', NOW), [])
                self.assertEqual(quota_blockers(row, other_model, NOW), ['quota_exhausted'])

    def test_codex_unfamiliar_limit_alias_remains_unknown(self):
        row = account('a', provider='codex')
        row['windows'].append({'kind': 'weekly', 'limitId': 'codex-review', 'leftPercent': 60})
        result = select_account([row], provider='codex', model='gpt-6.1-sol', effort='max', now=NOW)
        self.assertEqual(result['quotaStatus'], 'unknown')

    def test_ties_are_stable_and_input_is_not_mutated(self):
        rows = [account('b'), account('a')]
        before = copy.deepcopy(rows)
        self.assertEqual(choose(rows)['accountId'], 'a')
        self.assertEqual(rows, before)


if __name__ == '__main__': unittest.main()
