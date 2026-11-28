"""The whole post-Trips package on disposable PostgreSQL and synthetic rows."""
import hashlib
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import time
import unittest

from tools.maps_migration.tests import test_maps_admission as maps
from tools.orders_migration.admission import GuardError
from tools.orders_migration.local import Native
from tools.trips_migration.atomic import body as trips_body
from tools.trips_migration.state import state_hash as trips_state_hash
from tools.trips_migration.runner import execute
from tools.trips_migration.tests.test_trips_admission import context
from tools.services_migration import state
from tools.services_migration.atomic import body
from tools.services_migration.policy import CLOUD, LOCK, PACKET, history, sources
from tools.services_migration.runner import PLAN

ROOT = maps.ROOT


class AdmissionTests(unittest.TestCase):
    def test_fixed_scope_and_no_cross_workflow_preview(self):
        c = context()
        PACKET.validate_request(c, ROOT)
        self.assertEqual(hashlib.sha256(sources(ROOT)).hexdigest(), LOCK['sha256'])
        with self.assertRaises(GuardError):
            PACKET.validate_request(dict(c, requested_ref=CLOUD['forbidden_ref']), ROOT)
        preview = dict(id=3, conclusion='success', event='workflow_dispatch', run_attempt=1,
                       head_sha=c['sha'], head_branch=CLOUD['branch'], display_title='Орбита Trips: preview @ '+c['sha'],
                       path='.github/workflows/orbita-trips-migration.yml')
        with self.assertRaises(GuardError):
            PACKET.validate_preview(preview, {}, dict(c, preview_run_id='3'))


class TransactionTests(unittest.TestCase):
    def setUp(self):
        maps.TransactionTests.setUp(self)
        self.db.execute(maps.body(ROOT, self.sha))
        self.db.execute(trips_body(ROOT, trips_state_hash(self.db)))
        self.db.psql(f"""insert into orbita_trip_location_private.latest
              values('{maps.ORDER}',55,82,12,'2026-11-29T00:00:00Z');
          insert into orbita_trip_people_private.vehicles(driver_id,make,model,color,plate)
              values('{maps.DRIVER}','Test make','Test model','Test color','A001AA');
          insert into orbita_mobile_private.map_budget values ('global','2026-11-29T00:00:00Z',213);""")
        self.before = state.capture(self.db)
        self.fingerprint = state.state_hash(self.db)
        state.validate(self.before, after=False)

    def test_backup_restores_existing_trips_and_rehearses_all_services(self):
        with TemporaryDirectory() as directory:
            path = Path(directory)
            receipt = execute(dict(context(), run_id='3'), self.db, ROOT, path/'work', path/'public',
                              path/'encrypted', 'synthetic-service-package-passphrase',
                              packet=PACKET, plan=PLAN, backup_factory=Native)
            self.assertEqual(receipt['status'], 'preview_passed')
            self.assertEqual(receipt['backup']['scope'], CLOUD['schemas'])
            self.assertTrue(receipt['backup']['decryption_checked'] and receipt['backup']['rehearsal_checked'])
            digest = hashlib.sha256((path/'encrypted/snapshot.tar.gpg').read_bytes()).hexdigest()
            self.assertEqual(receipt['backup']['encrypted_sha256'], digest)
            self.assertEqual(state.capture(self.db), self.before)

    def test_atomic_rollback_and_preservation_of_trip_data_and_rpc_grants(self):
        statement = body(ROOT, self.fingerprint)
        self.db.psql('update orbita_trip_location_private.latest set latitude=56;')
        with self.assertRaises(GuardError):
            self.db.execute(statement)
        self.assertEqual(state.capture(self.db)['history'], history())
        self.db.psql('update orbita_trip_location_private.latest set latitude=55;')
        sabotaged = statement.replace(b'DO $post$', b'DELETE FROM orbita_trip_location_private.latest; DO $post$', 1)
        with self.assertRaises(GuardError):
            self.db.execute(sabotaged)
        self.assertEqual(state.capture(self.db), self.before)
        self.db.execute(statement)
        after = state.capture(self.db)
        state.validate(after, after=True)
        self.assertEqual(after['history'], history(True))
        self.assertEqual(after['preserved_sha256'], self.before['preserved_sha256'])
        self.assertEqual(self.db.query('select plate from orbita_trip_people_private.vehicles;'), 'A001AA')
        self.assertEqual(self.db.query('select latitude from orbita_trip_location_private.latest;'), '55')
        self.assertEqual(self.db.query("""select not has_function_privilege('authenticated',
            'orbita_mobile_private.dispatch_scheduled_tick()','execute')
            and not has_table_privilege('authenticated','orbita_push_private.devices','select')
            and has_function_privilege('authenticated','orbita_admin_api.snapshot()','execute')
            and not has_function_privilege('anon','orbita_admin_api.snapshot()','execute');"""), 't')

    def test_scheduled_offer_respects_admin_restriction_and_enqueues_one_push(self):
        self.db.execute(body(ROOT, self.fingerprint))
        admin, restricted, available = [f'00000000-0000-4000-8000-{value:012d}' for value in range(10, 13)]
        sessions = {uid: f'00000000-0000-4000-8000-{value:012d}'
                    for value, uid in enumerate((admin, restricted, available), 20)}
        for uid in (admin, restricted, available):
            self.db.psql(f"""insert into auth.users(id,email) values('{uid}','{uid}@example.test');
              select orbita_mobile_private.admin_access('{uid}','provision',null,null,'Synthetic services fixture',false);
              insert into auth.sessions(id,user_id) values('{sessions[uid]}','{uid}');""")
        self.db.psql(f"""select orbita_mobile_private.admin_access(
          '{admin}','bootstrap','admin',null,'Synthetic services fixture',true);""")
        for driver in (restricted, available):
            self.db.psql(f"""select orbita_mobile_private.admin_access('{driver}','assign','driver',null,'Synthetic services fixture',false);
              insert into orbita_mobile_private.dispatch_drivers(driver_id,online,heartbeat_at)
              values('{driver}',false,clock_timestamp());""")

        def authenticated(uid, statement):
            claims = json.dumps({'sub': uid, 'session_id': sessions[uid], 'exp': int(time.time()) + 3600})
            return self.db.psql(f"""select set_config('request.jwt.claim.sub','{uid}',false);
              select set_config('request.jwt.claims','{claims}',false);
              {statement}""", role='authenticated').splitlines()[-1]

        restriction = authenticated(admin, f"""select orbita_admin_api.set_driver_restriction(
          '00000000-0000-4000-8000-000000000030','{restricted}',true);""")
        self.assertTrue(json.loads(restriction)['restricted'])
        self.assertEqual(authenticated(available, "select public.orbita_driver_push_device('synthetic-services-device');"), 't')
        self.db.psql(f"""update orbita_mobile_private.dispatch_drivers set online=true,heartbeat_at=clock_timestamp()
          where driver_id in ('{restricted}','{available}');""")
        self.assertEqual(self.db.query(f"select online from orbita_mobile_private.dispatch_drivers where driver_id='{restricted}';"), 'f')
        self.assertEqual(self.db.psql('select orbita_mobile_private.dispatch_scheduled_tick();'), 't')
        self.assertEqual(self.db.psql('select orbita_mobile_private.dispatch_scheduled_tick();'), 'f')
        queued = self.db.query(f"""select f.driver_id, f.expires_at-f.created_at
          from orbita_mobile_private.dispatch_offers f join orbita_mobile_private.driver_offer_push q on q.event_id=f.id
          where f.order_id='{maps.ORDER}' and f.status='pending';""")
        self.assertEqual(queued, f'{available}|00:00:25')
        self.assertEqual(self.db.query('select count(*) from orbita_mobile_private.driver_offer_push;'), '1')
        self.assertEqual(self.db.psql('select recipient_id from orbita_mobile_private.claim_driver_offer_push(8);'), available)
        snapshot = json.loads(authenticated(admin, 'select orbita_admin_api.snapshot();'))
        self.assertEqual(snapshot['active_orders'][0]['id'], maps.ORDER)
        self.assertEqual({row['driver_id'] for row in snapshot['queue']}, {available})
