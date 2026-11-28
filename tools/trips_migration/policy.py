"""The fixed post-Maps packet and its GitHub admission."""
import hashlib
import json
from pathlib import Path

from tools.maps_migration.policy import (
    ENV_ONLY, HEX40, HEX64, LOCK as MAPS_LOCK, history as maps_history,
    sources as maps_sources, validate_environment as maps_environment,
)
from tools.migration_preflight import validate_admission_settings
from tools.orders_migration.admission import require

LOCK = json.loads(Path(__file__).with_name('lock.json').read_text())
CLOUD = {**MAPS_LOCK, 'workflow': LOCK['workflow']}
TITLE = 'Орбита Trips: '
SCHEMAS = ('orbita_trip_history_private', 'orbita_trip_location_private', 'orbita_trip_people_private')


def checked_sources(root, lock):
    chunks = []
    for item in lock['sources']:
        path = Path(root) / item['path']
        require(path.is_file() and not path.is_symlink(), 'Fixed packet source missing.')
        raw = path.read_bytes()
        require(hashlib.sha256(raw).hexdigest() == item['sha256'], 'Packet source differs.')
        require(raw.endswith(b'\n'), 'Packet source must end with a newline.')
        chunks.append(raw)
    raw = b'\n'.join(chunks)
    require(hashlib.sha256(raw).hexdigest() == lock['sha256'], 'Packet digest differs.')
    return raw


def sources(root):
    maps_sources(root)
    return checked_sources(root, LOCK)


def history(after=False):
    baseline = maps_history(True)
    if after:
        baseline.append(dict(version=LOCK['version'], name=LOCK['name'], entries=1, sha256=LOCK['sha256']))
    return baseline


def verify_packet(root):
    sources(root)
    from .state import reference
    for phase in ('before', 'after'):
        reference(phase)


class PacketAdmission:
    def __init__(self, lock, cloud, title, slug, history, verify_packet):
        self.lock = lock
        self.cloud = cloud
        self.title = title
        self.slug = slug
        self.history = history
        self.verify_packet = verify_packet

    def versions(self, after=False):
        return [entry['version'] for entry in self.history(after)]

    def validate_source(self, c, root, outside=None):
        require(c.get('event') == 'workflow_dispatch' and c.get('operation') in ('preview', 'apply', 'inspect'),
                'Manual operation required.')
        require(c.get('repository') == self.cloud['repository'] and c.get('git_ref') == 'refs/heads/' + self.cloud['branch'],
                'Wrong repository/branch.')
        require(str(c.get('attempt')) == '1' and c.get('repo_enabled') == 'true', 'No retry/repository admission.')
        require(HEX40.fullmatch(c.get('sha', '')) and c['sha'] == c.get('approved_sha') == c.get('checkout_sha'),
                'Exact source SHA required.')
        if outside is not None:
            require(all(not outside.get(k) for k in ENV_ONLY), 'Admission controls outside Environment.')
        self.verify_packet(root)

    def validate_request(self, c, root):
        self.validate_source(c, root)
        validate_admission_settings(c, self.cloud['project_ref'], self.cloud['forbidden_ref'])
        if c['operation'] == 'apply':
            require(c.get('preview_run_id', '').isascii() and c.get('preview_run_id', '').isdigit() and HEX64.fullmatch(c.get('backup_sha256', '')),
                    'Preview and backup required.')
        else:
            require(not c.get('preview_run_id') and not c.get('backup_sha256'), 'Preview proof is Apply-only.')

    def validate_proof(self, receipt, c):
        backup = receipt.get('backup', {})
        require(receipt.get('status') == 'preview_passed' and receipt.get('source_sha') == c['sha']
                and str(receipt.get('run_id')) == c['preview_run_id']
                and receipt.get('project_ref') == self.cloud['project_ref'] and receipt.get('sql_sha256') == self.lock['sha256']
                and receipt.get('executor') == self.lock['executor'] and receipt.get('before_versions') == self.versions()
                and receipt.get('pending') == [self.lock['version']] and HEX64.fullmatch(receipt.get('state_sha256', '')),
                'Preview provenance differs.')
        require(backup.get('encrypted_sha256') == c['backup_sha256'] and backup.get('network') == 'none'
                and backup.get('scope') == self.cloud['schemas'] and backup.get('before_versions') == self.versions()
                and backup.get('after_versions') == self.versions(True)
                and all(backup.get(key) is True for key in ('decryption_checked', 'restore_checked', 'rehearsal_checked')),
                'Verified scoped backup required.')

    def validate_preview(self, run, receipt, c):
        require(str(run.get('id')) == c['preview_run_id'] and run.get('conclusion') == 'success'
                and run.get('event') == 'workflow_dispatch' and run.get('run_attempt') == 1
                and run.get('head_sha') == c['sha'] and run.get('head_branch') == self.cloud['branch']
                and run.get('path') == '.github/workflows/' + self.cloud['workflow']
                and run.get('display_title') == self.title + 'preview @ ' + c['sha'], 'Invalid Preview run.')
        self.validate_proof(receipt, c)

    def no_prior_apply(self, runs, current):
        require(not any(int(run['id']) < int(current) and run.get('event') == 'workflow_dispatch'
                        and run.get('display_title', '').startswith(self.title + 'apply @') for run in runs),
                'Prior Apply requires separately authorized inspection.')


def validate_environment(environment, branches, reviews):
    maps_environment(environment, branches, reviews)


TRIPS = PacketAdmission(LOCK, CLOUD, TITLE, 'trips', history, verify_packet)
versions = TRIPS.versions
validate_source = TRIPS.validate_source
validate_request = TRIPS.validate_request
validate_proof = TRIPS.validate_proof
validate_preview = TRIPS.validate_preview
no_prior_apply = TRIPS.no_prior_apply
