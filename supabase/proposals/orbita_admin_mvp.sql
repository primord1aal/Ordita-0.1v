-- Candidate after Trips and Services. Apply in one authorized transaction.
do $$
begin
  if current_user <> 'postgres'
    or to_regprocedure('orbita_admin_api.create_phone_order(uuid,uuid,jsonb,jsonb)') is null
    or to_regprocedure('orbita_trip_people_private.edit_vehicle(uuid,jsonb)') is null then
    raise exception 'ORB_ADMIN_MVP_PREFLIGHT';
  end if;
end;
$$;

-- Existing orders retain their account owner. A guest has no profile or session.
-- Keep contact data outside orbita_orders, which is serialized in dispatch replies.
alter table public.orbita_orders
  alter column passenger_id drop not null,
  add column fare_kopecks integer check (fare_kopecks > 0);

create table orbita_admin_private.guest_contacts (
  order_id uuid primary key references public.orbita_orders(id) on delete cascade,
  phone text not null check (phone ~ '^[+]7[0-9]{10}$')
);
create index guest_contacts_phone on orbita_admin_private.guest_contacts (phone);

create table orbita_admin_private.driver_contacts (
  driver_id uuid primary key references public.orbita_profiles(user_id) on delete cascade,
  phone text not null check (phone ~ '^[+]7[0-9]{10}$')
);

-- Single settings row gives each order a consistent tariff revision.
create table orbita_admin_private.tariffs (
  singleton boolean primary key default true check (singleton),
  revision integer not null default 0,
  zones jsonb not null default '[]',
  directions jsonb not null default '[]',
  outside_kopecks_per_km integer check (outside_kopecks_per_km between 1 and 1000000)
);
insert into orbita_admin_private.tariffs default values;

-- Only the routing gateway can record a fresh, provider-measured route.
create table orbita_admin_private.fare_routes (
  actor uuid not null,
  waypoints numeric[] not null check (cardinality(waypoints) = 4),
  revision integer not null,
  outside_meters numeric not null check (outside_meters between 0 and 500000),
  expires_at timestamptz not null,
  primary key (actor, waypoints)
);
create index fare_routes_expiry on orbita_admin_private.fare_routes (expires_at);

alter table orbita_admin_private.guest_contacts enable row level security;
alter table orbita_admin_private.driver_contacts enable row level security;
alter table orbita_admin_private.tariffs enable row level security;
alter table orbita_admin_private.fare_routes enable row level security;
revoke all on orbita_admin_private.guest_contacts, orbita_admin_private.driver_contacts,
  orbita_admin_private.tariffs, orbita_admin_private.fare_routes from public, anon, authenticated, service_role;

create function public.orbita_record_fare_route(p_actor uuid, p_waypoints numeric[], p_lines jsonb, p_meters numeric)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_tariffs orbita_admin_private.tariffs;
  v_outside numeric;
begin
  delete from orbita_admin_private.fare_routes where expires_at <= statement_timestamp();
  select * into strict v_tariffs from orbita_admin_private.tariffs;
  if v_tariffs.outside_kopecks_per_km is null or p_meters not between 0.01 and 500000 then
    return;
  end if;
  v_outside := orbita_admin_private.outside_meters(p_lines, p_meters, v_tariffs.zones);
  if v_outside is null then
    return;
  end if;
  insert into orbita_admin_private.fare_routes values (
    p_actor, p_waypoints, v_tariffs.revision, v_outside, statement_timestamp() + interval '15 minutes'
  ) on conflict (actor, waypoints) do update
  set revision = excluded.revision, outside_meters = excluded.outside_meters, expires_at = excluded.expires_at
  where fare_routes.revision <= excluded.revision;
end;
$$;

revoke all on function public.orbita_record_fare_route(uuid,numeric[],jsonb,numeric)
  from public, anon, authenticated, service_role;
grant execute on function public.orbita_record_fare_route(uuid,numeric[],jsonb,numeric) to service_role;

-- Fraction of a road segment outside the union of configured rectangles.
create function orbita_admin_private.outside_fraction(
  p_x numeric, p_y numeric, p_dx numeric, p_dy numeric, p_zones jsonb
) returns numeric language sql immutable set search_path = '' as $$
  with bounds as (
    select greatest(0,
             least((z.west-p_x)/nullif(p_dx,0), (z.east-p_x)/nullif(p_dx,0)),
             least((z.south-p_y)/nullif(p_dy,0), (z.north-p_y)/nullif(p_dy,0))) as lo,
           least(1,
             greatest((z.west-p_x)/nullif(p_dx,0), (z.east-p_x)/nullif(p_dx,0)),
             greatest((z.south-p_y)/nullif(p_dy,0), (z.north-p_y)/nullif(p_dy,0))) as hi
    from jsonb_to_recordset(p_zones) as z(west numeric, east numeric, south numeric, north numeric)
    where (p_dx <> 0 or p_x between z.west and z.east)
      and (p_dy <> 0 or p_y between z.south and z.north)
  )
  select 1 - coalesce(sum(upper(part) - lower(part)), 0)
  from unnest((select range_agg(numrange(lo, hi)) from bounds where lo < hi)) as parts(part)
$$;

create function orbita_admin_private.outside_meters(p_lines jsonb, p_meters numeric, p_zones jsonb)
returns numeric language sql immutable set search_path = '' as $$
  with segments as (
    select (p.value->>0)::numeric x, (p.value->>1)::numeric y,
           (p.next_point->>0)::numeric - (p.value->>0)::numeric dx,
           (p.next_point->>1)::numeric - (p.value->>1)::numeric dy
    from jsonb_array_elements(p_lines) as lines(line)
    cross join lateral (
      select value, lead(value) over (order by ordinal) as next_point
      from jsonb_array_elements(lines.line) with ordinality as points(value, ordinal)
    ) as p
    where p.next_point is not null
  ), weighted as (
    select *, sqrt(power(dx * cos(radians((y + dy/2)::double precision)), 2) + power(dy, 2)) as weight
    from segments
  )
  select p_meters * (sum(weight * orbita_admin_private.outside_fraction(x,y,dx,dy,p_zones))
                    / nullif(sum(weight), 0))::numeric
  from weighted
$$;

create function orbita_admin_private.tariff_zone(p_zones jsonb, p_point numeric[])
returns jsonb language sql immutable set search_path = '' as $$
  select zone from jsonb_array_elements(p_zones) as zones(zone)
  where p_point[1] between (zone->>'south')::numeric and (zone->>'north')::numeric
    and p_point[2] between (zone->>'west')::numeric and (zone->>'east')::numeric
$$;

create function orbita_admin_private.capture_fare() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_settings orbita_admin_private.tariffs;
  v_route orbita_admin_private.fare_routes;
  v_pickup numeric[];
  v_destination numeric[];
  v_pickup_zone jsonb;
  v_destination_zone jsonb;
  v_base integer;
begin
  select * into strict v_settings from orbita_admin_private.tariffs;
  new.fare_kopecks := null;
  if v_settings.zones = '[]' and v_settings.outside_kopecks_per_km is null then
    return new;
  end if;
  v_pickup := array[(new.pickup->>'latitude')::numeric, (new.pickup->>'longitude')::numeric];
  v_destination := array[(new.destination->>'latitude')::numeric, (new.destination->>'longitude')::numeric];
  v_pickup_zone := orbita_admin_private.tariff_zone(v_settings.zones, v_pickup);
  v_destination_zone := orbita_admin_private.tariff_zone(v_settings.zones, v_destination);
  select d.price_kopecks into new.fare_kopecks
  from jsonb_to_recordset(v_settings.directions)
    as d(pickup_zone text, destination_zone text, price_kopecks integer)
  where d.pickup_zone = v_pickup_zone->>'name' and d.destination_zone = v_destination_zone->>'name';
  if found then
    return new;
  end if;

  v_base := (coalesce(v_pickup_zone, v_destination_zone)->>'price_kopecks')::integer;
  if v_settings.outside_kopecks_per_km is not null then
    select * into v_route from orbita_admin_private.fare_routes
    where actor = auth.uid() and waypoints = v_pickup || v_destination
      and revision = v_settings.revision and expires_at > clock_timestamp();
    if not found then
      raise exception using errcode = '22023', message = 'ORB_FARE_ROUTE_REQUIRED';
    end if;
    new.fare_kopecks := nullif(round(coalesce(v_base,0) +
      v_route.outside_meters * v_settings.outside_kopecks_per_km / 1000),0);
  elsif v_pickup_zone->>'name' = v_destination_zone->>'name' then
    new.fare_kopecks := v_base;
  end if;
  return new;
end;
$$;

create trigger orbita_capture_fare before insert on public.orbita_orders
for each row execute function orbita_admin_private.capture_fare();

create function orbita_admin_private.admin_actor() returns uuid
language plpgsql volatile security invoker set search_path = '' as $$
declare
  v_actor uuid := orbita_mobile_private.order_session_uid();
begin
  if not orbita_mobile_private.dispatch_allowed(v_actor, 'admin') then
    raise exception using errcode = '42501', message = 'ORB_ADMIN_FORBIDDEN';
  end if;
  return v_actor;
end;
$$;

create function orbita_admin_private.create_guest_order(
  p_request_id uuid, p_phone text, p_pickup jsonb, p_destination jsonb
) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_actor uuid;
  v_audit orbita_admin_private.operation_audit;
  v_order public.orbita_orders;
  v_pickup jsonb;
  v_destination jsonb;
  v_now timestamptz;
begin
  perform orbita_mobile_private.lock_access();
  v_actor := orbita_admin_private.admin_actor();
  if p_request_id is null or p_phone is null or p_phone !~ '^[+]7[0-9]{10}$' then
    raise exception using errcode = '22023', message = 'ORB_ORDER_INVALID_REQUEST';
  end if;
  v_pickup := orbita_mobile_private.order_point(p_pickup);
  v_destination := orbita_mobile_private.order_point(p_destination);
  if v_pickup->'latitude' = v_destination->'latitude'
    and v_pickup->'longitude' = v_destination->'longitude' then
    raise exception using errcode = '22023', message = 'ORB_ORDER_INVALID_REQUEST';
  end if;

  select * into v_audit from orbita_admin_private.operation_audit
  where actor_id = v_actor and request_id = p_request_id;
  if found then
    if v_audit.action <> 'guest_phone_order' then
      raise exception using errcode = '23505', message = 'ORB_ORDER_IDEMPOTENCY_CONFLICT';
    end if;
    select o.* into v_order from public.orbita_orders o
    join orbita_admin_private.guest_contacts g on g.order_id = o.id
    where o.id = v_audit.target_id and g.phone = p_phone
      and o.pickup = v_pickup and o.destination = v_destination;
    if not found then
      raise exception using errcode = '23505', message = 'ORB_ORDER_IDEMPOTENCY_CONFLICT';
    end if;
  else
    perform orbita_mobile_private.dispatch_tick();
    if exists (
      select 1 from orbita_admin_private.guest_contacts g
      join public.orbita_orders o on o.id = g.order_id
      where g.phone = p_phone and o.status not in ('completed', 'cancelled')
    ) then
      raise exception using errcode = '23505', message = 'ORB_ORDER_ACTIVE_EXISTS';
    end if;

    v_now := clock_timestamp();
    insert into public.orbita_orders (passenger_id, request_id, pickup, destination, created_at, expires_at)
    values (null, gen_random_uuid(), v_pickup, v_destination, v_now, v_now + interval '5 minutes')
    returning * into v_order;
    insert into orbita_admin_private.guest_contacts (order_id, phone) values (v_order.id, p_phone);
    insert into orbita_admin_private.operation_audit (actor_id, request_id, action, target_id)
    values (v_actor, p_request_id, 'guest_phone_order', v_order.id);
    perform orbita_mobile_private.dispatch_tick();
  end if;
  return jsonb_build_object('order_id', v_order.id, 'status', v_order.status, 'expires_at', v_order.expires_at);
end;
$$;

create function orbita_admin_api.create_guest_order(
  p_request_id uuid, p_phone text, p_pickup jsonb, p_destination jsonb
) returns jsonb
language sql volatile security invoker set search_path = '' as $$
  select orbita_admin_private.create_guest_order(p_request_id, p_phone, p_pickup, p_destination)
$$;

-- Return the current record for editing. The browser sends back this version
-- so that one dispatcher cannot silently overwrite another dispatcher's changes.
create function orbita_admin_private.read_vehicle(p_driver uuid) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
begin
  perform orbita_admin_private.admin_actor();
  if not exists (
    select 1 from public.orbita_user_roles where user_id = p_driver and role = 'driver'
  ) then
    raise exception using errcode = '22023', message = 'ORB_ADMIN_DRIVER_NOT_FOUND';
  end if;
  return jsonb_build_object(
    'vehicle', orbita_trip_people_private.vehicle(p_driver),
    'phone', (select phone from orbita_admin_private.driver_contacts where driver_id = p_driver)
  );
end;
$$;

alter table orbita_admin_private.operation_audit drop constraint operation_audit_check;
alter table orbita_admin_private.operation_audit add constraint operation_audit_check check (
  (action = 'driver_restriction' and details in ('{"restricted":true}'::jsonb, '{"restricted":false}'::jsonb))
  or (action in ('phone_order', 'guest_phone_order', 'vehicle_updated', 'tariffs_updated') and details = '{}'::jsonb)
);

create function orbita_admin_private.save_tariffs(
  p_revision integer, p_zones jsonb, p_outside_kopecks_per_km integer, p_directions jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_actor uuid;
  v_current orbita_admin_private.tariffs;
  v_zones jsonb;
  v_directions jsonb;
begin
  perform orbita_mobile_private.lock_access();
  v_actor := orbita_admin_private.admin_actor();
  if jsonb_typeof(p_zones) is distinct from 'array'
     or jsonb_typeof(p_directions) is distinct from 'array' then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_INVALID';
  end if;
  if jsonb_array_length(p_zones) > 20 or jsonb_array_length(p_directions) > 380 then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_INVALID';
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_zones) as item(z)
    where jsonb_typeof(z->'name') is distinct from 'string'
       or jsonb_typeof(z->'price_kopecks') is distinct from 'number'
       or jsonb_typeof(z->'south') is distinct from 'number'
       or jsonb_typeof(z->'north') is distinct from 'number'
       or jsonb_typeof(z->'west') is distinct from 'number'
       or jsonb_typeof(z->'east') is distinct from 'number'
  ) then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_INVALID';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_zones) as z(
      name text, price_kopecks numeric, south numeric, north numeric, west numeric, east numeric
    )
    where char_length(btrim(z.name)) not between 1 and 80
       or z.price_kopecks not between 1 and 10000000
       or z.price_kopecks <> trunc(z.price_kopecks)
       or z.south < -90 or z.north > 90 or z.south >= z.north
       or z.west < -180 or z.east > 180 or z.west >= z.east
  ) or (p_outside_kopecks_per_km is not null and p_outside_kopecks_per_km not between 1 and 1000000) then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_INVALID';
  end if;
  if exists (
    with zones as (
      select i, lower(btrim(z->>'name')) as name,
             numrange((z->>'south')::numeric, (z->>'north')::numeric, '[]') as lat,
             numrange((z->>'west')::numeric, (z->>'east')::numeric, '[]') as lon
      from jsonb_array_elements(p_zones) with ordinality as entries(z,i)
    )
    select 1 from zones a join zones b on a.i < b.i
    where a.name = b.name or (a.lat && b.lat and a.lon && b.lon)
  ) then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_OVERLAP';
  end if;

  select coalesce(jsonb_agg(jsonb_set(to_jsonb(z), '{name}', to_jsonb(btrim(z.name)))
    order by lower(btrim(z.name))), '[]') into v_zones
  from jsonb_to_recordset(p_zones) as z(
    name text, price_kopecks integer, south numeric, north numeric, west numeric, east numeric
  );
  if exists (
    select 1 from jsonb_array_elements(p_directions) as item(d)
    where jsonb_typeof(d->'pickup_zone') is distinct from 'string'
       or jsonb_typeof(d->'destination_zone') is distinct from 'string'
       or jsonb_typeof(d->'price_kopecks') is distinct from 'number'
  ) then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_DIRECTION_INVALID';
  end if;
  if exists (
    with names as (select zone->>'name' as name from jsonb_array_elements(v_zones) as zones(zone))
    select 1 from jsonb_to_recordset(p_directions) as d(
      pickup_zone text, destination_zone text, price_kopecks numeric
    )
    where d.pickup_zone = d.destination_zone
       or not exists (select 1 from names where name = d.pickup_zone)
       or not exists (select 1 from names where name = d.destination_zone)
       or d.price_kopecks not between 1 and 10000000
       or d.price_kopecks <> trunc(d.price_kopecks)
  ) or exists (
    select 1 from jsonb_array_elements(p_directions) as item(d)
    group by d->>'pickup_zone', d->>'destination_zone' having count(*) > 1
  ) then
    raise exception using errcode = '22023', message = 'ORB_TARIFF_DIRECTION_INVALID';
  end if;
  select coalesce(jsonb_agg(to_jsonb(d) order by d.pickup_zone, d.destination_zone), '[]')
  into v_directions from jsonb_to_recordset(p_directions) as d(
    pickup_zone text, destination_zone text, price_kopecks integer
  );

  select * into strict v_current from orbita_admin_private.tariffs;
  if v_current.zones = v_zones and v_current.directions = v_directions
     and v_current.outside_kopecks_per_km is not distinct from p_outside_kopecks_per_km then
    return to_jsonb(v_current) - 'singleton';
  end if;
  if v_current.revision is distinct from p_revision then
    raise exception using errcode = '23505', message = 'ORB_TARIFF_CHANGED';
  end if;
  update orbita_admin_private.tariffs
    set revision = revision + 1, zones = v_zones, directions = v_directions,
        outside_kopecks_per_km = p_outside_kopecks_per_km
    returning * into v_current;
  insert into orbita_admin_private.operation_audit (actor_id, request_id, action, target_id)
  values (v_actor, gen_random_uuid(), 'tariffs_updated', v_actor);
  return to_jsonb(v_current) - 'singleton';
end;
$$;

create function orbita_admin_api.save_tariffs(
  p_revision integer, p_zones jsonb, p_outside_kopecks_per_km integer, p_directions jsonb
)
returns jsonb language sql security invoker set search_path = '' as $$
  select orbita_admin_private.save_tariffs(p_revision, p_zones, p_outside_kopecks_per_km, p_directions)
$$;

create function orbita_admin_private.save_vehicle(
  p_driver uuid, p_expected jsonb, p_vehicle jsonb, p_phone text
) returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_actor uuid;
  v_current jsonb;
  v_next jsonb;
begin
  perform orbita_mobile_private.lock_access();
  v_actor := orbita_admin_private.admin_actor();
  if p_phone is not null and p_phone !~ '^[+]7[0-9]{10}$' then
    raise exception using errcode = '22023', message = 'ORB_ADMIN_INVALID_PHONE';
  end if;
  v_current := orbita_admin_private.read_vehicle(p_driver);
  v_next := jsonb_build_object('vehicle', p_vehicle, 'phone', p_phone);
  if v_current = v_next then
    return v_current;
  end if;
  if p_expected is distinct from v_current then
    raise exception using errcode = '23505', message = 'ORB_ADMIN_VEHICLE_CHANGED';
  end if;
  perform orbita_trip_people_private.edit_vehicle(p_driver, p_vehicle);
  if p_phone is null then
    delete from orbita_admin_private.driver_contacts where driver_id = p_driver;
  else
    insert into orbita_admin_private.driver_contacts (driver_id, phone) values (p_driver, p_phone)
    on conflict (driver_id) do update set phone = excluded.phone;
  end if;
  insert into orbita_admin_private.operation_audit (actor_id, request_id, action, target_id)
  values (v_actor, gen_random_uuid(), 'vehicle_updated', p_driver);
  return orbita_admin_private.read_vehicle(p_driver);
end;
$$;

create function orbita_admin_api.read_vehicle(p_driver uuid) returns jsonb
language sql volatile security invoker set search_path = '' as $$
  select orbita_admin_private.read_vehicle(p_driver)
$$;

create function orbita_admin_api.save_vehicle(
  p_driver uuid, p_expected jsonb, p_vehicle jsonb, p_phone text
) returns jsonb
language sql volatile security invoker set search_path = '' as $$
  select orbita_admin_private.save_vehicle(p_driver, p_expected, p_vehicle, p_phone)
$$;

-- Enrich only the bounded admin snapshot. Keep contacts out of the audit/history.
create function orbita_admin_private.mvp_snapshot() returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_snapshot jsonb := orbita_admin_private.snapshot();
  v_active jsonb;
begin
  select coalesce(jsonb_agg(a.entry || jsonb_build_object(
    'fare_kopecks', o.fare_kopecks, 'guest_phone', g.phone, 'driver_phone', d.phone
  ) order by a.position), '[]'::jsonb)
  into v_active
  from jsonb_array_elements(v_snapshot->'active_orders') with ordinality a(entry, position)
  join public.orbita_orders o on o.id = (a.entry->>'id')::uuid
  left join orbita_admin_private.guest_contacts g on g.order_id = o.id
  left join orbita_admin_private.driver_contacts d on d.driver_id = o.driver_id
    and orbita_mobile_private.dispatch_allowed(o.driver_id, 'driver')
  where o.status not in ('completed', 'cancelled');
  return jsonb_set(v_snapshot, '{active_orders}', v_active) || jsonb_build_object('admin_mvp_enabled', true, 'tariffs',
    (select to_jsonb(t) - 'singleton' from orbita_admin_private.tariffs t));
end;
$$;

create or replace function orbita_admin_api.snapshot() returns jsonb
language sql volatile security invoker set search_path = '' as $$
  select orbita_admin_private.mvp_snapshot()
$$;

-- Only participants of a current accepted trip receive a callable number.
create or replace function orbita_trip_people_private.details(p_order uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_actor uuid := orbita_mobile_private.order_session_uid();
  v_order public.orbita_orders;
  v_is_passenger boolean;
  v_peer uuid;
  v_peer_name text;
  v_phone text;
begin
  select * into v_order from public.orbita_orders
  where id = p_order and driver_id is not null
    and status in ('accepted', 'to_pickup', 'arrived', 'riding')
    and (passenger_id = v_actor or driver_id = v_actor);
  if not found then
    raise exception using errcode = '42501', message = 'ORB_DISPATCH_NOT_FOUND';
  end if;
  v_is_passenger := v_order.passenger_id is not null and v_order.passenger_id = v_actor;
  v_peer := case when v_is_passenger then v_order.driver_id else v_order.passenger_id end;
  if not orbita_mobile_private.dispatch_allowed(v_actor, case when v_is_passenger then 'passenger' else 'driver' end)
    or (v_peer is not null and not orbita_mobile_private.dispatch_allowed(
      v_peer, case when v_is_passenger then 'driver' else 'passenger' end
    )) then
    raise exception using errcode = '42501', message = 'ORB_DISPATCH_NOT_FOUND';
  end if;
  select nullif(btrim(display_name), '') into v_peer_name
  from public.orbita_profiles where user_id = v_peer;
  if v_is_passenger then
    select phone into v_phone from orbita_admin_private.driver_contacts where driver_id = v_peer;
  elsif v_peer is null then
    v_peer_name := 'Пассажир по телефону';
    select phone into v_phone from orbita_admin_private.guest_contacts where order_id = p_order;
  end if;
  return jsonb_build_object('order_id', p_order, 'display_name', v_peer_name,
    'vehicle', case when v_is_passenger then orbita_trip_people_private.vehicle(v_peer) else null end)
    || case when v_phone is null then '{}'::jsonb else jsonb_build_object('phone', v_phone) end;
end;
$$;

revoke all on function orbita_admin_private.capture_fare(), orbita_admin_private.admin_actor(),
  orbita_admin_private.create_guest_order(uuid,text,jsonb,jsonb),
  orbita_admin_private.read_vehicle(uuid), orbita_admin_private.save_vehicle(uuid,jsonb,jsonb,text),
  orbita_admin_private.mvp_snapshot(), orbita_admin_api.create_guest_order(uuid,text,jsonb,jsonb),
  orbita_admin_api.read_vehicle(uuid), orbita_admin_api.save_vehicle(uuid,jsonb,jsonb,text)
from public, anon, authenticated, service_role;

grant execute on function orbita_admin_private.create_guest_order(uuid,text,jsonb,jsonb),
  orbita_admin_private.read_vehicle(uuid), orbita_admin_private.save_vehicle(uuid,jsonb,jsonb,text),
  orbita_admin_private.mvp_snapshot(), orbita_admin_api.create_guest_order(uuid,text,jsonb,jsonb),
  orbita_admin_api.read_vehicle(uuid), orbita_admin_api.save_vehicle(uuid,jsonb,jsonb,text)
to authenticated;

revoke all on function orbita_admin_private.outside_fraction(numeric,numeric,numeric,numeric,jsonb),
  orbita_admin_private.outside_meters(jsonb,numeric,jsonb),
  orbita_admin_private.tariff_zone(jsonb,numeric[]),
  orbita_admin_private.save_tariffs(integer,jsonb,integer,jsonb), orbita_admin_api.save_tariffs(integer,jsonb,integer,jsonb)
from public, anon, authenticated, service_role;
grant execute on function orbita_admin_private.save_tariffs(integer,jsonb,integer,jsonb),
  orbita_admin_api.save_tariffs(integer,jsonb,integer,jsonb) to authenticated;
