-- Candidate for protected preview. Preserves every public RPC and ACL.
-- Dispatch availability expires at 36 s. The open shift and its queue slot
-- can recover until 60 s without silently reopening a closed shift.
do $preflight$
begin
  if current_user <> 'postgres' or exists (
    select 1 from (values
    ('orbita_mobile_private.dispatch_tick()', 'e4db805038cd001bced1f0abfad662a9'),
    ('orbita_mobile_private.dispatch_scheduled_tick()', '1e0825510a762d73998a26b1be434d02'),
    ('orbita_push_private.driver_heartbeat()', 'ba1c339c95d20b09caf489995ba59356'),
    ('orbita_mobile_private.claim_driver_offer_push(integer)', 'bc069936a9e05a2241c0073da0fc5a4f'),
    ('orbita_admin_private.snapshot()', '620bcc6699a94352f9a1a5960e87f852'),
    ('orbita_admin_private.operations()', '50831971af47bf4cec95062109f1ddae')
    ) as expected(signature, digest)
    where md5(pg_get_functiondef(to_regprocedure(expected.signature))) is distinct from expected.digest
  ) then raise exception 'ORB_SHIFT_BASELINE_DRIFT'; end if;
end
$preflight$;

create or replace function orbita_mobile_private.dispatch_tick() returns void
language plpgsql volatile security definer set search_path='' as $$
declare v_now timestamptz:=clock_timestamp(); v_offer record; v_order record; v_driver uuid;
begin
  update public.orbita_orders set status='cancelled',cancellation_reason='search_timeout',
    cancelled_at=expires_at,version=2 where status='created' and expires_at<=v_now;
  -- Passenger cancellation/search expiry preserves the offered driver's place.
  update orbita_mobile_private.dispatch_offers f set status='cancelled'
    from public.orbita_orders o where f.order_id=o.id and f.status='pending' and o.status<>'created';
  update orbita_mobile_private.dispatch_drivers d set online=false
    where d.online and (d.heartbeat_at<=v_now-interval '60 seconds'
      or not orbita_mobile_private.dispatch_allowed(d.driver_id,'driver'));
  for v_offer in select f.* from orbita_mobile_private.dispatch_offers f
    join orbita_mobile_private.dispatch_drivers d using(driver_id)
    where f.status='pending' and (f.expires_at<=v_now or not d.online)
    order by f.created_at,f.id
  loop
    update orbita_mobile_private.dispatch_offers set status='expired' where id=v_offer.id;
    update orbita_mobile_private.dispatch_drivers set queue_position=nextval('orbita_mobile_private.dispatch_queue')
      where driver_id=v_offer.driver_id;
  end loop;
  for v_order in select o.* from public.orbita_orders o where o.status='created'
    and not exists(select 1 from orbita_mobile_private.dispatch_offers f where f.order_id=o.id and f.status='pending')
    order by o.created_at,o.id
  loop
    select d.driver_id into v_driver from orbita_mobile_private.dispatch_drivers d
      where d.online and d.heartbeat_at>v_now-interval '36 seconds'
        and orbita_mobile_private.dispatch_allowed(d.driver_id,'driver')
        and not exists(select 1 from public.orbita_orders o where o.driver_id=d.driver_id
          and o.status in ('accepted','to_pickup','arrived','riding'))
        and not exists(select 1 from orbita_mobile_private.dispatch_offers f
          where f.driver_id=d.driver_id and (f.status='pending' or f.order_id=v_order.id))
      order by d.queue_position,d.driver_id limit 1;
    if v_driver is not null then
      insert into orbita_mobile_private.dispatch_offers(order_id,driver_id,created_at,expires_at,status)
        values(v_order.id,v_driver,v_now,least(v_now+interval '25 seconds',v_order.expires_at),'pending');
    end if;
  end loop;
end $$;

create or replace function orbita_mobile_private.dispatch_scheduled_tick() returns boolean
language plpgsql volatile security invoker set search_path='' as $tick$
declare
  v_now timestamptz := clock_timestamp();
begin
  -- Readiness check for the fixed Dispatch migration. Actual transitions and
  -- queue ordering remain in dispatch_tick(), under the shared access mutex.
  if not (
    exists (
      select 1 from public.orbita_orders
      where status = 'created' and expires_at <= v_now
    ) or exists (
      select 1 from orbita_mobile_private.dispatch_drivers d
      where d.online and (d.heartbeat_at <= v_now - interval '60 seconds'
        or not orbita_mobile_private.dispatch_allowed(d.driver_id, 'driver'))
    ) or exists (
      select 1 from orbita_mobile_private.dispatch_offers f
      join public.orbita_orders o on o.id = f.order_id
      join orbita_mobile_private.dispatch_drivers d on d.driver_id = f.driver_id
      where f.status = 'pending'
        and (f.expires_at <= v_now or o.status <> 'created' or not d.online)
    ) or exists (
      select 1 from public.orbita_orders o
      where o.status = 'created' and not exists (
        select 1 from orbita_mobile_private.dispatch_offers f
        where f.order_id = o.id and f.status = 'pending'
      ) and exists (
        select 1 from orbita_mobile_private.dispatch_drivers d
        where d.online and d.heartbeat_at > v_now - interval '36 seconds'
          and orbita_mobile_private.dispatch_allowed(d.driver_id, 'driver')
          and not exists (
            select 1 from public.orbita_orders busy
            where busy.driver_id = d.driver_id
              and busy.status in ('accepted', 'to_pickup', 'arrived', 'riding')
          ) and not exists (
            select 1 from orbita_mobile_private.dispatch_offers f
            where f.driver_id = d.driver_id
              and (f.status = 'pending' or f.order_id = o.id)
          )
      )
    )
  ) then
    return false;
  end if;

  begin
    perform 1 from orbita_mobile_private.access_mutex where singleton for update nowait;
    -- Use the same revision update as the client RPC and operator access changes.
    perform orbita_mobile_private.lock_access();
    perform orbita_mobile_private.dispatch_tick();
    return true;
  exception when lock_not_available then
    -- Let the in-flight transaction finish; the next interval will check again.
    return false;
  end;
end
$tick$;

create or replace function orbita_push_private.driver_heartbeat()
returns boolean language plpgsql security definer set search_path = '' as $heartbeat$
declare
  v_uid uuid;
  v_now timestamptz;
begin
  perform orbita_mobile_private.lock_access();
  v_uid := orbita_mobile_private.order_session_uid();
  if not orbita_mobile_private.dispatch_allowed(v_uid, 'driver') then
    raise exception using errcode = '42501', message = 'ORB_PUSH_DRIVER_REQUIRED';
  end if;
  v_now := clock_timestamp();
  update orbita_mobile_private.dispatch_drivers set heartbeat_at = v_now
  where driver_id = v_uid and online and heartbeat_at > v_now - interval '60 seconds';
  if not found then return false; end if;
  -- A current bearer can keep its own device binding live after JWT rotation.
  update orbita_push_private.devices
    set valid_until = to_timestamp((auth.jwt()->>'exp')::double precision)
    where driver_id = v_uid and session_id = (auth.jwt()->>'session_id')::uuid
      and valid_until < to_timestamp((auth.jwt()->>'exp')::double precision);
  return true;
end
$heartbeat$;

create or replace function orbita_mobile_private.claim_driver_offer_push(p_limit integer)
returns table (event_id uuid, recipient_id uuid, lease_id uuid, expires_at timestamptz, token text)
language plpgsql security invoker set search_path = '' as $claim$
declare
  v_now timestamptz := clock_timestamp();
begin
  if p_limit is null or p_limit not between 1 and 20 then
    raise exception 'ORB_PUSH_BATCH_SIZE';
  end if;

  return query
  with picked as (
    select f.id, f.driver_id, f.expires_at, device.token
    from orbita_mobile_private.dispatch_offers f
    join orbita_mobile_private.driver_offer_push q on q.event_id = f.id
    join public.orbita_orders o on o.id = f.order_id
    join orbita_mobile_private.dispatch_drivers d on d.driver_id = f.driver_id
    join orbita_push_private.devices device on device.driver_id = f.driver_id
    join auth.sessions s on s.id = device.session_id and s.user_id = f.driver_id
    where f.status = 'pending' and f.expires_at > v_now
      and o.status = 'created' and o.expires_at > v_now
      and d.online and d.heartbeat_at > v_now - interval '36 seconds'
      and orbita_mobile_private.dispatch_allowed(f.driver_id, 'driver')
      and device.valid_until > v_now and (s.not_after is null or s.not_after > v_now)
      and q.outcome is null and q.attempts < 3 and q.available_at <= v_now
      and (q.lease_until is null or q.lease_until <= v_now)
    order by q.available_at, q.event_id
    limit p_limit
    for update of q skip locked
  )
  update orbita_mobile_private.driver_offer_push q
  set attempts = q.attempts + 1,
      lease_id = gen_random_uuid(),
      lease_until = least(v_now + interval '5 seconds', picked.expires_at)
  from picked where q.event_id = picked.id
  returning q.event_id, picked.driver_id, q.lease_id, picked.expires_at, picked.token;
end
$claim$;

create or replace function orbita_admin_private.snapshot() returns jsonb
language plpgsql volatile security definer set search_path='' as $snapshot$
declare
  payload jsonb;
begin
  -- Один снимок для проверки роли и чтения. Проверка сессии является
  -- серверной, а роли из JWT и параметры от клиента не используются.
  select case
    when orbita_mobile_private.dispatch_allowed(orbita_mobile_private.order_session_uid(), 'admin') then (
      with captured as materialized (
        select pg_catalog.clock_timestamp() as captured_at
      ), active as materialized (
        select o.id, o.status, o.created_at, o.expires_at, o.driver_id,
          pg_catalog.left(o.pickup->>'address', 120) as pickup_address,
          pg_catalog.left(o.destination->>'address', 120) as destination_address
        from public.orbita_orders o
        where o.status not in ('completed', 'cancelled')
        order by o.created_at, o.id
        limit 51
      ), history as materialized (
        select o.id, o.status, coalesce(o.completed_at, o.cancelled_at) as finished_at,
          o.cancellation_reason
        from public.orbita_orders o
        where o.status in ('completed', 'cancelled')
        order by finished_at desc, o.id desc
        limit 51
      ), queue as materialized (
        select d.driver_id, nullif(pg_catalog.btrim(p.display_name), '') as display_name,
          d.queue_position, coalesce(busy.id, offer.order_id) as order_id,
          case when busy.id is not null then 'busy'
               when offer.expires_at>c.captured_at then 'offered'
               when offer.id is not null then 'updating'
               else 'waiting' end as state,
          case when busy.id is null and offer.id is null then
            count(*) filter (where busy.id is null and offer.id is null)
              over (order by d.queue_position, d.driver_id rows unbounded preceding)
          end as queue_rank
        from orbita_mobile_private.dispatch_drivers d
        cross join captured c
        join public.orbita_profiles p on p.user_id=d.driver_id
        left join public.orbita_orders busy on busy.driver_id=d.driver_id
          and busy.status in ('accepted', 'to_pickup', 'arrived', 'riding')
        left join orbita_mobile_private.dispatch_offers offer on offer.driver_id=d.driver_id
          and offer.status='pending'
        where d.online and d.heartbeat_at>c.captured_at-interval '36 seconds'
          and orbita_mobile_private.dispatch_allowed(d.driver_id, 'driver')
        order by d.queue_position, d.driver_id
        limit 51
      )
      select pg_catalog.jsonb_build_object(
        'contract_version', 1,
        'captured_at', c.captured_at,
        'active_orders', coalesce((
          select pg_catalog.jsonb_agg(
            pg_catalog.to_jsonb(a) order by a.created_at, a.id)
          from (select * from active order by created_at, id limit 50) a
        ), '[]'::jsonb),
        'history', coalesce((
          select pg_catalog.jsonb_agg(
            pg_catalog.to_jsonb(h) order by h.finished_at desc, h.id desc)
          from (select * from history order by finished_at desc, id desc limit 50) h
        ), '[]'::jsonb),
        'queue', coalesce((
          select pg_catalog.jsonb_agg(
            pg_catalog.to_jsonb(q)-'queue_position' order by q.queue_position, q.driver_id)
          from (select * from queue order by queue_position, driver_id limit 50) q
        ), '[]'::jsonb),
        'truncated', pg_catalog.jsonb_build_object(
          'active_orders', (select count(*) from active)>50,
          'history', (select count(*) from history)>50,
          'queue', (select count(*) from queue)>50
        )
      ) from captured c
    )
  end into payload;

  if payload is null then
    raise exception using errcode='42501', message='ORB_ADMIN_FORBIDDEN';
  end if;
  return payload;
end
$snapshot$;

create or replace function orbita_admin_private.operations() returns jsonb
language plpgsql volatile security definer set search_path = '' as $operations$
declare
  v_result jsonb;
begin
  -- Check the session and role in the same snapshot as the bounded read.
  select case
    when orbita_mobile_private.dispatch_allowed(orbita_mobile_private.order_session_uid(), 'admin') then (
      with captured as materialized (
        select clock_timestamp() as captured_at
      ), drivers as materialized (
        select p.user_id as driver_id, nullif(btrim(p.display_name), '') as display_name,
          coalesce(d.online and d.heartbeat_at > c.captured_at - interval '36 seconds'
            and not a.is_blocked, false) as online,
          r.driver_id is not null as restricted,
          busy.id as active_order_id
        from public.orbita_user_roles roles
        join public.orbita_profiles p on p.user_id = roles.user_id
        join public.orbita_account_access a on a.user_id = p.user_id
        cross join captured c
        left join orbita_mobile_private.dispatch_drivers d on d.driver_id = p.user_id
        left join orbita_admin_private.driver_restrictions r on r.driver_id = p.user_id
        left join public.orbita_orders busy on busy.driver_id = p.user_id
          and busy.status in ('accepted', 'to_pickup', 'arrived', 'riding')
        where roles.role = 'driver'
        order by online desc, driver_id
        limit 51
      ), audit as materialized (
        select actor_id, request_id, action, target_id, created_at, details
        from orbita_admin_private.operation_audit
        order by created_at desc, actor_id, request_id
        limit 51
      )
      select jsonb_build_object(
        'contract_version', 1,
        'captured_at', c.captured_at,
        'phone_orders_enabled', coalesce(has_function_privilege(
          'authenticated',
          to_regprocedure('orbita_admin_api.create_phone_order(uuid,uuid,jsonb,jsonb)'),
          'EXECUTE'
        ), false),
        'drivers', coalesce((
          select jsonb_agg(to_jsonb(d) order by online desc, driver_id)
          from (select * from drivers order by online desc, driver_id limit 50) d
        ), '[]'::jsonb),
        'audit', coalesce((
          select jsonb_agg(to_jsonb(a) order by created_at desc, actor_id, request_id)
          from (select * from audit order by created_at desc, actor_id, request_id limit 50) a
        ), '[]'::jsonb),
        'truncated', jsonb_build_object(
          'drivers', (select count(*) from drivers) > 50,
          'audit', (select count(*) from audit) > 50
        )
      ) from captured c
    )
  end into v_result;
  if v_result is null then
    raise exception using errcode = '42501', message = 'ORB_ADMIN_FORBIDDEN';
  end if;
  return v_result;
end
$operations$;
