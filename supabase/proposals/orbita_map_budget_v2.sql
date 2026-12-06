-- Additive, service-only RPC. The old RPC continues to use the same counters.
-- Authentication and URL validation take place in the gateway before charging.
create function public.orbita_map_budget_v2(
  p_user uuid, p_kind text, p_units integer, p_waypoints jsonb default null
) returns boolean language plpgsql volatile security definer set search_path='' as $budget$
declare
  v_now timestamptz;
  v_day timestamptz;
  v_minute timestamptz;
  v_global integer;
  v_user integer;
  v_trip_units integer;
  v_trip uuid;
  v_critical boolean := false;
  v_minute_cap integer;
  v_day_cap integer;
  v_origin_lat numeric;
  v_origin_lon numeric;
  v_end_lat numeric;
  v_end_lon numeric;
begin
  if p_user is null or p_kind is null or p_kind not in ('tile','places','route')
    or p_units is distinct from (case when p_kind='route' then 10 else 1 end) then
    return false;
  end if;
  if not (orbita_mobile_private.dispatch_allowed(p_user,'passenger')
          or orbita_mobile_private.dispatch_allowed(p_user,'driver')) then return false; end if;
  if p_kind = 'route' then
    if jsonb_typeof(p_waypoints) is distinct from 'array' then return false; end if;
    if jsonb_array_length(p_waypoints) <> 4 or exists (
      select 1 from jsonb_array_elements(p_waypoints) as waypoint(value)
      where jsonb_typeof(waypoint.value) <> 'number'
    ) then return false; end if;
    v_origin_lat := (p_waypoints->>0)::numeric;
    v_origin_lon := (p_waypoints->>1)::numeric;
    v_end_lat := (p_waypoints->>2)::numeric;
    v_end_lon := (p_waypoints->>3)::numeric;
    if abs(v_origin_lat)>90 or abs(v_end_lat)>90 or abs(v_origin_lon)>180 or abs(v_end_lon)>180 then
      return false;
    end if;
  elsif p_waypoints is not null then
    return false;
  end if;

  perform pg_advisory_xact_lock(76421,7);
  v_now := clock_timestamp();
  v_day := date_trunc('day',v_now at time zone 'UTC') at time zone 'UTC';
  v_minute := date_trunc('minute',v_now);
  select units into v_global from orbita_mobile_private.map_budget where bucket='global' and period=v_day;
  select units into v_user from orbita_mobile_private.map_budget where bucket=p_user::text and period=v_minute;
  if p_kind = 'route' then
    -- Passenger routes must match an already assigned order. Driver routes
    -- require the assigned order's correct destination for its current leg.
    select o.id into v_trip
    from public.orbita_orders o
    cross join lateral (select case when o.status='riding' then o.destination else o.pickup end as point) leg
    where o.status in ('accepted','to_pickup','arrived','riding')
      and (
        (o.passenger_id=p_user and o.driver_id is not null
          and (o.pickup->>'latitude')::numeric=v_origin_lat
          and (o.pickup->>'longitude')::numeric=v_origin_lon
          and (o.destination->>'latitude')::numeric=v_end_lat
          and (o.destination->>'longitude')::numeric=v_end_lon)
        or (o.driver_id=p_user and o.status<>'arrived'
          and (leg.point->>'latitude')::numeric=v_end_lat
          and (leg.point->>'longitude')::numeric=v_end_lon)
      )
    limit 1;
    if v_trip is not null then
      select units into v_trip_units from orbita_mobile_private.map_budget
      where bucket='trip:' || v_trip::text and period=v_day;
      -- A fabricated/replayed order cannot take the entire protected pool.
      v_critical := coalesce(v_trip_units,0)+p_units <= 40;
    end if;
  end if;

  v_day_cap := case when v_critical then 2500 when p_kind='tile' then 1950 else 2200 end;
  v_minute_cap := case when v_critical then 120 when p_kind='tile' then 75 else 105 end;
  if coalesce(v_global,0)+p_units > v_day_cap or coalesce(v_user,0)+p_units > v_minute_cap then return false; end if;

  insert into orbita_mobile_private.map_budget values('global',v_day,p_units),(p_user::text,v_minute,p_units)
    on conflict(bucket,period) do update set units=orbita_mobile_private.map_budget.units+excluded.units;
  if v_critical then
    insert into orbita_mobile_private.map_budget values('trip:' || v_trip::text,v_day,p_units)
      on conflict(bucket,period) do update set units=orbita_mobile_private.map_budget.units+excluded.units;
  end if;
  -- Prune at most once per UTC day. The existing time index covers the sweep.
  if v_global is null then
    delete from orbita_mobile_private.map_budget where period < v_day-interval '1 day';
  end if;
  return true;
end
$budget$;
revoke all on function public.orbita_map_budget_v2(uuid,text,integer,jsonb) from public,anon,authenticated,service_role;
grant execute on function public.orbita_map_budget_v2(uuid,text,integer,jsonb) to service_role;
