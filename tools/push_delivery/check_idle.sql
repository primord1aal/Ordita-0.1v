begin read only;
select now() as observed_at,
  (select count(*) from public.orbita_orders
   where status in ('created', 'accepted', 'to_pickup', 'arrived', 'riding')) as active_orders,
  (select count(*) from orbita_mobile_private.dispatch_offers
   where status = 'pending' and expires_at > now()) as live_offers,
  (select count(*) from orbita_mobile_private.driver_offer_push q
   join orbita_mobile_private.dispatch_offers f on f.id = q.event_id
   where q.outcome is null and q.attempts < 3 and f.status = 'pending' and f.expires_at > now()) as waiting_push,
  (select count(*) from orbita_mobile_private.driver_offer_push
   where lease_until > now()) as active_leases,
  (select count(*) from orbita_mobile_private.dispatch_drivers
   where online and heartbeat_at > now() - interval '15 seconds') as live_drivers;
commit;
