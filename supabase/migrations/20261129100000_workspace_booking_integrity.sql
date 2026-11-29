begin;

-- Supabase's default table grants can include operations outside RLS.
-- Keep the application roles on the existing row-level access paths.
do $$
declare relation record;
begin
  for relation in
    select c.relname from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r', 'p')
      and (c.relname = 'profiles' or c.relname ~ '^(workspace_|crm_)')
  loop
    execute format('revoke truncate, trigger, references on public.%I from public, anon, authenticated', relation.relname);
  end loop;
end;
$$;

-- Keep historical bookings readable. New writes go through the guarded commands.
revoke insert, update, delete, truncate on
  public.workspace_bookings, public.workspace_booking_passengers,
  public.workspace_audit_log, public.workspace_booking_price_snapshots, public.workspace_email_outbox_events
from public, anon, authenticated, service_role;

alter table public.workspace_bookings add column creation_request_id uuid unique;

create index workspace_bookings_occupied_departure_idx
on public.workspace_bookings(departure_id)
where status in ('confirmed', 'completed');

create function public.workspace_departure_occupancy(p_departure_id uuid)
returns bigint
language sql
security definer
set search_path = public, pg_temp
as $$
  select coalesce(sum(passenger_count), 0)
  from public.workspace_bookings
  where departure_id = p_departure_id and status in ('confirmed', 'completed')
$$;

create function public.workspace_guard_departure_update()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.product_id is distinct from old.product_id and (
    exists (select 1 from public.workspace_bookings where departure_id = old.id)
    or exists (select 1 from public.crm_leads where departure_id = old.id)
    or exists (select 1 from public.workspace_offers where departure_id = old.id)
    or exists (select 1 from public.workspace_proposals where departure_id = old.id)
  ) then
    raise exception 'departure_product_is_in_use';
  end if;
  if new.capacity is distinct from old.capacity
    and coalesce(new.capacity, 0) < public.workspace_departure_occupancy(old.id) then
    raise exception 'capacity_below_occupancy';
  end if;
  return new;
end;
$$;

create trigger workspace_departure_booking_guard
before update of capacity, product_id on public.workspace_departures
for each row execute function public.workspace_guard_departure_update();

revoke all on function public.workspace_departure_occupancy(uuid),
  public.workspace_guard_departure_update() from public, anon, authenticated, service_role;

drop function public.workspace_create_booking(uuid, bigint, integer);

create function public.workspace_create_booking(
  p_lead_id uuid, p_agreed_price_minor bigint, p_passenger_count integer,
  p_request_id uuid default null
)
returns public.workspace_bookings
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  lead public.crm_leads;
  departure public.workspace_departures;
  booking public.workspace_bookings;
  customer_name text;
  agency_rate integer;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if p_agreed_price_minor is null or p_agreed_price_minor not between 0 and 9007199254740991
    or p_passenger_count is null or p_passenger_count < 1 then
    raise exception 'invalid_booking_values';
  end if;

  select * into lead from public.crm_leads where id = p_lead_id for update;
  if not found then raise exception 'lead_not_found'; end if;
  if p_request_id is not null then
    select * into booking from public.workspace_bookings where creation_request_id = p_request_id;
    if found then
      if (booking.lead_id, booking.agreed_price_minor, booking.passenger_count)
        is distinct from (p_lead_id, p_agreed_price_minor, p_passenger_count) then
        raise exception 'booking_request_conflict';
      end if;
      return booking;
    end if;
  end if;

  select * into booking from public.workspace_bookings
  where lead_id = p_lead_id and status <> 'cancelled';
  if found then
    -- Legacy clients without operation IDs can safely retry an existing booking.
    if p_request_id is null and
      (booking.agreed_price_minor, booking.passenger_count) = (p_agreed_price_minor, p_passenger_count) then
      return booking;
    end if;
    raise exception 'active_booking_exists';
  end if;
  if p_request_id is null and exists (
    select 1 from public.workspace_bookings where lead_id = p_lead_id and status = 'cancelled'
  ) then
    raise exception 'booking_request_id_required';
  end if;
  if lead.status = 'lost' then raise exception 'lead_not_bookable'; end if;

  if lead.departure_id is not null then
    select * into departure from public.workspace_departures where id = lead.departure_id for share;
    if not found or departure.product_id <> lead.product_id then
      raise exception 'booking_departure_product_mismatch';
    end if;
  end if;

  select display_name into customer_name from public.crm_customers where id = lead.customer_id;
  insert into public.workspace_bookings(
    customer_id, lead_id, product_id, departure_id, agency_partner_id, status, currency,
    agreed_price_minor, passenger_count, booked_at, created_by, creation_request_id
  ) values (
    lead.customer_id, lead.id, lead.product_id, lead.departure_id, lead.agency_partner_id,
    'provisional', 'AUD', p_agreed_price_minor, p_passenger_count, now(), auth.uid(), p_request_id
  ) returning * into booking;

  insert into public.workspace_booking_passengers(booking_id, customer_id, display_name, is_lead_passenger)
  values (booking.id, lead.customer_id, customer_name, true);

  if lead.agency_partner_id is not null then
    select default_commission_bps into agency_rate from public.workspace_agency_partners where id = lead.agency_partner_id;
    insert into public.workspace_agency_commissions(
      booking_id, agency_partner_id, commission_bps, commissionable_amount_minor, currency
    ) values (booking.id, lead.agency_partner_id, coalesce(agency_rate, 0), p_agreed_price_minor, booking.currency);
  end if;
  return booking;
end;
$$;

create function public.workspace_assign_booking_departure(p_booking_id uuid, p_departure_id uuid)
returns public.workspace_bookings
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; departure public.workspace_departures;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found or booking.status not in ('draft', 'provisional') then
    raise exception 'booking_departure_cannot_be_changed';
  end if;
  select * into departure from public.workspace_departures where id = p_departure_id for share;
  if not found or departure.product_id <> booking.product_id then
    raise exception 'booking_departure_product_mismatch';
  end if;
  if departure.status not in ('planning', 'open') then raise exception 'departure_not_saleable'; end if;
  if booking.departure_id = p_departure_id then return booking; end if;
  update public.workspace_bookings set departure_id = p_departure_id where id = booking.id returning * into booking;
  return booking;
end;
$$;

create function public.workspace_add_booking_passenger(
  p_booking_id uuid, p_display_name text, p_request_id uuid
)
returns public.workspace_booking_passengers
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; passenger public.workspace_booking_passengers;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if p_request_id is null or char_length(btrim(coalesce(p_display_name, ''))) not between 1 and 200 then
    raise exception 'invalid_passenger';
  end if;
  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found then raise exception 'booking_not_found'; end if;
  select * into passenger from public.workspace_booking_passengers where id = p_request_id;
  if found then
    if (passenger.booking_id, passenger.display_name, passenger.is_lead_passenger)
      is distinct from (p_booking_id, btrim(p_display_name), false) then
      raise exception 'passenger_request_conflict';
    end if;
    return passenger;
  end if;
  if booking.status not in ('draft', 'provisional') then raise exception 'passenger_changes_closed'; end if;
  if (select count(*) from public.workspace_booking_passengers where booking_id = booking.id) >= booking.passenger_count then
    raise exception 'passenger_count_limit';
  end if;
  insert into public.workspace_booking_passengers(id, booking_id, display_name)
  values (p_request_id, booking.id, btrim(p_display_name)) returning * into passenger;
  return passenger;
end;
$$;

create or replace function public.workspace_confirm_booking(p_booking_id uuid)
returns public.workspace_bookings
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; departure public.workspace_departures;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found then raise exception 'booking_not_found'; end if;
  if booking.status in ('confirmed', 'completed') then return booking; end if;
  if booking.status not in ('draft', 'provisional') then raise exception 'booking_cannot_be_confirmed'; end if;
  if (select count(*) from public.workspace_booking_passengers where booking_id = booking.id) <> booking.passenger_count then
    raise exception 'passenger_count_mismatch';
  end if;

  -- Every occupancy change locks booking then departure. Write the departure
  -- row as well so a stale repeatable-read transaction must retry.
  select * into departure from public.workspace_departures where id = booking.departure_id for update;
  if not found then raise exception 'booking_departure_required'; end if;
  if departure.product_id <> booking.product_id then raise exception 'booking_departure_product_mismatch'; end if;
  if departure.status <> 'open' or departure.starts_on < (now() at time zone 'UTC')::date then
    raise exception 'departure_not_saleable';
  end if;
  if departure.capacity is null
    or public.workspace_departure_occupancy(departure.id) + booking.passenger_count > departure.capacity then
    raise exception 'departure_capacity_unavailable';
  end if;
  update public.workspace_departures set updated_at = now() where id = departure.id;
  update public.workspace_bookings set status = 'confirmed', confirmed_at = now()
  where id = booking.id returning * into booking;
  update public.crm_leads set status = 'booked' where id = booking.lead_id;
  update public.crm_customers set lifecycle_status = 'customer' where id = booking.customer_id;
  return booking;
end;
$$;

create or replace function public.workspace_confirm_booking_and_notify(p_booking_id uuid, p_notify boolean)
returns public.workspace_bookings
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; already_confirmed boolean; destination text; customer_name text;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select status in ('confirmed', 'completed') into already_confirmed
  from public.workspace_bookings where id = p_booking_id for update;
  booking := public.workspace_confirm_booking(p_booking_id);
  if p_notify and not already_confirmed then
    select value into destination from public.crm_customer_contact_points
    where customer_id = booking.customer_id and kind = 'email' and active
    order by is_primary desc, created_at, id limit 1;
    if destination is null then raise exception 'booking_email_missing'; end if;
    select display_name into customer_name from public.crm_customers where id = booking.customer_id;
    insert into public.workspace_email_outbox_events(template_key, recipient_kind, deduplication_key, booking_email_payload)
    values ('booking_confirmation', 'customer', booking.id::text || ':booking_confirmation',
      jsonb_build_object('email', destination, 'fullName', customer_name, 'reference', booking.reference))
    on conflict (deduplication_key) do nothing;
  end if;
  return booking;
end;
$$;

-- Cancellation preserves the ledger and releases seats only after any
-- received funds have been reconciled.
create or replace function public.workspace_cancel_booking(p_booking_id uuid, p_reason text)
returns public.workspace_bookings
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; net_received bigint;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if nullif(btrim(p_reason), '') is null then raise exception 'cancellation_reason_required'; end if;
  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found then raise exception 'booking_not_found'; end if;
  if booking.status = 'cancelled' and booking.cancellation_reason = btrim(p_reason) then return booking; end if;
  if booking.status in ('cancelled', 'completed') then raise exception 'booking_cannot_be_cancelled'; end if;
  select net_received_minor into net_received from public.workspace_booking_financial_summary where booking_id = booking.id;
  if net_received > 0 then raise exception 'reconcile_received_funds_before_cancellation'; end if;
  if booking.status = 'confirmed' then
    update public.workspace_departures set updated_at = now() where id = booking.departure_id;
  end if;
  update public.workspace_bookings set status = 'cancelled', cancelled_at = now(), cancellation_reason = btrim(p_reason)
  where id = booking.id returning * into booking;
  return booking;
end;
$$;

revoke all on function public.workspace_create_booking(uuid, bigint, integer, uuid),
  public.workspace_add_booking_passenger(uuid, text, uuid), public.workspace_assign_booking_departure(uuid, uuid),
  public.workspace_confirm_booking(uuid), public.workspace_confirm_booking_and_notify(uuid, boolean),
  public.workspace_cancel_booking(uuid, text) from public, anon, service_role;
grant execute on function public.workspace_create_booking(uuid, bigint, integer, uuid),
  public.workspace_add_booking_passenger(uuid, text, uuid), public.workspace_assign_booking_departure(uuid, uuid),
  public.workspace_confirm_booking(uuid), public.workspace_confirm_booking_and_notify(uuid, boolean),
  public.workspace_cancel_booking(uuid, text) to authenticated;

commit;
