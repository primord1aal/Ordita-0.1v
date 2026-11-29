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
from .policy import TRIPS, CLOUD, LOCK, require, versions

PLAN = BackupPlan({**CLOUD, **LOCK}, tuple(versions()), tuple(versions(True)), state.capture,
                  state.validate_before, state.state_hash, state.protected_hash, body, row_hashes, PreviewPhase.REHEARSE_TRIPS)


class MigrationDatabase(Database):
    def apply_packet(self, statement):
        require(not self.read_only, 'Read-only client cannot apply a migration.')
        self.tool('psql', ['--no-psqlrc', '--set', 'ON_ERROR_STOP=1', '-Atq', '--dbname', self.url],
                  input=statement, timeout=120, atomic_write=True)


def write_receipt(path, receipt):
    path.write_text(json.dumps(receipt, indent=2) + '\n')
    return receipt


def execute(c, db, root, temporary, public, encrypted, passphrase='', proof=None, *,
            backup_factory=None, on_phase=ignore_phase, packet=TRIPS, plan=PLAN,
            validate_after=state.validate_after, validate_preserved=None):
    public = Path(public)
    public.mkdir(parents=True, exist_ok=True)
    base = {'source_sha': c['sha'], 'run_id': c['run_id'], 'project_ref': packet.cloud['project_ref'],
            'sql_sha256': packet.lock['sha256']}
    on_phase(PreviewPhase.SOURCE_CATALOG)
    doc = plan.capture(db)
    if c['operation'] == 'inspect':
        return write_receipt(public/'inspection.json', dict(
            base, status='read_only_inspection', versions=[item['version'] for item in doc['history']],
            no_retry_authorized=True))
    on_phase(PreviewPhase.SOURCE_BASELINE)
    plan.validate_before(doc)
    on_phase(PreviewPhase.SOURCE_FINGERPRINT)
    before = plan.state_hash(db)
    if c['operation'] == 'preview':
        kwargs = {} if backup_factory is None else {'factory': backup_factory}
        backup = create(db, root, temporary, encrypted, passphrase, plan=plan, on_phase=on_phase, **kwargs)
        on_phase(PreviewPhase.RECHECK_SOURCE)
        require(plan.state_hash(db) == before, 'Preview source changed.')
        on_phase(PreviewPhase.WRITE_RECEIPT)
        return write_receipt(public/'preview.json', dict(
            base, status='preview_passed', executor=packet.lock['executor'], before_versions=packet.versions(),
            pending=[packet.lock['version']], state_sha256=before, backup=backup))
    require(c['operation'] == 'apply' and isinstance(proof, dict), 'Preview proof required.')
    packet.validate_proof(proof, c)
    if validate_preserved is not None:
        on_phase('PREVIEW_SOURCE_MATCH')
    require(proof['state_sha256'] == before, 'Source changed since Preview.')
    if validate_preserved is not None:
        require(plan.protected_hash(db) == doc['preserved_sha256'], 'Protected rows changed during preflight.')
    statement = plan.body(root, before)
    on_phase('ATOMIC_APPLY')
    target = public/'apply.json'
    write_receipt(target, dict(base, status='apply_outcome_unknown'))
    try:
        db.apply_packet(statement)
        on_phase('POST_COMMIT')
        after = plan.capture(db)
        validate_after(after)
        verification = {} if validate_preserved is None else validate_preserved(doc, after, proof)
        return write_receipt(target, dict(base, status='applied_and_verified', versions=packet.versions(True),
                                          **verification))
    except Exception:
        try:
            observed = plan.capture(db)
            write_receipt(public/'apply_inspection.json', dict(
                base, status='read_only_after_apply_error',
                versions=[item['version'] for item in observed['history']], no_retry_authorized=True))
        except Exception:
            pass
        raise GuardError('Apply outcome requires read-only investigation.') from None


def main(on_phase, diagnostic, packet, plan, validate_after, *, validate_preserved=None):
    os.umask(0o077)
    on_phase('GATE_LOAD')
    root = Path(os.environ['GITHUB_WORKSPACE'])
    temporary = Path(os.environ['RUNNER_TEMP'])
    approved = json.loads((temporary/f'orbita-{packet.slug}-gate.json').read_text())
    c, proof = approved['context'], approved.get('preview')
    on_phase('REQUEST_VALIDATION')
    packet.validate_request(c, root)
    applying = c['operation'] == 'apply'
    if applying:
        require(isinstance(proof, dict), 'Verified Preview receipt required.')
        packet.validate_proof(proof, c)
    on_phase('CHECKOUT_VALIDATION')
    actual = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip()
    dirty = subprocess.check_output(['git', 'status', '--porcelain'], cwd=root, text=True).strip()
    require(actual == c['sha'] and not dirty, 'Checkout changed after gate.')
    on_phase('CONNECTION_VALIDATION')
    url = os.environ['ORBITA_DATABASE_URL']
    validate_connection(url, packet.cloud['project_ref'])
    validate_settings(c['operation'], packet.cloud['project_ref'])
    with tempfile.TemporaryDirectory(prefix=f'orbita-{packet.slug}-', dir=temporary) as directory:
        work = Path(directory)
        ca = work/'ca.pem'
        ca.write_text(os.environ['ORBITA_DATABASE_CA_PEM'])
        db = MigrationDatabase(url, packet.cloud['project_ref'], os.environ['PGPASSWORD'], ca,
                               read_only=not applying, check_read_only_session=False)
        diagnostic['db'] = db
        on_phase('READ_ONLY_PROBE')
        require(db.query('show transaction_read_only;') == 'on', 'Read-only control query required.')
        execute(c, db, root, work, root/f'build/{packet.slug}-public', root/f'build/{packet.slug}-backup',
                os.environ.get('ORBITA_ORDERS_BACKUP_PASSPHRASE', ''), proof, on_phase=on_phase,
                packet=packet, plan=plan, validate_after=validate_after, validate_preserved=validate_preserved)


def cli(packet=TRIPS, plan=PLAN, validate_after=state.validate_after, *, validate_preserved=None):
    stage = 'STARTUP'
    diagnostic = {}

    def phase(value):
        nonlocal stage
        stage = value.name if isinstance(value, PreviewPhase) else value

    try:
        main(phase, diagnostic, packet, plan, validate_after, validate_preserved=validate_preserved)
        return 0
    except SettingsError as error:
        report_settings_failure(error)
    except Exception as error:
        category = getattr(diagnostic.get('db'), 'failure_category', None)
        if isinstance(error, RestoreDataMismatch):
            category = error.difference.name
        elif category not in SAFE_CONNECTION_CATEGORIES:
            category = 'PRIVATE_ERROR'
        print(f'{packet.slug.upper()}_OPERATION_FAILED: stage={stage}; category={category}; no raw errors; no automatic retry.')
    return 1


if __name__ == '__main__':
    raise SystemExit(cli())
