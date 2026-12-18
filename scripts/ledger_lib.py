"""Shared helpers for the status ledger (update + render).

Keeps module-id derivation identical to scripts/build_matrix.rb so the ledger,
the CI matrix, and modules.json all agree on the same stable id per module.

Also owns the single "fully compatible" predicate (is_pass / acceptance_status
/ unit_passed / acceptance_passed / is_fully_compatible) so update_ledger.py
(which writes validated_versions) and render_status_dashboard.py (which
reports the same verdict) can never drift against each other.

Also owns the trust boundary for status data (see "Status-row validation" and
"Ledger sanitizing" below). module-status.json files come out of jobs that run
untrusted module code, and the publish job that reads them can push to main, so
nothing in those files is trusted: ids come from the artifact directory name the
CI matrix assigned, every field is validated, and the renderers only ever see a
ledger that has been through sanitize_ledger_modules().
"""

import datetime
import json
import os
import re
import sys

_ID_SANITIZE = re.compile(r'[^a-zA-Z0-9_.-]+')
_LINK_URL = re.compile(r'\]\((https?://[^)\s]+)\)')


# Reporting is pass/fail only. Warnings are deliberate green-keepers (tolerated
# metadata gaps, etc.) and count as pass; we do not surface the warning level.
def is_pass(status_class):
    return status_class in ('clean', 'warning')


def acceptance_status(entry):
    # Config-derived disposition; falls back to the legacy boolean for old ledgers.
    status = entry.get('acceptance_status')
    if status:
        return status
    return 'running' if entry.get('acceptance_configured') else 'none'


def unit_passed(major_slice):
    unit = major_slice.get('unit')
    return bool(unit) and is_pass(unit.get('class'))


def acceptance_passed(major_slice):
    acceptance = major_slice.get('acceptance')
    return bool(acceptance) and bool(acceptance.get('targets')) and is_pass(acceptance.get('class'))


def is_fully_compatible(major_slice, entry):
    if not unit_passed(major_slice):
        return False
    status = acceptance_status(entry)
    if status == 'none':
        return True  # no acceptance tests exist — unit coverage is full coverage
    if status == 'running':
        return acceptance_passed(major_slice)
    # blocked / pending: acceptance tests exist but were never exercised here, so
    # coverage is incomplete. These are NOT fully compatible.
    return False


def record_validated_version(major_entry, version, compatible, tested_at):
    """Update the per-version "last confirmed passing" state machine.

    Each call reports on exactly one version (the major's current pin at the
    time of the call). A pass refreshes that version's timestamp; a failure
    retracts it. Keys for other (no-longer-pinned) versions are never touched,
    so once the harness rolls to a new pin, the previous version's entry is
    simply frozen at whatever it last held — present only if it was still
    passing, absent if a late failure had already retracted it.
    """
    if not version:
        return
    versions = major_entry.setdefault('validated_versions', {})
    if compatible:
        versions[version] = tested_at
    else:
        versions.pop(version, None)


def derive_id(repo, explicit_id=None):
    """Mirror of build_matrix.rb id derivation.

    id = explicit id if given, else the last path segment of the repo URL with
    any trailing slash and `.git` suffix removed, then sanitized.
    """
    if explicit_id:
        return explicit_id
    tail = repo.rstrip('/').split('/')[-1]
    if tail.endswith('.git'):
        tail = tail[:-4]
    return _ID_SANITIZE.sub('-', tail)


def load_modules_config(path='config/modules.json'):
    """Return {id: {repo, ref, id, deprecated, acceptance_enabled,
    acceptance_status, acceptance_reason, acceptance_targets[]}}.

    acceptance_status is one of:
      running — tests exist and run in CI (enabled).
      blocked — tests exist upstream but cannot run in this harness (reason set).
      pending — tests exist upstream but are not yet wired up here (reason set).
      none    — no acceptance tests exist upstream (rendered as N/A).

    For backward tolerance, a module whose acceptance status is absent is
    treated as 'running' when enabled, else 'none'.
    """
    with open(path, 'r', encoding='utf-8') as handle:
        data = json.load(handle)

    result = {}
    for module in data.get('modules', []):
        repo = module['repo']
        module_id = derive_id(repo, module.get('id'))
        acceptance = module.get('acceptance') if isinstance(module.get('acceptance'), dict) else {}
        enabled = bool(acceptance.get('enabled'))
        status = acceptance.get('status') or ('running' if enabled else 'none')
        reason = acceptance.get('reason', '')
        targets = []
        if enabled and isinstance(acceptance.get('targets'), list):
            targets = [
                target['name']
                for target in acceptance['targets']
                if isinstance(target, dict) and target.get('name')
            ]
        result[module_id] = {
            'repo': repo,
            'ref': module.get('ref', 'main'),
            'id': module_id,
            'deprecated': bool(module.get('deprecated', False)),
            'acceptance_enabled': enabled,
            'acceptance_status': status,
            'acceptance_reason': reason,
            'acceptance_targets': targets,
        }
    return result


def known_issues_shape_errors(data):
    """Minimal structural check of config/known-issues.json (no jsonschema needed).

    Shape: {module_id: {major: {"reason": non-empty str, "since": str}}}. The full
    schema + cross-file checks live in scripts/validate_known_issues.py; this is
    only what the runtime consumers (detect_changes / clear / dashboard) need so a
    malformed file can never raise mid-pipeline. Returns a list of error strings.
    """
    if not isinstance(data, dict):
        return ['top level must be an object']
    errors = []
    for module_id, majors in data.items():
        if not isinstance(majors, dict):
            errors.append(f'{module_id}: must map Puppet major -> entry')
            continue
        for major, entry in majors.items():
            where = f'{module_id}[{major}]'
            if not isinstance(entry, dict):
                errors.append(f'{where}: entry must be an object')
                continue
            reason = entry.get('reason')
            if not isinstance(reason, str) or not reason.strip():
                errors.append(f'{where}: "reason" must be a non-empty string')
            if not isinstance(entry.get('since'), str):
                errors.append(f'{where}: "since" must be a string')
    return errors


def load_known_issues(path='config/known-issues.json'):
    """Return (issues, error): issues is {module_id: {major: {reason, since}}}.

    Fail-safe: an absent file is simply "no labels" (error None); an unreadable,
    non-JSON, or structurally invalid file returns ({}, message) — no labels, so
    every module keeps being tested — and the caller must surface `message`
    loudly (CI annotation / stderr) rather than swallow it.
    """
    if not os.path.exists(path):
        return {}, None
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
    except (OSError, ValueError) as error:
        return {}, f'{path} could not be read ({error}); treating as no known-issue labels'
    errors = known_issues_shape_errors(data)
    if errors:
        return {}, f'{path} is malformed ({"; ".join(errors)}); treating as no known-issue labels'
    return data, None


def parse_known_ids(path):
    """Derive module ids from a KNOWN_*.md summary table.

    Only the first table cell (the Module column) is inspected, so that
    'Recommended Replacement' links to active modules are not misattributed.
    Returns an empty set if the file is absent.
    """
    ids = set()
    if not os.path.exists(path):
        return ids

    with open(path, 'r', encoding='utf-8') as handle:
        for line in handle:
            stripped = line.strip()
            if not stripped.startswith('|') or '---' in stripped:
                continue
            cells = [cell.strip() for cell in stripped.split('|')]
            if len(cells) < 2:
                continue
            first = cells[1]
            if first.lower() == 'module':
                continue
            match = _LINK_URL.search(first)
            if match:
                ids.add(derive_id(match.group(1)))
    return ids


# --------------------------------------------------------------------------
# Shared validation primitives
# --------------------------------------------------------------------------

# Module ids / acceptance target ids: same charset build_matrix.rb produces and
# modules.schema.json enforces, so every legitimate value passes unchanged.
ID_RE = re.compile(r'^[A-Za-z0-9_.-]{1,100}$')
TARGET_RE = ID_RE
# Strict Puppet Core version: N.N.N with optional -/. separated alnum suffix
# (e.g. 8.22.4, 9.0.0-rc.1).
VERSION_RE = re.compile(r'^\d{1,4}\.\d{1,4}\.\d{1,4}(?:[-.][0-9A-Za-z]{1,20}){0,3}$')
MAJOR_RE = re.compile(r'^\d{1,2}$')
# Lower-case status tokens (compatibility_state, metadata_status, ...).
TOKEN_RE = re.compile(r'^[a-z][a-z0-9_-]{0,39}$')
RUN_ID_RE = re.compile(r'^\d{0,20}$')
SHA_RE = re.compile(r'^[0-9a-f]{0,40}$')
# Repo URLs end up as markdown link targets, so keep them to a boring subset.
REPO_URL_RE = re.compile(r'^https://[A-Za-z0-9.-]+(?::\d{1,5})?(?:/[A-Za-z0-9._~%+-]+)*/?$')

VALID_CLASSES = ('clean', 'warning', 'failure')
VALID_LANES = ('unit', 'acceptance')
VALID_DISPOSITIONS = ('active', 'incompatible', 'deprecated', 'removed-without-disposition')
VALID_ACCEPTANCE_STATUSES = ('running', 'blocked', 'pending', 'none')
DEFAULT_MAJOR = '8'

# A row's tested_at is the run's own start time, so the window is tight. The
# ledger side tolerates arbitrarily old stamps (staleness is a feature there)
# but never future ones: a 2099 stamp would make lean mode skip a module forever.
MAX_FUTURE_SKEW = datetime.timedelta(minutes=5)
MAX_ROW_AGE = datetime.timedelta(days=30)

_CONTROL_CHARS = re.compile(r'[\x00-\x1f\x7f-\x9f]+')
_MD_SPECIAL = re.compile(r'([\\`*\[\]()<>|!&~])')


def warn(title, message):
    """GitHub Actions warning annotation (single line, no workflow-command injection)."""
    safe_title = _CONTROL_CHARS.sub(' ', str(title)).replace(',', ' ').replace(':', ' ')
    safe_message = _CONTROL_CHARS.sub(' ', str(message)).replace('%', '%25')
    print(f'::warning title={safe_title}::{safe_message}', flush=True)


def clean_text(value, limit=300):
    """Free text from data: control chars removed, whitespace collapsed, truncated."""
    if not isinstance(value, str):
        return ''
    text = _CONTROL_CHARS.sub(' ', value)
    text = ' '.join(text.split())
    if len(text) > limit:
        text = text[: limit - 1] + '…'
    return text


def md_escape(value):
    """Neutralize markdown/HTML in data before it lands in a generated .md file.

    Valid ids, versions, and target names never contain these characters (their
    allowlists exclude them), so this is a no-op for legitimate data and a
    defence-in-depth backstop for anything that slipped past validation.
    Underscore is deliberately left alone: it is a legal id character.
    """
    return _MD_SPECIAL.sub(r'\\\1', clean_text(str(value), limit=500))


def parse_timestamp(value):
    """Parse an ISO-8601 string into an aware UTC datetime, or None."""
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or len(text) > 40:
        return None
    if text.endswith(('Z', 'z')):
        text = text[:-1] + '+00:00'
    try:
        parsed = datetime.datetime.fromisoformat(text)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=datetime.timezone.utc)
        return parsed.astimezone(datetime.timezone.utc).replace(microsecond=0)
    except (ValueError, OverflowError):
        return None


def format_timestamp(moment):
    return moment.strftime('%Y-%m-%dT%H:%M:%SZ')


def _utc_now():
    return datetime.datetime.now(datetime.timezone.utc)


def load_known_majors(profiles_path=None):
    """Set of puppet majors (as '8', '9', ...) declared in the profiles file.

    None when the file is unreadable, in which case callers fall back to a plain
    1..99 range check.
    """
    path = profiles_path or os.environ.get('PROFILES_FILE', 'profiles/puppet_profiles.json')
    try:
        with open(path, 'r', encoding='utf-8') as handle:
            data = json.load(handle)
        majors = set()
        for profile in data.get('profiles', []):
            major = profile.get('puppet_major')
            if major is None:
                major = str(profile.get('puppet_core_version', '')).split('.')[0]
            if MAJOR_RE.match(str(major)):
                majors.add(str(int(str(major))))
        return majors or None
    except (OSError, ValueError, AttributeError, TypeError):
        return None


def normalize_major(value, valid_majors=None):
    """Return the canonical major string, or None if `value` is not an acceptable major.

    Blank/absent means "unstamped row" and maps to the legacy default (8), matching
    update_ledger's backward-compatibility behaviour.
    """
    if value is None or value == '':
        return DEFAULT_MAJOR
    if isinstance(value, bool) or not isinstance(value, (str, int)):
        return None
    text = str(value).strip()
    if not MAJOR_RE.match(text):
        return None
    major = str(int(text))
    if int(major) < 1:
        return None
    if valid_majors is not None and major not in valid_majors:
        return None
    return major


# --------------------------------------------------------------------------
# Status-row validation (module-status.json from CI artifacts)
# --------------------------------------------------------------------------

STATUS_FILE_NAME = 'module-status.json'
ARTIFACT_PREFIX = 'compatibility-'
MAX_STATUS_FILE_BYTES = 256 * 1024


def parse_artifact_name(name, known_ids=None):
    """Derive (module_id, lane, target_id) from a matrix-assigned artifact name.

    CI names artifacts `compatibility-<id>-unit` and
    `compatibility-<id>-acceptance-<target_id>`; the name comes from the matrix,
    not from anything module code can influence, so it is the authority for
    identity. `-diagnostics` artifacts are failure-only duplicates of the primary
    artifact and are ignored. Returns None for anything unrecognised.

    Ids may themselves contain `-acceptance-`, so the split can be ambiguous; when
    it is, only a split whose id is in `known_ids` (modules.json) is accepted, and
    a still-ambiguous name is rejected rather than guessed.
    """
    if not isinstance(name, str) or not name.startswith(ARTIFACT_PREFIX) or name.endswith('-diagnostics'):
        return None
    body = name[len(ARTIFACT_PREFIX):]
    candidates = []
    if body.endswith('-unit'):
        candidates.append((body[: -len('-unit')], 'unit', ''))
    marker = '-acceptance-'
    start = body.find(marker)
    while start != -1:
        candidates.append((body[:start], 'acceptance', body[start + len(marker):]))
        start = body.find(marker, start + 1)
    candidates = [
        c for c in candidates
        if ID_RE.match(c[0]) and (c[1] == 'unit' or TARGET_RE.match(c[2]))
    ]
    if known_ids:
        known = [c for c in candidates if c[0] in known_ids]
        if known:
            candidates = known
    return candidates[0] if len(candidates) == 1 else None


def validate_status_row(raw, identity, now=None, valid_majors=None):
    """Validate one parsed module-status.json against its artifact identity.

    Returns (clean_row, None) or (None, reason). The clean row is rebuilt from
    scratch with only the fields downstream code uses; `id`, `lane` and the
    acceptance target come from `identity`, never from the file.
    """
    module_id, lane, target_id = identity
    now = now or _utc_now()
    if not isinstance(raw, dict):
        return None, 'not a JSON object'

    if raw.get('id') != module_id:
        return None, f"embedded id {clean_text(str(raw.get('id')), 60)!r} does not match artifact id {module_id!r}"
    if raw.get('lane', 'unit') != lane:
        return None, f"embedded lane {clean_text(str(raw.get('lane')), 20)!r} does not match artifact lane {lane!r}"
    if lane == 'acceptance' and raw.get('acceptance_target') != target_id:
        return None, (f"embedded acceptance_target {clean_text(str(raw.get('acceptance_target')), 60)!r} "
                      f"does not match artifact target {target_id!r}")

    klass = raw.get('class')
    if klass not in VALID_CLASSES:
        return None, f"class {clean_text(str(klass), 30)!r} is not one of {', '.join(VALID_CLASSES)}"

    major = normalize_major(raw.get('puppet_major'), valid_majors)
    if major is None:
        return None, f"puppet_major {clean_text(str(raw.get('puppet_major')), 20)!r} is not a known Puppet major"

    version = raw.get('puppet_core_version', '')
    if version is None:
        version = ''
    if not isinstance(version, str) or not (version in ('', 'unknown') or VERSION_RE.match(version)):
        return None, f"puppet_core_version {clean_text(str(version), 40)!r} is not a valid version"

    stamp = raw.get('tested_at')
    if stamp in (None, ''):
        tested_at = now
    else:
        tested_at = parse_timestamp(stamp)
        if tested_at is None:
            return None, f"tested_at {clean_text(str(stamp), 50)!r} is not a parseable timestamp"
        if tested_at > now + MAX_FUTURE_SKEW:
            return None, f"tested_at {format_timestamp(tested_at)} is in the future"
        if tested_at < now - MAX_ROW_AGE:
            return None, f"tested_at {format_timestamp(tested_at)} is implausibly old (> {MAX_ROW_AGE.days}d)"

    def token(key):
        value = raw.get(key)
        return value if isinstance(value, str) and TOKEN_RE.match(value) else 'unknown'

    row = {
        'id': module_id,
        'lane': lane,
        'acceptance_target': target_id if lane == 'acceptance' else '',
        'class': klass,
        'compatibility_state': token('compatibility_state'),
        'metadata_status': token('metadata_status'),
        'dependency_status': token('dependency_status'),
        'documentation_status': token('documentation_status'),
        'puppet_core_version': version,
        'puppet_major': major,
        'tested_at': format_timestamp(tested_at),
        'message': clean_text(raw.get('message', '')),
    }
    return row, None


def _read_status_file(path):
    """Parse a status file defensively; returns (data, error)."""
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            return None, 'not a regular file'
        if os.path.getsize(path) > MAX_STATUS_FILE_BYTES:
            return None, f'larger than {MAX_STATUS_FILE_BYTES} bytes'
        with open(path, 'r', encoding='utf-8') as handle:
            return json.load(handle), None
    except (OSError, ValueError, RecursionError) as error:
        return None, f'unreadable ({type(error).__name__})'


def collect_status_rows(root, known_ids=None, valid_majors=None, now=None, report=None):
    """Collect validated module-status rows from the downloaded artifact tree.

    Only `<root>/<artifact-name>/module-status.json` is read, one level deep:
    nested copies (e.g. `<artifact>/x/module-status.json` planted by module code)
    are never opened. Each artifact's identity is parsed from its directory name;
    rows that disagree with it or fail validation are skipped with a warning.
    `report` (callable(title, message)) receives each rejection; defaults to a
    GitHub warning annotation.
    """
    report = report or warn
    now = now or _utc_now()
    rows = []
    if not os.path.isdir(root):
        return rows
    for name in sorted(os.listdir(root)):
        directory = os.path.join(root, name)
        if os.path.islink(directory) or not os.path.isdir(directory):
            continue
        if name.endswith('-diagnostics') and name.startswith(ARTIFACT_PREFIX):
            continue
        identity = parse_artifact_name(name, known_ids)
        if identity is None:
            if name.startswith(ARTIFACT_PREFIX):
                report('Ignored artifact', f'artifact {clean_text(name, 120)!r}: name does not identify a module/lane unambiguously')
            continue
        path = os.path.join(directory, STATUS_FILE_NAME)
        if not os.path.lexists(path):
            continue
        data, error = _read_status_file(path)
        if error:
            report('Rejected status row', f'artifact {clean_text(name, 120)!r}: {error}')
            continue
        row, reason = validate_status_row(data, identity, now, valid_majors)
        if reason:
            report('Rejected status row', f'artifact {clean_text(name, 120)!r}: {reason}')
            continue
        rows.append(row)
    return rows


# --------------------------------------------------------------------------
# Ledger sanitizing (read side: renderers, detect_changes, update_ledger)
# --------------------------------------------------------------------------

def _clean_timestamp(value, now):
    """Canonical ledger timestamp, or None if unparseable or in the future."""
    parsed = parse_timestamp(value)
    if parsed is None or parsed > now + MAX_FUTURE_SKEW:
        return None
    return format_timestamp(parsed)


def _sanitize_unit(unit, now, where, report):
    if not isinstance(unit, dict) or unit.get('class') not in VALID_CLASSES:
        report('Ledger row skipped', f'{where}: unit result has no valid class')
        return None
    clean = {'class': unit['class']}
    state = unit.get('compatibility_state')
    clean['compatibility_state'] = state if isinstance(state, str) and TOKEN_RE.match(state) else 'unknown'
    stamp = _clean_timestamp(unit.get('tested_at'), now)
    if stamp:
        clean['tested_at'] = stamp
    elif 'tested_at' in unit:
        report('Ledger value dropped', f'{where}: unit tested_at is invalid or in the future')
    run_id = unit.get('last_run_id', '')
    clean['last_run_id'] = run_id if isinstance(run_id, str) and RUN_ID_RE.match(run_id) else ''
    sha = unit.get('last_harness_sha', '')
    clean['last_harness_sha'] = sha if isinstance(sha, str) and SHA_RE.match(sha) else ''
    return clean


def _sanitize_acceptance(acceptance, now, where, report):
    if not isinstance(acceptance, dict):
        report('Ledger row skipped', f'{where}: acceptance result is not an object')
        return None
    targets = {}
    raw_targets = acceptance.get('targets')
    for name, klass in (raw_targets.items() if isinstance(raw_targets, dict) else []):
        if isinstance(name, str) and TARGET_RE.match(name) and klass in VALID_CLASSES:
            targets[name] = klass
        else:
            report('Ledger value dropped', f'{where}: invalid acceptance target entry {clean_text(str(name), 40)!r}')
    clean = {'targets': targets}
    if acceptance.get('class') in VALID_CLASSES:
        clean['class'] = acceptance['class']
    elif targets:
        clean['class'] = max(targets.values(), key=VALID_CLASSES.index)
    stamp = _clean_timestamp(acceptance.get('tested_at'), now)
    if stamp:
        clean['tested_at'] = stamp
    elif 'tested_at' in acceptance:
        report('Ledger value dropped', f'{where}: acceptance tested_at is invalid or in the future')
    return clean


def _sanitize_major_slice(slice_, now, where, report):
    clean = {}
    version = slice_.get('puppet_core_version')
    if isinstance(version, str) and VERSION_RE.match(version):
        clean['puppet_core_version'] = version
    elif version is not None:
        report('Ledger value dropped', f'{where}: invalid puppet_core_version')
    if 'unit' in slice_:
        unit = _sanitize_unit(slice_['unit'], now, where, report)
        if unit:
            clean['unit'] = unit
    if 'acceptance' in slice_:
        acceptance = _sanitize_acceptance(slice_['acceptance'], now, where, report)
        if acceptance is not None:
            clean['acceptance'] = acceptance
    for key in ('metadata_status', 'dependency_status', 'documentation_status'):
        value = slice_.get(key)
        if value is not None:
            clean[key] = value if isinstance(value, str) and TOKEN_RE.match(value) else 'unknown'
    coverage = slice_.get('coverage_state')
    if isinstance(coverage, str) and re.match(r'^[a-z][a-z0-9/+_-]{0,59}$', coverage):
        clean['coverage_state'] = coverage
    versions = slice_.get('validated_versions')
    if isinstance(versions, dict):
        kept = {}
        for ver, stamp in versions.items():
            cleaned = _clean_timestamp(stamp, now)
            if isinstance(ver, str) and VERSION_RE.match(ver) and cleaned:
                kept[ver] = cleaned
            else:
                report('Ledger value dropped', f'{where}: invalid validated_versions entry {clean_text(str(ver), 40)!r}')
        clean['validated_versions'] = kept
    return clean


def sanitize_ledger_modules(modules, now=None, report=None):
    """Return a cleaned copy of ledger['modules'] that is safe to render and act on.

    Malformed pieces (bad ids, non-numeric major keys, unknown classes,
    unparseable or future timestamps, non-version strings, wrong shapes) are
    dropped with a warning instead of raising, so one bad row can neither crash
    a renderer nor be rendered as raw markdown. For a well-formed ledger the
    result is identical to the input (no warnings, nothing dropped).
    """
    report = report or warn
    now = now or _utc_now()
    if not isinstance(modules, dict):
        if modules not in (None, {}):
            report('Ledger skipped', 'ledger "modules" is not an object')
        return {}
    clean = {}
    for module_id, entry in modules.items():
        if not isinstance(module_id, str) or not ID_RE.match(module_id) or not isinstance(entry, dict):
            report('Ledger row skipped', f'invalid module entry {clean_text(str(module_id), 60)!r}')
            continue
        where = f'module {module_id}'
        out = {}
        repo = entry.get('repo')
        if isinstance(repo, str) and REPO_URL_RE.match(repo):
            out['repo'] = repo
        elif repo:
            report('Ledger value dropped', f'{where}: repo is not an https URL')
        ref = entry.get('ref')
        if isinstance(ref, str) and re.match(r'^[A-Za-z0-9._/-]{1,200}$', ref):
            out['ref'] = ref
        if entry.get('disposition') in VALID_DISPOSITIONS:
            out['disposition'] = entry['disposition']
        elif 'disposition' in entry:
            report('Ledger value dropped', f'{where}: invalid disposition')
        for flag in ('deprecated', 'acceptance_configured'):
            if flag in entry:
                out[flag] = entry[flag] is True
        if entry.get('acceptance_status') in VALID_ACCEPTANCE_STATUSES:
            out['acceptance_status'] = entry['acceptance_status']
        elif 'acceptance_status' in entry:
            report('Ledger value dropped', f'{where}: invalid acceptance_status')
        if entry.get('acceptance_reason'):
            out['acceptance_reason'] = clean_text(entry['acceptance_reason'], 2000)
        majors = entry.get('puppet_majors')
        if isinstance(majors, dict):
            out_majors = {}
            for major, slice_ in majors.items():
                if not isinstance(major, str) or not MAJOR_RE.match(major) or int(major) < 1 or not isinstance(slice_, dict):
                    report('Ledger row skipped', f'{where}: invalid puppet_majors key {clean_text(str(major), 20)!r}')
                    continue
                out_majors[str(int(major))] = _sanitize_major_slice(slice_, now, f'{where} major {major}', report)
            out['puppet_majors'] = out_majors
        elif majors is not None:
            report('Ledger value dropped', f'{where}: puppet_majors is not an object')
        clean[module_id] = out
    return clean
