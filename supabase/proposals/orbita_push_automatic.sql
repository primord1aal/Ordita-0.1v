-- Apply only after the shift recovery candidate. Queue wakeups are disabled
-- until both Vault credentials and a compatible deployed worker are present.
create table orbita_push_private.automatic_delivery (
  singleton boolean primary key default true check (singleton),
  enabled boolean not null default false,
  wake_after timestamptz not null default '-infinity'
);
alter table orbita_push_private.automatic_delivery enable row level security;
revoke all on orbita_push_private.automatic_delivery from public, anon, authenticated, service_role;
insert into orbita_push_private.automatic_delivery default values;

create function public.orbita_driver_push_automatic_enabled() returns boolean
language sql stable security definer set search_path = '' as $$
  select enabled from orbita_push_private.automatic_delivery where singleton
$$;
revoke all on function public.orbita_driver_push_automatic_enabled() from public, anon, authenticated, service_role;
grant execute on function public.orbita_driver_push_automatic_enabled() to service_role;

create function orbita_push_private.wake_automatic_delivery() returns boolean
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
  ) then return false; end if;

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
revoke all on function orbita_push_private.wake_automatic_delivery() from public, anon, authenticated, service_role;

create function orbita_push_private.wake_on_offer() returns trigger
language plpgsql security definer set search_path = '' as $wake$
begin
  perform orbita_push_private.wake_automatic_delivery();
  return new;
end
$wake$;
revoke all on function orbita_push_private.wake_on_offer() from public, anon, authenticated, service_role;
create trigger wake_automatic_offer_delivery after insert on orbita_mobile_private.driver_offer_push
for each row execute function orbita_push_private.wake_on_offer();

-- Reuse the existing dispatch tick for lease/retry recovery. It queues an HTTP
-- request only when an event can be claimed. It changes no cron job or schedule.
create or replace function orbita_mobile_private.dispatch_scheduled_tick() returns boolean
language plpgsql volatile security invoker set search_path='' as $tick$
declare
  v_now timestamptz := clock_timestamp();
begin
  perform orbita_push_private.wake_automatic_delivery();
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
