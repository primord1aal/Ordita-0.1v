"""Rehearse the exact Preview packet on a disposable PostgreSQL cluster."""
import hashlib
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tools.orders_migration.admission import GuardError
from tools.orders_migration.local import Native
from tools.services_migration.atomic import body as services_body
from tools.services_migration.tests import test_services_admission as fixture
from tools.trips_migration.runner import execute
from tools.trips_migration.tests.test_trips_admission import context

from .packet import CLOUD, LOCK, OPERATIONS, PACKET, PLAN, body, capture, catalogue_objects, state_hash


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
        self.db.psql("""
            alter table supabase_migrations.schema_migrations
              add column created_by text,
              add column idempotency_key text unique,
              add column rollback text[];
            update supabase_migrations.schema_migrations
              set created_by='synthetic-owner', idempotency_key='ops-fixture', rollback=array['select 2;']
              where version='20261128212652';
        """)
        self.before = capture(self.db)
        PLAN.validate_before(self.before)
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

        statement = body(fixture.ROOT, state_hash(self.db)).replace(
            b'DO $post$',
            b"UPDATE supabase_migrations.schema_migrations SET rollback=NULL "
            b"WHERE version='20261128212652'; DO $post$",
            1,
        )
        with self.assertRaises(GuardError):
            self.db.execute(statement)
        self.assertEqual(capture(self.db), self.before)

    def test_changed_operational_entry_and_failed_postflight(self):
        with redirect_stdout(StringIO()), self.assertRaises(GuardError):
            history = [dict(record) for record in self.before['history']]
            next(r for r in history if r['version'] in OPERATIONS)['name'] = 'unexpected'
            PLAN.validate_before(dict(self.before, history=history))

        statement = body(fixture.ROOT, state_hash(self.db))
        damaged = statement.replace(b'DO $post$', b'DELETE FROM orbita_admin_private.tariffs; DO $post$', 1)
        with self.assertRaises(GuardError):
            self.db.execute(damaged)
        self.assertEqual(capture(self.db), self.before)

    def test_baseline_diagnostics_use_only_pinned_identifiers_and_fixed_codes(self):
        self.assertEqual(catalogue_objects(self.before['catalog']), LOCK['before_objects'])
        history = [dict(record) for record in self.before['history']]
        next(r for r in history if r['version'] == '20261128212652')['entries'] = None
        functions = [entry for entry in self.before['catalog']['functions']
                     if entry[:3] != ['orbita_admin_api', 'snapshot', '']]
        functions.append(['public', 'unreviewed-object-content', '', 'unreviewed-sql'])
        changed = dict(self.before, history=history, application_sha256='0'*64,
                       catalog=dict(self.before['catalog'], functions=functions))
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(GuardError):
            PLAN.validate_before(changed)
        self.assertIn('OPERATION_STATEMENTS_20261128212652', output.getvalue())
        self.assertIn('APPLICATION_CATALOGUE', output.getvalue())
        self.assertIn('functions:orbita_admin_api.snapshot', output.getvalue())
        self.assertNotIn('unreviewed-', output.getvalue())

    def test_history_table_rejects_unknown_columns_and_client_access(self):
        self.db.psql('grant select on supabase_migrations.schema_migrations to authenticated;')
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(GuardError):
            PLAN.validate_before(capture(self.db))
        self.assertIn('MIGRATION_TABLE_CLIENT_ACL', output.getvalue())
        self.db.psql("""
            revoke select on supabase_migrations.schema_migrations from authenticated;
            alter table supabase_migrations.schema_migrations add column unknown_field text;
        """)
        output = StringIO()
        with redirect_stdout(output), self.assertRaises(GuardError):
            PLAN.validate_before(capture(self.db))
        self.assertIn('MIGRATION_TABLE_COLUMNS', output.getvalue())
