-- Additive passenger notifications. Requires the disabled automatic-delivery
-- candidate; the old driver device, claim, and finish contracts are preserved.
create table orbita_push_private.passenger_devices (
  passenger_id uuid primary key references public.orbita_profiles(user_id) on delete cascade,
  session_id uuid not null references auth.sessions(id) on delete cascade,
  token text not null unique check (char_length(token) between 16 and 2048 and token collate "C" ~ '^[!-~]+$'),
  valid_until timestamptz not null
);
alter table orbita_push_private.passenger_devices enable row level security;
revoke all on orbita_push_private.passenger_devices from public, anon, authenticated, service_role;

create function orbita_push_private.register_passenger(p_token text) returns boolean
language plpgsql security definer set search_path='' as $device$
declare
  v_uid uuid := orbita_mobile_private.order_session_uid();
  v_session uuid := (auth.jwt()->>'session_id')::uuid;
begin
  perform orbita_mobile_private.lock_access();
  if p_token is null then
    delete from orbita_push_private.passenger_devices where passenger_id=v_uid and session_id=v_session;
    return true;
  end if;
  if not orbita_mobile_private.dispatch_allowed(v_uid,'passenger') then
    raise exception using errcode='42501',message='ORB_PUSH_PASSENGER_REQUIRED';
  end if;
  if char_length(p_token) not between 16 and 2048 or p_token collate "C" !~ '^[!-~]+$' then
    raise exception using errcode='22023',message='ORB_PUSH_TOKEN_INVALID';
  end if;
  delete from orbita_push_private.passenger_devices where token=p_token and passenger_id<>v_uid;
  insert into orbita_push_private.passenger_devices(passenger_id,session_id,token,valid_until)
  values(v_uid,v_session,p_token,to_timestamp((auth.jwt()->>'exp')::double precision))
  on conflict (passenger_id) do update set
    session_id=excluded.session_id, token=excluded.token, valid_until=excluded.valid_until;
  return true;
end
$device$;

create function public.orbita_passenger_push_device(p_token text) returns boolean
language sql security invoker set search_path='' as $$
  select orbita_push_private.register_passenger(p_token)
$$;
revoke all on function orbita_push_private.register_passenger(text), public.orbita_passenger_push_device(text)
  from public, anon, authenticated, service_role;
grant execute on function orbita_push_private.register_passenger(text), public.orbita_passenger_push_device(text)
  to authenticated;

create table orbita_push_private.passenger_events (
  event_id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orbita_orders(id) on delete cascade,
  state text not null check (state in ('accepted','arrived','cancelled','search_timeout')),
  expires_at timestamptz not null,
  available_at timestamptz not null,
  attempts smallint not null default 0 check (attempts between 0 and 3),
  lease_id uuid,
  lease_until timestamptz,
  outcome text check (outcome in ('provider_accepted','discarded')),
  unique(order_id,state),
  check ((lease_id is null)=(lease_until is null)),
  check (outcome is null or lease_id is null)
);
create index passenger_push_available on orbita_push_private.passenger_events(available_at,event_id)
  where outcome is null and attempts < 3;
alter table orbita_push_private.passenger_events enable row level security;
revoke all on orbita_push_private.passenger_events from public, anon, authenticated, service_role;

create function orbita_push_private.enqueue_passenger_status() returns trigger
language plpgsql security definer set search_path='' as $enqueue$
declare
  v_now timestamptz := clock_timestamp();
begin
  insert into orbita_push_private.passenger_events(order_id,state,available_at,expires_at)
  values(new.id,case when new.cancellation_reason='search_timeout' then 'search_timeout' else new.status end,
    v_now,v_now+interval '2 minutes')
  on conflict (order_id,state) do nothing;
  perform orbita_push_private.wake_automatic_delivery();
  return new;
end
$enqueue$;
revoke all on function orbita_push_private.enqueue_passenger_status() from public, anon, authenticated, service_role;
create trigger enqueue_passenger_status after update of status on public.orbita_orders
for each row when (new.passenger_id is not null and old.status is distinct from new.status
  and new.status in ('accepted','arrived','cancelled')) execute function orbita_push_private.enqueue_passenger_status();

create function orbita_push_private.ready_passenger(v_now timestamptz)
returns table (event_id uuid, recipient_id uuid, expires_at timestamptz, token text, state text)
language sql stable security invoker set search_path='' as $ready$
  select q.event_id,o.passenger_id,q.expires_at,d.token,q.state
  from orbita_push_private.passenger_events q
  join public.orbita_orders o on o.id=q.order_id
  join orbita_push_private.passenger_devices d on d.passenger_id=o.passenger_id
  join auth.sessions s on s.id=d.session_id and s.user_id=o.passenger_id
  where q.outcome is null and q.attempts<3 and q.available_at<=v_now and q.expires_at>v_now
    and (q.lease_until is null or q.lease_until<=v_now)
    and d.valid_until>v_now and (s.not_after is null or s.not_after>v_now)
    and orbita_mobile_private.dispatch_allowed(o.passenger_id,'passenger')
    and (q.state=o.status
         or (q.state='accepted' and o.status='to_pickup')
         or (q.state='search_timeout' and o.status='cancelled' and o.cancellation_reason='search_timeout'))
$ready$;
revoke all on function orbita_push_private.ready_passenger(timestamptz) from public, anon, authenticated, service_role;

create function public.orbita_driver_push_claim_v2(p_limit integer)
returns table (event_id uuid, recipient_id uuid, lease_id uuid, expires_at timestamptz, token text, kind text, state text)
language plpgsql security definer set search_path='' as $claim$
declare
  v_now timestamptz := clock_timestamp();
  v_claimed integer;
begin
  if p_limit is null or p_limit not between 1 and 20 then raise exception 'ORB_PUSH_BATCH_SIZE'; end if;
  return query select d.*, 'driver_offer'::text, null::text from orbita_mobile_private.claim_driver_offer_push(p_limit) d;
  get diagnostics v_claimed = row_count;
  if v_claimed=p_limit then return; end if;
  return query
  with picked as (
    select r.* from orbita_push_private.ready_passenger(v_now) r
    join orbita_push_private.passenger_events q on q.event_id=r.event_id
    order by q.available_at,q.event_id
    limit (p_limit-v_claimed)
    for update of q skip locked
  )
  update orbita_push_private.passenger_events q
  set attempts=q.attempts+1, lease_id=gen_random_uuid(), lease_until=least(v_now+interval '5 seconds',q.expires_at)
  from picked p where q.event_id=p.event_id
  returning q.event_id,p.recipient_id,q.lease_id,q.expires_at,p.token,'passenger_trip'::text,q.state;
end
$claim$;

create function public.orbita_driver_push_finish_v2(
  p_event_id uuid, p_lease_id uuid, p_result text, p_kind text, p_invalid_token text default null
) returns boolean language plpgsql security definer set search_path='' as $finish$
declare
  v_now timestamptz := clock_timestamp();
  v_recipient uuid;
begin
  if p_result is null or p_result not in ('provider_accepted','retry','discarded')
     or (p_invalid_token is not null and p_result<>'discarded') then raise exception 'ORB_PUSH_OUTCOME'; end if;
  if p_kind = 'driver_offer' then
    if not orbita_mobile_private.finish_driver_offer_push(p_event_id,p_lease_id,p_result) then return false; end if;
    if p_invalid_token is not null then
      delete from orbita_push_private.devices d using orbita_mobile_private.dispatch_offers f
      where f.id=p_event_id and f.driver_id=d.driver_id and d.token=p_invalid_token;
    end if;
    return true;
  end if;
  if p_kind is distinct from 'passenger_trip' then raise exception 'ORB_PUSH_OUTCOME'; end if;
  update orbita_push_private.passenger_events q
  set outcome=case when p_result<>'retry' then p_result when q.attempts=3 then 'discarded' else null end,
      available_at=case when p_result='retry' then v_now+interval '2 seconds' else q.available_at end,
      lease_id=null,lease_until=null
  from public.orbita_orders o where o.id=q.order_id and q.event_id=p_event_id
    and q.lease_id=p_lease_id and q.lease_until>v_now
  returning o.passenger_id into v_recipient;
  if not found then return false; end if;
  if p_invalid_token is not null then
    delete from orbita_push_private.passenger_devices where passenger_id=v_recipient and token=p_invalid_token;
  end if;
  return true;
end
$finish$;
revoke all on function public.orbita_driver_push_claim_v2(integer),
  public.orbita_driver_push_finish_v2(uuid,uuid,text,text,text) from public, anon, authenticated, service_role;
grant execute on function public.orbita_driver_push_claim_v2(integer),
  public.orbita_driver_push_finish_v2(uuid,uuid,text,text,text) to service_role;

create or replace function orbita_push_private.wake_automatic_delivery() returns boolean
language plpgsql volatile security definer set search_path = '' as $wake$
declare
  v_now timestamptz := clock_timestamp();
  v_key text;
  v_bearer text;
begin
  if not exists (
    select 1 from orbita_push_private.automatic_delivery
    where singleton and enabled and wake_after <= v_now
  ) then return false; end if;
  if not exists (
    select 1 from orbita_mobile_private.driver_offer_push q
    join orbita_mobile_private.dispatch_offers f on f.id = q.event_id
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
  ) and not exists (select 1 from orbita_push_private.ready_passenger(v_now)) then return false; end if;

  perform 1 from orbita_push_private.automatic_delivery
  where singleton and enabled and wake_after <= v_now for update skip locked;
  if not found then return false; end if;
  update orbita_push_private.automatic_delivery set wake_after = v_now + interval '5 seconds';
  begin
    select decrypted_secret into strict v_key from vault.decrypted_secrets where name='orbita_push_worker_key';
    select decrypted_secret into strict v_bearer from vault.decrypted_secrets where name='orbita_push_worker_bearer';
    if v_key is null or char_length(v_key) not between 32 and 4096 or v_key collate "C" !~ '^[!-~]+$'
      or v_bearer is null or char_length(v_bearer) > 4096
      or v_bearer collate "C" !~ '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' then
      return false;
    end if;
    perform net.http_post(
      url := 'https://fjqghohhohgvwlmefdmo.supabase.co/functions/v1/orbita-driver-push',
      headers := jsonb_build_object('Content-Type','application/json','Authorization','Bearer ' || v_bearer,
        'x-orbita-worker-key', v_key, 'x-orbita-automatic', '1'),
      body := '{}'::jsonb,
      timeout_milliseconds := 7000
    );
    return true;
  exception when others then
    -- Ingress cannot hold up an order. Existing leases can be processed manually.
    return false;
  end;
end
$wake$;
