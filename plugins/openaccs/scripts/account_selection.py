"""Choose an authenticated CLI account without changing credentials or executing work."""
import math
import re
import time

from runtime import TaskError, timestamp


# Keep a nearly depleted weekly-only plan available without giving it first priority.
WEEKLY_RESERVE_PERCENT = 10
MODEL_FAMILIES = ('fable', 'opus', 'sonnet', 'haiku', 'mythos')
TELEMETRY_BLOCKERS = {'quota_exhausted', 'stale_limits', 'missing_limits', 'invalid_limits',
                      'unknown_quota_scope', 'limits_not_checked', 'usage_unavailable'}


def _scope_label(window):
    return str(window.get('label') or window.get('limitId') or '').strip().lower()


def is_global_window(window):
    return _scope_label(window) in ('', 'codex', 'all models', 'all_models', 'global')


def _scope(window, model):
    if is_global_window(window):
        return True
    label = _scope_label(window)
    requested = model.lower()
    if not requested:
        return False  # Account inventories check global limits without choosing a model.
    if re.fullmatch(r'(?:gpt-\d+(?:\.\d+)*(?:-[a-z0-9]+)*|o[134](?:-[a-z0-9]+)*)', label):
        return label == requested
    if label == requested or requested in label:
        return True
    for family in MODEL_FAMILIES:
        if family in label:
            return family in requested
    return None  # An unfamiliar scope is unknown, not an invented global cap.


def _quota(row, model, now):
    quota = row.get('quota') or {}
    observed = timestamp(quota.get('observedAt', row.get('asOf')))
    fresh = observed is not None and -30 <= now - observed <= 300
    result = {'status': 'unknown', 'fiveHourLimit': 'unknown', 'weekly': None,
              'fiveHour': None, 'exhausted': False}
    if not fresh:
        return result
    invalid = quota.get('status') == 'unknown'
    global_weekly = False
    for window in row.get('windows') or []:
        if not isinstance(window, dict):
            invalid = True
            continue
        scope = _scope(window, model)
        if scope is False:
            continue
        if scope is None:
            invalid = True
            continue
        left = window.get('leftPercent')
        if type(left) not in (int, float) or not math.isfinite(left) or not 0 <= left <= 100:
            invalid = True
            continue
        result['exhausted'] |= left == 0
        kind = window.get('kind')
        if kind in ('weekly', 'fiveHour'):
            prior = result[kind]
            result[kind] = left if prior is None else min(prior, left)
        else:
            invalid = True
        if kind == 'weekly' and is_global_window(window):
            global_weekly = True
    if result['weekly'] is None and result['fiveHour'] is None:
        return result
    five_hour = quota.get('fiveHourLimit')
    if five_hour == 'absent' and global_weekly and result['fiveHour'] is None:
        result['fiveHourLimit'] = 'absent'
    elif result['fiveHour'] is not None:
        result['fiveHourLimit'] = 'present'
        invalid |= five_hour == 'absent'
    if not invalid:
        result['status'] = 'known'
    return result


def quota_blockers(row, model, now=None):
    """Missing telemetry is not a provider refusal; known exhausted caps still block."""
    quota = _quota(row, model, time.time() if now is None else now)
    return ['quota_exhausted'] if quota['exhausted'] else []


def _verified(row):
    if row.get('needsSignIn'):
        return False
    identity = row.get('identity') or {}
    if row.get('provider') == 'claude':
        expected = row.get('membership') or {}
        return row.get('cliAuthentication') == 'verified' and all(
            expected.get(key) and identity.get(key)
            and str(expected[key]).casefold() == str(identity[key]).casefold()
            for key in ('accountUuid', 'organizationUuid'))
    if row.get('provider') == 'codex':
        expected = row.get('codex') or {}
        return (identity.get('serverIdentityRevalidated') is True
                and identity.get('verification') == 'native_account_and_backend_usage'
                and all(expected.get(key) and identity.get(key) == expected[key]
                        for key in ('accountId', 'userId')))
    return False


def _supports(row, model, effort):
    models = row.get('models')
    if models is not None:
        return any(item.get('model') == model and effort in (item.get('efforts') or [])
                   for item in models if isinstance(item, dict))
    settings = row.get('settings') or {}
    return settings.get('model') == model and settings.get('effort') == effort


def _plan_rank(row):
    identity = row.get('identity') or {}
    plan = str(identity.get('nativePlan') or identity.get('plan') or identity.get('subscriptionType')
               or (row.get('membership') or {}).get('plan') or (row.get('codex') or {}).get('plan') or '').lower()
    if 'ultra' in plan: return 4
    if 'max' in plan or 'premium' in plan: return 3
    if any(tier in plan for tier in ('team', 'enterprise', 'business')): return 2
    if 'pro' in plan: return 1
    return 0


def _rank(row, quota):
    if quota['status'] == 'unknown':
        return (0, int(row.get('isSelected') is True), 0, 0)
    weekly, five_hour = quota['weekly'], quota['fiveHour']
    if quota['fiveHourLimit'] == 'absent' and weekly >= WEEKLY_RESERVE_PERCENT:
        return (3, weekly, _plan_rank(row), 0)
    if five_hour is not None and weekly is not None:
        return (2, _plan_rank(row), five_hour, weekly)
    # Partial measurements and weekly-only plans below the reserve remain usable.
    return (1, weekly if weekly is not None else five_hour, _plan_rank(row), 0)


def select_account(rows, *, provider, model, effort, account_id=None, now=None):
    """Select an exact account or rank fresh quota within one provider/model/effort."""
    now = time.time() if now is None else now
    candidates = [row for row in rows if row.get('provider') == provider
                  and (account_id is None or row.get('id') == account_id)]
    if account_id is not None and len(candidates) != 1:
        raise TaskError('The selected account is unavailable or ambiguous for this provider')
    eligible, rejected = [], []
    for row in candidates:
        blockers = [value for value in row.get('blockedBy') or [] if value not in TELEMETRY_BLOCKERS]
        reason = (blockers[0] if blockers else 'identity_unverified' if not _verified(row)
                  else 'model_or_effort_unavailable' if not _supports(row, model, effort) else None)
        quota = _quota(row, model, now)
        if reason is None and quota['exhausted']:
            reason = 'quota_exhausted'
        if reason:
            rejected.append(str(row.get('id')) + ': ' + reason)
        else:
            eligible.append((row, quota))
    if not eligible:
        raise TaskError('No eligible ' + provider + ' CLI account' + (': ' + '; '.join(rejected) if rejected else ''))
    # UUID ordering makes equal snapshots stable regardless of discovery order.
    eligible.sort(key=lambda item: str(item[0]['id']))
    row, quota = max(eligible, key=lambda item: _rank(*item))
    if quota['status'] == 'unknown':
        reason = 'Quota unavailable; the native provider enforces usage limits'
    elif account_id is not None:
        reason = 'Using the selected account'
    elif quota['fiveHourLimit'] == 'absent' and quota['weekly'] >= WEEKLY_RESERVE_PERCENT:
        reason = 'No five-hour cap and ' + str(quota['weekly']) + '% weekly quota remaining'
    elif quota['fiveHour'] is not None and quota['weekly'] is not None:
        reason = 'Best plan and five-hour quota remaining; weekly quota breaks ties'
    else:
        reason = 'Best remaining measured quota'
    return {'accountId': row['id'], 'label': row.get('label') or row['id'], 'provider': provider,
            'model': model, 'effort': effort, 'policy': 'selected' if account_id is not None else 'best',
            'reason': reason, 'quotaStatus': quota['status']}
