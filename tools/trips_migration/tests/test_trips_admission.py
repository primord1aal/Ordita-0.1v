"""Trip packet guards and an actual isolated restore/rehearsal with synthetic data."""
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.maps_migration.policy import validate_connection
from tools.maps_migration.tests import test_maps_admission as maps
from tools.orders_migration.admission import GuardError
from tools.orders_migration.local import Native
from tools.trips_migration import state
from tools.trips_migration.atomic import body
from tools.trips_migration.policy import (CLOUD, LOCK, TITLE, history, no_prior_apply, sources,
                                          validate_preview, validate_request, versions)
from tools.trips_migration.runner import execute

ROOT = maps.ROOT


def context():
    return maps.PolicyTests().context()


def preview_receipt(sha, run_id, encrypted, state_sha):
    return {
        'status': 'preview_passed', 'run_id': run_id, 'source_sha': sha,
        'project_ref': CLOUD['project_ref'], 'sql_sha256': LOCK['sha256'], 'executor': LOCK['executor'],
        'before_versions': versions(), 'pending': [LOCK['version']], 'state_sha256': state_sha,
        'backup': {'scope': CLOUD['schemas'], 'network': 'none', 'encrypted_sha256': encrypted,
                   'before_versions': versions(), 'after_versions': versions(True),
                   'decryption_checked': True, 'restore_checked': True, 'rehearsal_checked': True},
    }


class AdmissionTests(unittest.TestCase):
    def test_exact_packet_branch_and_test_project(self):
        c = context()
        validate_request(c, ROOT)
        self.assertEqual(hashlib.sha256(sources(ROOT)).hexdigest(), LOCK['sha256'])
        for field, value in [('attempt', '2'), ('sha', 'c'*40), ('allowed_sha', 'b'*40),
                             ('git_ref', 'refs/heads/main'), ('requested_ref', CLOUD['forbidden_ref'])]:
            with self.subTest(field=field), self.assertRaises(GuardError):
                validate_request(dict(c, **{field: value}), ROOT)
        endpoint = 'aws-0-eu-north-1.pooler.supabase.com:5432/postgres?sslmode=verify-full'
        validate_connection(f"postgresql://postgres.{CLOUD['project_ref']}@{endpoint}", CLOUD['project_ref'])
        with self.assertRaises(GuardError):
            validate_connection(f"postgresql://postgres.{CLOUD['forbidden_ref']}@{endpoint}", CLOUD['project_ref'])

    def test_apply_requires_original_successful_preview_and_retained_ciphertext_digest(self):
        sha, encrypted = 'a'*40, 'b'*64
        c = dict(context(), operation='apply', allowed_operation='apply', preview_run_id='7', backup_sha256=encrypted)
        validate_request(c, ROOT)
        run = dict(id=7, conclusion='success', event='workflow_dispatch', run_attempt=1, head_sha=sha,
                   head_branch=CLOUD['branch'], path='.github/workflows/'+CLOUD['workflow'],
                   display_title=TITLE+'preview @ '+sha)
        receipt = preview_receipt(sha, '7', encrypted, 'c'*64)
        validate_preview(run, receipt, c)
        for bad_run in (dict(run, run_attempt=2), dict(run, conclusion='failure'),
                        dict(run, path='.github/workflows/orbita-maps-migration.yml')):
            with self.assertRaises(GuardError):
                validate_preview(bad_run, receipt, c)
        with self.assertRaises(GuardError):
            validate_preview(run, receipt, dict(c, backup_sha256='d'*64))
        with self.assertRaises(GuardError):
            validate_preview(run, dict(receipt, backup=dict(receipt['backup'], rehearsal_checked=False)), c)
        no_prior_apply([dict(id=5, event='workflow_dispatch', display_title='Орбита Maps: apply @ a')], '8')
        with self.assertRaises(GuardError):
            no_prior_apply([dict(id=5, event='workflow_dispatch', display_title=TITLE+'apply @ a')], '8')


class TransactionTests(unittest.TestCase):
    def setUp(self):
        maps.TransactionTests.setUp(self)
        self.db.execute(maps.body(ROOT, self.sha))
        self.db.psql("insert into orbita_mobile_private.map_budget values ('global','2026-11-29T00:00:00Z',213);")
        self.trips_before = state.capture(self.db)
        state.validate_before(self.trips_before)

    def test_backup_and_restore_rehearse_exact_packet_then_apply_preserves_existing_state(self):
        with TemporaryDirectory() as directory:
            paths = Path(directory)
            c = dict(context(), run_id='1')
            receipt = execute(c, self.db, ROOT, paths/'work', paths/'public', paths/'encrypted',
                              'synthetic-trips-passphrase-for-local-postgres', backup_factory=Native)
            self.assertEqual(receipt['status'], 'preview_passed')
            self.assertTrue(receipt['backup']['rehearsal_checked'])
            self.assertEqual(receipt['backup']['network'], 'native_test_unix_only')
            digest = hashlib.sha256((paths/'encrypted/snapshot.tar.gpg').read_bytes()).hexdigest()
            self.assertEqual(receipt['backup']['encrypted_sha256'], digest)
            self.assertEqual(state.capture(self.db), self.trips_before)
            changes = dict(c, run_id='2', operation='apply', preview_run_id='1', backup_sha256=digest)
            # Present the production network marker after proving the socket-only local restore.
            receipt['backup']['network'] = 'none'
            self.db.apply_packet = self.db.execute
            protected = state.protected_hash(self.db)
            result = execute(changes, self.db, ROOT, paths/'work', paths/'apply', paths/'encrypted', proof=receipt)
            self.assertEqual(result['status'], 'applied_and_verified')
            self.assertEqual(state.protected_hash(self.db), protected)
            self.assertEqual(self.db.query('select units from orbita_mobile_private.map_budget;'), '213')
            self.assertEqual(state.capture(self.db)['history'], history(True))
            with self.assertRaises(GuardError):
                execute(changes, self.db, ROOT, paths/'work', paths/'apply', paths/'encrypted', proof=receipt)

    def test_live_drift_blocks_ddl_and_postflight_failure_rolls_back_all_three(self):
        fingerprint = state.state_hash(self.db)
        self.db.psql('update orbita_mobile_private.map_budget set units=214;')
        with self.assertRaises(GuardError):
            self.db.execute(body(ROOT, fingerprint))
        self.assertEqual(state.capture(self.db)['history'], history())
        fingerprint = state.state_hash(self.db)
        before = state.capture(self.db)
        statement = body(ROOT, fingerprint).replace(b'DO $post$', b'DROP SCHEMA orbita_trip_people_private CASCADE; DO $post$', 1)
        with self.assertRaises(GuardError):
            self.db.execute(statement)
        self.assertEqual(state.capture(self.db), before)
        self.db.psql('grant execute on function public.orbita_map_budget(uuid,integer) to authenticated;')
        with self.assertRaises(GuardError):
            state.validate_before(state.capture(self.db))
