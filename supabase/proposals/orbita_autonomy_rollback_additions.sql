-- Rehearse after all autonomy candidates. Revert Edge from the baseline tag
-- before disabling the new dispatch hooks. Retain all orders and new rows.
update orbita_push_private.automatic_delivery set enabled=false where singleton;
alter table orbita_mobile_private.driver_offer_push disable trigger wake_automatic_offer_delivery;
alter table public.orbita_orders disable trigger enqueue_passenger_status;
alter table public.orbita_orders disable trigger capture_order_special_points;

create or replace function orbita_mobile_private.dispatch_snapshot(p_uid uuid,p_role text,p_outcome text) returns jsonb
language plpgsql volatile security definer set search_path='' as $$
declare v_order public.orbita_orders; v_offer orbita_mobile_private.dispatch_offers; v_online boolean:=false;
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
  return jsonb_build_object('contract_version',2,'server_time',clock_timestamp(),'user_id',p_uid,
    'role',p_role,'outcome',p_outcome,'online',coalesce(v_online,false),
    'order',case when v_order.id is null then null else to_jsonb(v_order) end,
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
