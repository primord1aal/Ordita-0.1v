"""Guest dispatch, contact visibility, vehicle edits, and stored fares on local PostgreSQL."""

from concurrent.futures import ThreadPoolExecutor
import json
import unittest
import uuid

try:
    from . import test_orbita_admin_phone_orders_sql as phone
except ImportError:
    import test_orbita_admin_phone_orders_sql as phone

base = phone.base
GUEST = '+79000000001'
DRIVER = '+79000000002'
VEHICLE = {'make': 'Тест', 'model': 'Модель', 'color': 'Серый', 'plate': 'A 123 BB'}


class AdminMvpTests(unittest.TestCase):
    records = []
    for method in ('setUpClass', 'stop_server', 'sql', 'owner', 'tearDown', 'admin',
                   'action_sql', 'action', 'client_raw', 'expire', 'statement',
                   'rpc', 'online', 'offer', 'respond'):
        locals()[method] = phone.AdminPhoneOrderTests.__dict__[method]

    @classmethod
    def tearDownClass(cls):
        cls.stop_server()

    def setUp(self):
        phone.dispatch.DispatchSQLTests.setUp(self)
        for name in ('20261120173504_managed_maps.sql', 'orbita_trip_history.sql',
                     'orbita_trip_location.sql', 'orbita_trip_people.sql'):
            self.apply_file(phone.PROPOSALS / name)
        service_plan = base.ROOT / 'tools/services_migration/lock.json'
        for source in json.loads(service_plan.read_text())['sources']:
            self.apply_file(base.ROOT / source['path'])
        self.apply_file(phone.PROPOSALS / 'orbita_admin_mvp.sql')

    def apply_file(self, path):
        self.admin('begin;\n' + path.read_text() + '\ncommit;')

    def test_shift_recovers_before_expiry_without_moving_queue(self):
        self.apply_file(phone.PROPOSALS / 'orbita_shift_recovery.sql')
        driver = base.D
        self.online(driver)
        line = 'orbita_mobile_private.dispatch_drivers'
        original_position = self.admin(f"select queue_position from {line} where driver_id='{driver}';")
        self.admin(f"update {line} set heartbeat_at=clock_timestamp()-interval '45 seconds' where driver_id='{driver}';")
        order = self.call(self.guest_sql(uuid.uuid4()))
        self.assertEqual(self.admin('select count(*) from orbita_mobile_private.dispatch_offers;'), '0')
        self.assertEqual(self.admin(f"select online from {line} where driver_id='{driver}';"), 't')
        recovered, _ = self.client_raw('select public.orbita_driver_heartbeat();', uid=driver)
        self.assertEqual(recovered.returncode, 0, recovered.stderr)
        self.assertEqual(recovered.stdout.splitlines()[-1], 't')
        self.assertEqual(self.admin(f"select queue_position from {line} where driver_id='{driver}';"), original_position)
        offer = self.offer(driver)
        self.assertEqual(self.respond(offer, driver=driver)['order']['id'], order['order_id'])

        self.admin(f"update {line} set heartbeat_at=clock_timestamp()-interval '61 seconds' where driver_id='{driver}';")
        expired, _ = self.client_raw('select public.orbita_driver_heartbeat();', uid=driver)
        self.assertEqual(expired.returncode, 0, expired.stderr)
        self.assertEqual(expired.stdout.splitlines()[-1], 'f')
        state = self.rpc('driver_poll', uid=driver)
        self.assertFalse(state['online'])
        self.assertEqual(state['order']['id'], order['order_id'])
        self.assertEqual(state['order']['status'], 'accepted')

        self.apply_file(phone.PROPOSALS / 'orbita_shift_recovery_rollback.sql')
        self.apply_file(phone.PROPOSALS / 'orbita_shift_recovery.sql')

    def test_push_is_event_driven_and_distinguishes_passenger_from_driver(self):
        for candidate in ('orbita_shift_recovery.sql', 'orbita_push_automatic.sql', 'orbita_passenger_push.sql'):
            self.apply_file(phone.PROPOSALS / candidate)
        # Private fixture replaces only pg_net and Vault. It cannot reach a provider.
        self.admin("""
          create schema net;
          create table net.calls (url text, headers jsonb);
          create function net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds integer)
          returns bigint language sql as $$ insert into net.calls values(url,headers) returning 1::bigint $$;
          create schema vault;
          create table vault.decrypted_secrets (name text primary key, decrypted_secret text);
          insert into vault.decrypted_secrets values
            ('orbita_push_worker_key',repeat('x',32)),('orbita_push_worker_bearer','xyz.abc.xyz');
        """)
        self.assertEqual(self.admin('select public.orbita_driver_push_automatic_enabled();'), 'f')
        self.call('select public.orbita_driver_push_automatic_enabled();', actor=base.B, error='permission denied')
        driver_token = 'synthetic-only-driver-token'
        passenger_token = 'synthetic-only-passenger-token'
        self.call(f"select public.orbita_driver_push_device('{driver_token}');", actor=base.D)
        self.call(f"select public.orbita_passenger_push_device('{passenger_token}');", actor=base.B)
        self.online()
        self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': base.PICKUP,
                            'destination': base.DESTINATION}, uid=base.B)
        self.assertEqual(self.admin('select count(*) from net.calls;'), '0')
        offer = self.offer(base.D)
        driver_event = json.loads(self.admin('select row_to_json(q) from public.orbita_driver_push_claim_v2(8) q;'))
        self.assertEqual(driver_event['kind'], 'driver_offer')
        self.assertEqual(driver_event['event_id'], offer)
        self.admin("update orbita_push_private.automatic_delivery set enabled=true;")
        self.assertEqual(self.admin('select orbita_push_private.wake_automatic_delivery();'), 'f')
        accepted = self.respond(offer, driver=base.D)['order']
        self.assertEqual(self.admin("select count(*) from net.calls where headers->>'x-orbita-automatic'='1';"), '1')
        self.assertEqual(self.admin('select orbita_push_private.wake_automatic_delivery();'), 'f')
        claim = 'select row_to_json(q) from public.orbita_driver_push_claim_v2(8) q;'
        passenger_event = json.loads(self.admin(claim))
        self.assertEqual(passenger_event['recipient_id'], base.B)
        self.assertEqual(passenger_event['kind'], 'passenger_trip')
        self.assertEqual(passenger_event['state'], 'accepted')
        self.assertEqual(self.admin(claim), '')
        self.rpc('advance', {'order_id': accepted['id'], 'status': 'to_pickup'}, uid=base.D)
        self.rpc('advance', {'order_id': accepted['id'], 'status': 'arrived'}, uid=base.D)
        arrived = json.loads(self.admin(claim))
        self.assertEqual(arrived['state'], 'arrived')
        self.assertEqual(self.admin("select public.orbita_driver_push_finish_v2(" +
                                    f"'{arrived['event_id']}','{arrived['lease_id']}'," +
                                    "'discarded','passenger_trip','" + passenger_token + "');"), 't')
        self.assertEqual(self.admin('select count(*) from orbita_push_private.passenger_devices;'), '0')
        self.assertEqual(self.admin('select count(*) from orbita_push_private.devices;'), '1')

    def test_map_budget_protects_active_trip_without_raising_absolute_limits(self):
        self.apply_file(phone.PROPOSALS / 'orbita_map_budget_v2.sql')
        rpc = 'public.orbita_map_budget_v2'
        tile = f"select {rpc}('{base.D}','tile',1);"
        route = f"select {rpc}('{base.D}','route',10,'[55,82.43,55.01,82.44]');"
        self.call(tile, actor=base.D, error='permission denied')
        self.admin("""
          insert into orbita_mobile_private.map_budget
          values('global',date_trunc('day',now() at time zone 'UTC') at time zone 'UTC',2200);
        """)
        self.assertEqual(self.admin(tile), 'f')
        self.assertEqual(self.admin(route), 'f')
        self.online()
        self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': base.PICKUP,
                            'destination': base.DESTINATION}, uid=base.B)
        accepted = self.respond(self.offer(base.D), driver=base.D)['order']
        self.assertEqual(self.admin(route), 'f', 'destination is reserved only after pickup')
        for status in ('to_pickup', 'arrived', 'riding'):
            self.rpc('advance', {'order_id': accepted['id'], 'status': status}, uid=base.D)
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(self.admin, [route] * 8))
        self.assertEqual(results.count('t'), 4)
        self.assertEqual(self.admin("select units from orbita_mobile_private.map_budget where bucket='global';"), '2240')
        self.admin("update orbita_mobile_private.map_budget set units=2491 where bucket='global';"
                   "delete from orbita_mobile_private.map_budget where bucket like 'trip:%';")
        self.assertEqual(self.admin(route), 'f')

    def test_station_catalog_is_atomic_and_ids_follow_the_selected_order(self):
        self.apply_file(phone.PROPOSALS / 'orbita_special_points.sql')
        self.assertEqual(self.admin('select orbita_mobile_private.special_point_catalog();'), '[]')
        one = {**base.PICKUP, 'address': 'Ж/Д станция Чик — со стороны Чика'}
        two = {**base.DESTINATION, 'address': 'Ж/Д станция Чик — со стороны Прокудского'}
        catalog = 'orbita_mobile_private.special_points'
        self.admin(f"insert into {catalog} values('chik_station_chik',{base.point_sql(one)},true);")
        self.assertEqual(self.admin('select orbita_mobile_private.special_point_catalog();'), '[]')
        self.admin(f"insert into {catalog} values('chik_station_prokudskoye',{base.point_sql(two)},false);")
        self.assertEqual(self.admin('select jsonb_array_length(orbita_mobile_private.special_point_catalog());'), '2')
        self.call('select public.orbita_special_points();', actor=base.B, role='anon', error='permission denied')
        self.online()
        created = self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': one, 'destination': two}, uid=base.B)
        self.assertEqual(created['order']['pickup'], one)
        self.assertEqual(created['order']['pickup_special_point_id'], 'chik_station_chik')
        offer = self.offer(base.D)
        accepted = self.respond(offer, driver=base.D)['order']
        self.assertEqual(accepted['destination'], two)
        self.assertEqual(accepted['destination_special_point_id'], 'chik_station_prokudskoye')
        admin = self.call('select orbita_admin_api.snapshot();')
        self.assertEqual(admin['active_orders'][0]['pickup_special_point_id'], 'chik_station_chik')
        self.assertEqual(len(admin['special_points']), 2)

    def test_autonomy_bundle_retains_an_existing_guest_order_after_recovery(self):
        order = self.call(self.guest_sql(uuid.uuid4()))
        candidates = ('orbita_shift_recovery.sql', 'orbita_push_automatic.sql', 'orbita_passenger_push.sql',
                      'orbita_map_budget_v2.sql', 'orbita_special_points.sql')
        self.admin('begin;\n' + '\n'.join((phone.PROPOSALS / name).read_text() for name in candidates) + '\ncommit;')
        self.online()
        self.assertEqual(self.respond(self.offer())['order']['id'], order['order_id'])
        self.assertEqual(self.admin('select public.orbita_driver_push_automatic_enabled();'), 'f')
        for rollback in ('orbita_autonomy_rollback_additions.sql', 'orbita_shift_recovery_rollback.sql'):
            self.apply_file(phone.PROPOSALS / rollback)
        self.assertEqual(self.rpc('driver_poll', uid=base.D)['order']['id'], order['order_id'])
        self.assertEqual(self.call('select orbita_admin_api.snapshot();')['active_orders'][0]['guest_phone'], GUEST)
        self.assertEqual(self.admin('select count(*) from public.orbita_orders;'), '1')

    def call(self, sql, actor=base.A, role='authenticated', error=None):
        result, rows = self.client_raw(sql, uid=actor, role=role)
        if error:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
            return None
        self.assertEqual(result.returncode, 0, result.stderr)
        return rows[-1]

    def guest_sql(self, request, number=GUEST, destination=base.DESTINATION):
        return (
            f"select orbita_admin_api.create_guest_order('{request}', '{number}', "
            f"{base.point_sql(base.PICKUP)}, {base.point_sql(destination)});"
        )

    def save_vehicle(self, expected, vehicle=VEHICLE, actor=base.A, error=None):
        return self.call(
            f"select orbita_admin_api.save_vehicle('{base.D}', {base.point_sql(expected)}, "
            f"{base.point_sql(vehicle)}, '{DRIVER}');", actor=actor, error=error,
        )

    def test_guest_enters_driver_queue_and_contact_is_limited_to_active_assignee(self):
        self.online()
        created = self.call(self.guest_sql(uuid.uuid4()))
        order_id = created['order_id']
        self.assertEqual(self.admin(f"select expires_at-created_at from public.orbita_orders where id='{order_id}';"),
                         '00:05:00')
        self.assertEqual(self.admin('select count(*) from auth.users;'), str(len(base.USERS)))
        self.assertIsNone(self.rpc('passenger_poll')['order'])
        snapshot = self.call('select orbita_admin_api.snapshot();')
        self.assertEqual(snapshot['active_orders'][0]['guest_phone'], GUEST)
        driver = self.rpc('driver_poll', uid=base.D)
        self.assertIsNone(driver['order']['passenger_id'])
        self.assertNotIn(GUEST, json.dumps(driver))
        peer_sql = f"select public.orbita_trip_peer('{order_id}');"
        self.call(peer_sql, actor=base.D, error='ORB_DISPATCH_NOT_FOUND')
        self.respond(driver['offer']['id'])
        self.assertEqual(self.call(peer_sql, actor=base.D)['phone'], GUEST)
        self.call(peer_sql, actor=base.N, error='ORB_DISPATCH_NOT_FOUND')
        self.call(peer_sql, actor=base.B, error='ORB_DISPATCH_NOT_FOUND')
        self.call('select * from orbita_admin_private.guest_contacts;', actor=base.D,
                  error='permission denied')
        for status in ('to_pickup', 'arrived', 'riding', 'completed'):
            self.rpc('advance', {'order_id': order_id, 'status': status}, uid=base.D)
        self.call(peer_sql, actor=base.D, error='ORB_DISPATCH_NOT_FOUND')
        self.assertNotIn(GUEST, json.dumps(self.call('select orbita_admin_api.snapshot();')))
        self.assertNotIn(GUEST, json.dumps(self.call('select orbita_admin_api.operations();')))

    def test_guest_retry_race_and_registered_order_contract(self):
        request = uuid.uuid4()
        statement = self.guest_sql(request)
        with ThreadPoolExecutor(max_workers=2) as pool:
            first, second = pool.map(self.call, (statement, statement))
        self.assertEqual(first, second)
        self.call(self.guest_sql(request, number=DRIVER), error='ORB_ORDER_IDEMPOTENCY_CONFLICT')
        self.call(self.guest_sql(uuid.uuid4()), error='ORB_ORDER_ACTIVE_EXISTS')
        self.call(self.guest_sql(uuid.uuid4(), number=DRIVER), actor=base.D, error='ORB_ADMIN_FORBIDDEN')
        self.call(self.guest_sql(uuid.uuid4(), number=DRIVER), role='anon', error='permission denied')
        self.call(self.guest_sql(uuid.uuid4(), number='79000000002'), error='ORB_ORDER_INVALID_REQUEST')
        registered = (f"select orbita_admin_api.create_phone_order('{base.B}', '%s', "
                      f"{base.point_sql(base.PICKUP)}, {base.point_sql(base.DESTINATION)});")
        self.call(registered % request, error='ORB_ORDER_IDEMPOTENCY_CONFLICT')
        second_id = self.call(registered % uuid.uuid4())['order_id']
        self.assertNotEqual(first['order_id'], second_id)
        self.assertEqual(self.rpc('passenger_poll')['order']['id'], second_id)
        self.assertEqual(self.admin('select count(*) from orbita_admin_private.operation_audit;'), '2')

    def test_vehicle_edits_compare_expected_and_driver_phone_requires_active_passenger(self):
        query = f"select orbita_admin_api.read_vehicle('{base.D}');"
        expected = self.call(query)
        self.assertEqual(expected, {'vehicle': None, 'phone': None})
        self.call(query, actor=base.B, error='ORB_ADMIN_FORBIDDEN')
        self.save_vehicle(expected, actor=base.D, error='ORB_ADMIN_FORBIDDEN')
        saved = self.save_vehicle(expected)
        self.assertEqual(saved, {'vehicle': VEHICLE, 'phone': DRIVER})
        self.assertEqual(self.save_vehicle(expected), saved)
        self.save_vehicle(expected, {**VEHICLE, 'color': 'Синий'}, error='ORB_ADMIN_VEHICLE_CHANGED')
        self.assertEqual(self.admin('select count(*) from orbita_admin_private.operation_audit;'), '1')
        self.assertNotIn(DRIVER, json.dumps(self.call('select orbita_admin_api.operations();')))
        self.online()
        order_id = self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': base.PICKUP,
                                       'destination': base.DESTINATION})['order']['id']
        peer_sql = f"select public.orbita_trip_peer('{order_id}');"
        self.call(peer_sql, actor=base.B, error='ORB_DISPATCH_NOT_FOUND')
        self.respond(self.offer())
        self.assertEqual(self.call(peer_sql, actor=base.B)['phone'], DRIVER)
        self.assertNotIn('phone', self.call(peer_sql, actor=base.D))
        self.call(peer_sql, actor=base.M, error='ORB_DISPATCH_NOT_FOUND')
        self.assertEqual(self.call('select orbita_admin_api.snapshot();')['active_orders'][0]['driver_phone'],
                         DRIVER)

    def test_tariff_zones_lock_price_and_charge_only_outside_road_distance(self):
        pickup = {'address': 'Откуда', 'latitude': 55, 'longitude': 82}
        destination = {'address': 'Куда', 'latitude': 55, 'longitude': 82.04}
        zones = [
            {'name': 'Первая', 'price_kopecks': 15000, 'south': 54.99, 'north': 55.01,
             'west': 81.99, 'east': 82.01},
            {'name': 'Вторая', 'price_kopecks': 20000, 'south': 54.99, 'north': 55.01,
             'west': 82.03, 'east': 82.05},
        ]
        make_tariffs = lambda revision, values, rate: (
            f"select orbita_admin_api.save_tariffs({revision},{base.point_sql(values)},{rate},'[]');"
        )
        self.call(make_tariffs(0, zones, 1000), actor=base.D, error='ORB_ADMIN_FORBIDDEN')
        self.call(make_tariffs(0, [zones[0], {**zones[1], 'west': 82}], 1000),
                  error='ORB_TARIFF_OVERLAP')
        self.assertEqual(self.call(make_tariffs(0, zones, 1000))['revision'], 1)
        self.assertEqual(self.call(make_tariffs(0, zones, 1000))['revision'], 1)
        self.call(make_tariffs(0, zones, 2000), error='ORB_TARIFF_CHANGED')

        guest_request = uuid.uuid4()
        guest = (
            f"select orbita_admin_api.create_guest_order('{guest_request}', '{GUEST}',"
            f"{base.point_sql(pickup)}, {base.point_sql(destination)});"
        )
        self.call(guest, error='ORB_FARE_ROUTE_REQUIRED')
        lines = base.point_sql([[[82, 55], [82.02, 55], [82.04, 55]]])
        def record(actor):
            return (
                f"select public.orbita_record_fare_route('{actor}', array[55,82,55,82.04],"
                f"{lines},4000);"
            )
        self.call(record(base.A), error='permission denied')
        self.admin(f"set role service_role;{record(base.B)}")
        self.call(guest, error='ORB_FARE_ROUTE_REQUIRED')
        registered = self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': pickup,
                                        'destination': destination})['order']
        self.assertEqual(registered['fare_kopecks'], 17000)

        self.admin(f"set role service_role;{record(base.A)}")
        self.call(make_tariffs(1, zones, 2000))
        self.call(guest, error='ORB_FARE_ROUTE_REQUIRED')
        self.admin(f"set role service_role;{record(base.A)}")
        created = self.call(guest)
        self.admin("update orbita_admin_private.fare_routes set expires_at=clock_timestamp();")
        self.assertEqual(created, self.call(guest))
        self.call(guest.replace(str(guest_request), str(uuid.uuid4())).replace(GUEST, DRIVER),
                  error='ORB_FARE_ROUTE_REQUIRED')
        snapshot = self.call('select orbita_admin_api.snapshot();')
        self.assertEqual({order['id']: order['fare_kopecks'] for order in snapshot['active_orders']},
                         {registered['id']: 17000, created['order_id']: 19000})
        self.assertEqual(snapshot['tariffs']['revision'], 2)

    def test_zone_price_without_kilometer_rate_applies_only_inside_one_zone(self):
        zone = {'name': 'Чик', 'price_kopecks': 13000, 'south': 54.9, 'north': 55.1,
                'west': 82.4, 'east': 82.5}
        unpriced = self.call(self.guest_sql(uuid.uuid4(), number=DRIVER))['order_id']
        self.call(f"select orbita_admin_api.save_tariffs(0,{base.point_sql([zone])},null,'[]');")
        within = self.call(self.guest_sql(uuid.uuid4()))['order_id']
        outside = self.call(self.guest_sql(uuid.uuid4(), number='+79000000003',
                                          destination={**base.DESTINATION, 'longitude': 82.6}))['order_id']
        snapshot = self.call('select orbita_admin_api.snapshot();')
        fares = {order['id']: order['fare_kopecks'] for order in snapshot['active_orders']}
        self.assertEqual(fares, {unpriced: None, within: 13000, outside: None})
        self.call('select * from orbita_admin_private.tariffs;', actor=base.D, error='permission denied')

    def test_fixed_direction_precedes_route_and_preserves_existing_order_price(self):
        pickup = {'address': 'Чик, Учебная', 'latitude': 55, 'longitude': 82}
        destination = {'address': 'Прокудское, Учебная', 'latitude': 55, 'longitude': 82.04}
        zones = [
            {'name': 'Чик', 'price_kopecks': 15000, 'south': 54.99, 'north': 55.01,
             'west': 81.99, 'east': 82.01},
            {'name': 'Прокудское', 'price_kopecks': 20000, 'south': 54.99, 'north': 55.01,
             'west': 82.03, 'east': 82.05},
        ]
        direction = {'pickup_zone': 'Чик', 'destination_zone': 'Прокудское',
                     'price_kopecks': 31000}
        reverse = {'pickup_zone': 'Прокудское', 'destination_zone': 'Чик',
                   'price_kopecks': 32000}

        def save(revision, directions, error=None):
            return self.call(
                f"select orbita_admin_api.save_tariffs({revision},{base.point_sql(zones)},1000,"
                f"{base.point_sql(directions)});", error=error,
            )

        save(0, [direction, direction], error='ORB_TARIFF_DIRECTION_INVALID')
        save(0, [{**direction, 'destination_zone': 'Чик'}], error='ORB_TARIFF_DIRECTION_INVALID')
        save(0, [{**direction, 'destination_zone': 'Другая зона'}], error='ORB_TARIFF_DIRECTION_INVALID')
        save(0, [{**direction, 'price_kopecks': 10.5}], error='ORB_TARIFF_DIRECTION_INVALID')
        self.assertEqual(save(0, [direction])['revision'], 1)

        request = uuid.uuid4()
        def guest(identifier, number, origin, target):
            return (
                f"select orbita_admin_api.create_guest_order('{identifier}', '{number}',"
                f"{base.point_sql(origin)}, {base.point_sql(target)});"
            )
        original = guest(request, GUEST, pickup, destination)
        first = self.call(original)
        mobile = self.rpc('create', {'request_id': str(uuid.uuid4()), 'pickup': pickup,
                                     'destination': destination})['order']
        self.assertEqual(mobile['fare_kopecks'], 31000)
        backward = guest(uuid.uuid4(), DRIVER, destination, pickup)
        self.call(backward, error='ORB_FARE_ROUTE_REQUIRED')
        self.assertEqual(save(1, [reverse, direction])['revision'], 2)
        self.assertEqual(save(1, [direction, reverse])['revision'], 2)
        second = self.call(backward)
        save(1, [direction], error='ORB_TARIFF_CHANGED')
        self.assertEqual(save(2, [])['directions'], [])
        self.assertEqual(self.call(original), first)
        self.call(guest(uuid.uuid4(), '+79000000003', pickup, destination),
                  error='ORB_FARE_ROUTE_REQUIRED')
        snapshot = self.call('select orbita_admin_api.snapshot();')
        fares = {order['id']: order['fare_kopecks'] for order in snapshot['active_orders']}
        self.assertEqual(fares, {first['order_id']: 31000, second['order_id']: 32000, mobile['id']: 31000})
