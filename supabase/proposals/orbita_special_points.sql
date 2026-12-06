-- The catalogue is empty until both road-access coordinates are verified.
-- Existing order point JSON keeps exactly its three original fields.
create table orbita_mobile_private.special_points (
  point_id text primary key check (point_id in ('chik_station_chik','chik_station_prokudskoye')),
  point jsonb not null check (point = orbita_mobile_private.order_point(point)),
  road_accessible boolean not null default true,
  check (point->>'address'=case point_id when 'chik_station_chik'
    then 'Ж/Д станция Чик — со стороны Чика' else 'Ж/Д станция Чик — со стороны Прокудского' end)
);
alter table orbita_mobile_private.special_points enable row level security;
revoke all on orbita_mobile_private.special_points from public, anon, authenticated, service_role;

create table orbita_mobile_private.order_special_points (
  order_id uuid primary key references public.orbita_orders(id) on delete cascade,
  pickup_id text references orbita_mobile_private.special_points(point_id),
  destination_id text references orbita_mobile_private.special_points(point_id),
  check (pickup_id is not null or destination_id is not null)
);
alter table orbita_mobile_private.order_special_points enable row level security;
revoke all on orbita_mobile_private.order_special_points from public, anon, authenticated, service_role;

create function orbita_mobile_private.special_point_catalog() returns jsonb
language sql stable security invoker set search_path='' as $catalog$
  select case when count(*)=2 then
    jsonb_agg(point || jsonb_build_object('point_id',point_id,'road_accessible',road_accessible)
      order by road_accessible desc,point_id)
    else '[]'::jsonb end
  from orbita_mobile_private.special_points
$catalog$;

create function public.orbita_special_points() returns jsonb
language plpgsql stable security definer set search_path='' as $public$
declare
  v_actor uuid := orbita_mobile_private.order_session_uid();
begin
  if not (orbita_mobile_private.dispatch_allowed(v_actor,'passenger')
       or orbita_mobile_private.dispatch_allowed(v_actor,'driver')
       or orbita_mobile_private.dispatch_allowed(v_actor,'admin')) then
    raise exception using errcode='42501',message='ORB_DISPATCH_FORBIDDEN';
  end if;
  return orbita_mobile_private.special_point_catalog();
end
$public$;

create function orbita_mobile_private.capture_order_special_points() returns trigger
language plpgsql security definer set search_path='' as $capture$
declare
  v_pickup text;
  v_destination text;
begin
  if (select count(*) from orbita_mobile_private.special_points) <> 2 then return new; end if;
  select point_id into v_pickup from orbita_mobile_private.special_points where point=new.pickup;
  select point_id into v_destination from orbita_mobile_private.special_points where point=new.destination;
  if v_pickup is not null or v_destination is not null then
    insert into orbita_mobile_private.order_special_points values(new.id,v_pickup,v_destination);
  end if;
  return new;
end
$capture$;
create trigger capture_order_special_points after insert on public.orbita_orders
for each row execute function orbita_mobile_private.capture_order_special_points();
revoke all on function public.orbita_special_points(), orbita_mobile_private.special_point_catalog(),
  orbita_mobile_private.capture_order_special_points() from public, anon, authenticated, service_role;
grant execute on function public.orbita_special_points() to authenticated;

create or replace function orbita_mobile_private.dispatch_snapshot(p_uid uuid,p_role text,p_outcome text) returns jsonb
language plpgsql volatile security definer set search_path='' as $$
declare v_order public.orbita_orders; v_offer orbita_mobile_private.dispatch_offers; v_online boolean:=false;
  v_special orbita_mobile_private.order_special_points;
begin
  if p_role='passenger' then
    select * into v_order from public.orbita_orders where passenger_id=p_uid
      order by (status not in ('cancelled','completed')) desc,created_at desc,id desc limit 1;
  else
    select online into v_online from orbita_mobile_private.dispatch_drivers where driver_id=p_uid;
    select * into v_offer from orbita_mobile_private.dispatch_offers where driver_id=p_uid and status='pending';
    select * into v_order from public.orbita_orders
      where driver_id=p_uid or id=v_offer.order_id
      order by (status not in ('cancelled','completed')) desc,created_at desc,id desc limit 1;
  end if;
  select * into v_special from orbita_mobile_private.order_special_points where order_id=v_order.id;
  return jsonb_build_object('contract_version',2,'server_time',clock_timestamp(),'user_id',p_uid,
    'role',p_role,'outcome',p_outcome,'online',coalesce(v_online,false),
    'order',case when v_order.id is null then null else to_jsonb(v_order) ||
      jsonb_strip_nulls(jsonb_build_object(
        'pickup_special_point_id',v_special.pickup_id,'destination_special_point_id',v_special.destination_id)) end,
    'offer',case when v_offer.id is null then null else jsonb_build_object(
      'id',v_offer.id,'order_id',v_offer.order_id,'expires_at',v_offer.expires_at) end);
end $$;

create or replace function orbita_admin_private.mvp_snapshot() returns jsonb
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_snapshot jsonb := orbita_admin_private.snapshot();
  v_active jsonb;
begin
  select coalesce(jsonb_agg(a.entry || jsonb_build_object(
    'fare_kopecks', o.fare_kopecks, 'guest_phone', g.phone, 'driver_phone', d.phone
   ) || jsonb_strip_nulls(jsonb_build_object(
    'pickup_special_point_id',s.pickup_id,'destination_special_point_id',s.destination_id
  )) order by a.position), '[]'::jsonb)
  into v_active
  from jsonb_array_elements(v_snapshot->'active_orders') with ordinality a(entry, position)
  join public.orbita_orders o on o.id = (a.entry->>'id')::uuid
  left join orbita_admin_private.guest_contacts g on g.order_id = o.id
  left join orbita_admin_private.driver_contacts d on d.driver_id = o.driver_id
    and orbita_mobile_private.dispatch_allowed(o.driver_id, 'driver')
  left join orbita_mobile_private.order_special_points s on s.order_id=o.id
  where o.status not in ('completed', 'cancelled');
  return jsonb_set(v_snapshot, '{active_orders}', v_active) || jsonb_build_object('admin_mvp_enabled', true,
    'special_points',orbita_mobile_private.special_point_catalog(), 'tariffs',
    (select to_jsonb(t) - 'singleton' from orbita_admin_private.tariffs t));
end;
$$;
