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

create table orbita_admin_private.flat_fare (
  singleton boolean primary key default true check (singleton),
  amount_kopecks integer not null check (amount_kopecks > 0)
);

alter table orbita_admin_private.guest_contacts enable row level security;
alter table orbita_admin_private.driver_contacts enable row level security;
alter table orbita_admin_private.flat_fare enable row level security;
revoke all on orbita_admin_private.guest_contacts, orbita_admin_private.driver_contacts,
  orbita_admin_private.flat_fare from public, anon, authenticated, service_role;

create function orbita_admin_private.capture_fare() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  select amount_kopecks into new.fare_kopecks from orbita_admin_private.flat_fare
  where singleton;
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
  or (action in ('phone_order', 'guest_phone_order', 'vehicle_updated') and details = '{}'::jsonb)
);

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
  return jsonb_set(v_snapshot, '{active_orders}', v_active) || '{"admin_mvp_enabled":true}'::jsonb;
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
