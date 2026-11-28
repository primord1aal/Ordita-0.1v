"""Run a separately approved Trips operation without exposing private errors."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

from tools.maps_migration.backup import BackupPlan, PreviewPhase, RestoreDataMismatch, create, ignore_phase
from tools.maps_migration.policy import validate_connection
from tools.maps_migration.state import row_hashes
from tools.migration_preflight import SettingsError, report_settings_failure, validate_settings
from tools.orders_migration.admission import GuardError
from dbtools import Database, SAFE_CONNECTION_CATEGORIES

from . import state
from .atomic import body
from .policy import CLOUD, LOCK, require, validate_proof, validate_request, versions

PLAN = BackupPlan({**CLOUD, **LOCK}, tuple(versions()), tuple(versions(True)), state.capture,
                  state.validate_before, state.state_hash, state.protected_hash, body, row_hashes, PreviewPhase.REHEARSE_TRIPS)


class TripsDatabase(Database):
    def apply_trips(self, statement):
        require(not self.read_only, 'Read-only client cannot apply Trips.')
        self.tool('psql', ['--no-psqlrc', '--set', 'ON_ERROR_STOP=1', '-Atq', '--dbname', self.url],
                  input=statement, timeout=120, atomic_write=True)


def write_receipt(path, receipt):
    path.write_text(json.dumps(receipt, indent=2) + '\n')
    return receipt


def execute(c, db, root, temporary, public, encrypted, passphrase='', proof=None, *,
            backup_factory=None, on_phase=ignore_phase):
    public = Path(public)
    public.mkdir(parents=True, exist_ok=True)
    base = {'source_sha': c['sha'], 'run_id': c['run_id'], 'project_ref': CLOUD['project_ref'],
            'sql_sha256': LOCK['sha256']}
    on_phase(PreviewPhase.SOURCE_CATALOG)
    doc = state.capture(db)
    if c['operation'] == 'inspect':
        return write_receipt(public/'inspection.json', dict(
            base, status='read_only_inspection', versions=[item['version'] for item in doc['history']],
            no_retry_authorized=True))
    on_phase(PreviewPhase.SOURCE_BASELINE)
    state.validate_before(doc)
    on_phase(PreviewPhase.SOURCE_FINGERPRINT)
    before = state.state_hash(db)
    if c['operation'] == 'preview':
        kwargs = {} if backup_factory is None else {'factory': backup_factory}
        backup = create(db, root, temporary, encrypted, passphrase, plan=PLAN, on_phase=on_phase, **kwargs)
        on_phase(PreviewPhase.RECHECK_SOURCE)
        require(state.state_hash(db) == before, 'Preview source changed.')
        on_phase(PreviewPhase.WRITE_RECEIPT)
        return write_receipt(public/'preview.json', dict(
            base, status='preview_passed', executor=LOCK['executor'], before_versions=versions(),
            pending=[LOCK['version']], state_sha256=before, backup=backup))
    require(c['operation'] == 'apply' and isinstance(proof, dict), 'Preview proof required.')
    validate_proof(proof, c)
    require(proof['state_sha256'] == before, 'Source changed since Preview.')
    statement = body(root, before)
    on_phase('ATOMIC_APPLY')
    target = public/'apply.json'
    write_receipt(target, dict(base, status='apply_outcome_unknown'))
    try:
        db.apply_trips(statement)
        on_phase('POST_COMMIT')
        state.validate_after(state.capture(db))
        return write_receipt(target, dict(base, status='applied_and_verified', versions=versions(True)))
    except Exception:
        try:
            observed = state.capture(db)
            write_receipt(public/'apply_inspection.json', dict(
                base, status='read_only_after_apply_error',
                versions=[item['version'] for item in observed['history']], no_retry_authorized=True))
        except Exception:
            pass
        raise GuardError('Apply outcome requires read-only investigation.') from None


def main(on_phase, diagnostic):
    os.umask(0o077)
    on_phase('GATE_LOAD')
    root = Path(os.environ['GITHUB_WORKSPACE'])
    temporary = Path(os.environ['RUNNER_TEMP'])
    approved = json.loads((temporary/'orbita-trips-gate.json').read_text())
    c, proof = approved['context'], approved.get('preview')
    on_phase('REQUEST_VALIDATION')
    validate_request(c, root)
    applying = c['operation'] == 'apply'
    if applying:
        require(isinstance(proof, dict), 'Verified Preview receipt required.')
        validate_proof(proof, c)
    on_phase('CHECKOUT_VALIDATION')
    actual = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip()
    dirty = subprocess.check_output(['git', 'status', '--porcelain'], cwd=root, text=True).strip()
    require(actual == c['sha'] and not dirty, 'Checkout changed after gate.')
    on_phase('CONNECTION_VALIDATION')
    url = os.environ['ORBITA_DATABASE_URL']
    validate_connection(url, CLOUD['project_ref'])
    validate_settings(c['operation'], CLOUD['project_ref'])
    with tempfile.TemporaryDirectory(prefix='orbita-trips-', dir=temporary) as directory:
        work = Path(directory)
        ca = work/'ca.pem'
        ca.write_text(os.environ['ORBITA_DATABASE_CA_PEM'])
        db = TripsDatabase(url, CLOUD['project_ref'], os.environ['PGPASSWORD'], ca,
                           read_only=not applying, check_read_only_session=False)
        diagnostic['db'] = db
        on_phase('READ_ONLY_PROBE')
        require(db.query('show transaction_read_only;') == 'on', 'Read-only control query required.')
        execute(c, db, root, work, root/'build/trips-public', root/'build/trips-backup',
                os.environ.get('ORBITA_ORDERS_BACKUP_PASSPHRASE', ''), proof, on_phase=on_phase)


def cli():
    stage = 'STARTUP'
    diagnostic = {}

    def phase(value):
        nonlocal stage
        stage = value.name if isinstance(value, PreviewPhase) else value

    try:
        main(phase, diagnostic)
        return 0
    except SettingsError as error:
        report_settings_failure(error)
    except Exception as error:
        category = getattr(diagnostic.get('db'), 'failure_category', None)
        if isinstance(error, RestoreDataMismatch):
            category = error.difference.name
        elif category not in SAFE_CONNECTION_CATEGORIES:
            category = 'PRIVATE_ERROR'
        print(f'TRIPS_OPERATION_FAILED: stage={stage}; category={category}; no raw errors; no automatic retry.')
    return 1


if __name__ == '__main__':
    raise SystemExit(cli())
