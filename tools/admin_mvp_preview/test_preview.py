"""Rehearse the exact Preview packet on a disposable PostgreSQL cluster."""
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.orders_migration.admission import GuardError
from tools.orders_migration.local import Native
from tools.services_migration.atomic import body as services_body
from tools.services_migration.tests import test_services_admission as fixture
from tools.trips_migration.runner import execute
from tools.trips_migration.tests.test_trips_admission import context

from .packet import CLOUD, LOCK, OPERATIONS, PACKET, PLAN, body, capture, state_hash


class AdmissionTests(unittest.TestCase):
    def test_only_first_manual_preview_of_the_pinned_branch(self):
        approved = context()
        PACKET.validate_request(approved, fixture.ROOT)
        for changes in ({'operation': 'apply'}, {'operation': 'inspect'}, {'attempt': '2'},
                        {'git_ref': 'refs/heads/main'}, {'requested_ref': CLOUD['forbidden_ref']}):
            with self.subTest(changes=changes), self.assertRaises(GuardError):
                PACKET.validate_request({**approved, **changes}, fixture.ROOT)
        with self.assertRaises(GuardError):
            PACKET.validate_source(approved, fixture.ROOT, {'ORBITA_DISPATCH_ALLOWED_SHA': 'a' * 40})


class PreviewTests(unittest.TestCase):
    def setUp(self):
        fixture.TransactionTests.setUp(self)
        self.db.execute(services_body(fixture.ROOT, self.fingerprint))
        for version, name in OPERATIONS.items():
            self.db.psql(f"""insert into supabase_migrations.schema_migrations(version, name, statements)
                values ('{version}', '{name}', array['select 1;']);""")
        self.before = capture(self.db)
        PLAN.validate_before(self.before)

    def test_backup_restores_and_rehearses_without_changing_source(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            receipt = execute(dict(context(), run_id='7'), self.db, fixture.ROOT, path/'work', path/'public',
                              path/'encrypted', 'synthetic-dispatcher-preview-passphrase',
                              packet=PACKET, plan=PLAN, backup_factory=Native)
            self.assertEqual(receipt['status'], 'preview_passed')
            self.assertEqual(receipt['before_versions'], PACKET.versions())
            self.assertEqual(receipt['pending'], [LOCK['version']])
            self.assertTrue(receipt['backup']['decryption_checked'] and receipt['backup']['restore_checked']
                            and receipt['backup']['rehearsal_checked'])
            digest = hashlib.sha256((path/'encrypted/snapshot.tar.gpg').read_bytes()).hexdigest()
            self.assertEqual(receipt['backup']['encrypted_sha256'], digest)
            self.assertEqual(capture(self.db), self.before)

    def test_changed_operational_entry_and_failed_postflight(self):
        with self.assertRaises(GuardError):
            history = [dict(record) for record in self.before['history']]
            next(r for r in history if r['version'] in OPERATIONS)['name'] = 'unexpected'
            PLAN.validate_before(dict(self.before, history=history))

        statement = body(fixture.ROOT, state_hash(self.db))
        damaged = statement.replace(b'DO $post$', b'DELETE FROM orbita_admin_private.tariffs; DO $post$', 1)
        with self.assertRaises(GuardError):
            self.db.execute(damaged)
        self.assertEqual(capture(self.db), self.before)
