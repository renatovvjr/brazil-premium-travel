begin;

revoke insert, update, delete, truncate on public.workspace_proposals from public, anon, authenticated, service_role;

alter table public.workspace_proposals
  drop constraint workspace_proposals_status_check,
  add constraint workspace_proposals_status_check
    check (status in ('draft', 'sent', 'accepted', 'declined', 'expired', 'cancelled', 'superseded')),
  add column enquiry_product_id uuid references public.workspace_products(id),
  add column alternative_product_reason text,
  add column pricing_basis text,
  add column price_per_passenger_minor bigint,
  add column suggested_total_minor bigint,
  add column price_override_reason text,
  add column offer_snapshot jsonb,
  add column departure_snapshot jsonb,
  add column revises_proposal_id uuid unique references public.workspace_proposals(id),
  add column revision_reason text,
  add column creation_request_id uuid unique,
  add column creation_fingerprint text;

alter table public.workspace_bookings add column quoted_offer_snapshot jsonb;
create unique index workspace_bookings_accepted_proposal_uidx
on public.workspace_bookings(accepted_proposal_id) where accepted_proposal_id is not null;

create function public.workspace_audit_proposal()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.workspace_audit_log(table_name,record_id,action,actor_id,before_state,after_state)
  values ('workspace_proposals',new.id,lower(tg_op),auth.uid(),
    case when tg_op = 'UPDATE' then to_jsonb(old) end,to_jsonb(new));
  return new;
end;
$$;

create trigger workspace_proposal_audit after insert or update on public.workspace_proposals
for each row execute function public.workspace_audit_proposal();

create function public.workspace_validate_proposal_departure(p_product uuid, p_departure uuid, p_passengers integer)
returns public.workspace_departures language plpgsql set search_path = public, pg_temp as $$
declare departure public.workspace_departures;
begin
  perform 1 from public.workspace_products where id = p_product and status = 'active' for share;
  if not found then raise exception 'proposal_product_unavailable'; end if;
  select * into departure from public.workspace_departures where id = p_departure for share;
  if not found or departure.product_id <> p_product then raise exception 'proposal_departure_incompatible'; end if;
  if not public.workspace_departure_eligible(departure,p_passengers,true) then
    raise exception 'proposal_departure_unavailable';
  end if;
  return departure;
end;
$$;

create function public.workspace_validate_proposal_offer(p_offer uuid, p_departure uuid, p_passengers integer)
returns public.workspace_offers language plpgsql set search_path = public, pg_temp as $$
declare offer public.workspace_offers;
begin
  select * into offer from public.workspace_offers where id = p_offer for share;
  if not found or offer.departure_id <> p_departure then raise exception 'proposal_offer_incompatible'; end if;
  if offer.status <> 'active' or now() < offer.valid_from or now() > offer.valid_until then
    raise exception 'proposal_offer_unavailable';
  end if;
  if offer.currency <> 'AUD' then raise exception 'proposal_currency_requires_aud'; end if;
  if offer.pricing_basis not in ('per person, twin share', 'per person', 'per person, solo', 'per booking') then
    raise exception 'invalid_proposal_pricing_basis';
  end if;
  if (offer.pricing_basis <> 'per person, solo' and p_passengers = 1)
    or (offer.pricing_basis = 'per person, solo' and p_passengers <> 1) then
    raise exception 'proposal_offer_occupancy_incompatible';
  end if;
  return offer;
end;
$$;

create function public.workspace_create_proposal(
  p_lead_id uuid, p_product_id uuid, p_departure_id uuid, p_passenger_count integer,
  p_expiry_date date, p_pricing_basis text, p_request_id uuid,
  p_offer_id uuid default null, p_quote_price_minor bigint default null, p_currency text default 'AUD',
  p_notes text default null, p_alternative_reason text default null, p_override_reason text default null,
  p_revises_id uuid default null, p_revision_reason text default null
)
returns public.workspace_proposals language plpgsql security definer set search_path = public, pg_temp as $$
declare
  lead public.crm_leads;
  departure public.workspace_departures;
  offer public.workspace_offers;
  proposal public.workspace_proposals;
  previous public.workspace_proposals;
  expiry timestamptz;
  suggested numeric;
  quoted numeric;
  price bigint;
  multiplier integer;
  original_product uuid;
  fingerprint text := encode(sha256(convert_to(jsonb_build_array(p_lead_id,p_product_id,p_departure_id,p_passenger_count,
    p_expiry_date,p_pricing_basis,p_offer_id,p_quote_price_minor,p_currency,p_notes,p_alternative_reason,p_override_reason,
    p_revises_id,p_revision_reason)::text,'UTF8')),'hex');
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if p_request_id is null then raise exception 'proposal_request_id_required'; end if;
  select * into lead from public.crm_leads where id = p_lead_id for update;
  if not found then raise exception 'lead_not_found'; end if;
  select * into proposal from public.workspace_proposals where creation_request_id = p_request_id;
  if found then
    if proposal.creation_fingerprint <> fingerprint then raise exception 'proposal_request_conflict'; end if;
    return proposal;
  end if;
  if lead.status = 'lost' then raise exception 'lead_not_quotable'; end if;
  if p_currency is distinct from 'AUD' then raise exception 'proposal_currency_requires_aud'; end if;
  if p_passenger_count is null or p_passenger_count not between 1 and 99 then raise exception 'invalid_proposal_passenger_count'; end if;
  if p_expiry_date is null or not isfinite(p_expiry_date) or p_expiry_date < (now() at time zone 'Australia/Sydney')::date then
    raise exception 'invalid_proposal_expiry';
  end if;
  expiry := (p_expiry_date + 1)::timestamp at time zone 'Australia/Sydney';
  if p_pricing_basis is null or p_pricing_basis not in ('per person, twin share', 'per person', 'per person, solo', 'per booking') then
    raise exception 'invalid_proposal_pricing_basis';
  end if;
  if (p_passenger_count = 1 and p_pricing_basis not in ('per person, solo', 'per booking'))
    or (p_passenger_count <> 1 and p_pricing_basis = 'per person, solo') then
    raise exception 'proposal_pricing_occupancy_incompatible';
  end if;
  select product_id into original_product from public.workspace_form_submissions where id = lead.submission_id;
  original_product := coalesce(original_product,lead.product_id);
  if (p_product_id is distinct from original_product) <> (nullif(btrim(p_alternative_reason),'') is not null) then
    raise exception 'proposal_alternative_requires_explicit_reason';
  end if;
  if p_revises_id is not null then
    select * into previous from public.workspace_proposals where id = p_revises_id for update;
    if not found or previous.lead_id <> lead.id or previous.status = 'superseded'
      or nullif(btrim(p_revision_reason),'') is null then
      raise exception 'invalid_proposal_revision';
    end if;
  elsif nullif(btrim(p_revision_reason),'') is not null then
    raise exception 'invalid_proposal_revision';
  end if;

  departure := public.workspace_validate_proposal_departure(p_product_id,p_departure_id,p_passenger_count);
  multiplier := case when p_pricing_basis = 'per booking' then 1 else p_passenger_count end;
  if p_offer_id is not null then
    offer := public.workspace_validate_proposal_offer(p_offer_id,departure.id,p_passenger_count);
    if offer.pricing_basis <> p_pricing_basis then raise exception 'proposal_offer_basis_mismatch'; end if;
    suggested := offer.price_minor::numeric * multiplier;
    if suggested > 9007199254740991 then raise exception 'invalid_proposal_quote'; end if;
  end if;
  price := coalesce(p_quote_price_minor,offer.price_minor);
  quoted := price::numeric * multiplier;
  if quoted is null or quoted not between 0 and 9007199254740991 then raise exception 'invalid_proposal_quote'; end if;
  if (suggested is not null and quoted <> suggested) <> (nullif(btrim(p_override_reason),'') is not null) then
    raise exception 'proposal_override_requires_reason';
  end if;

  insert into public.workspace_proposals(lead_id,product_id,departure_id,offer_id,currency,quoted_price_minor,passenger_count,
    valid_until,notes,created_by,enquiry_product_id,alternative_product_reason,pricing_basis,price_per_passenger_minor,
    suggested_total_minor,price_override_reason,offer_snapshot,departure_snapshot,revises_proposal_id,revision_reason,
    creation_request_id,creation_fingerprint)
  values (lead.id,p_product_id,departure.id,offer.id,'AUD',quoted,p_passenger_count,expiry,nullif(btrim(p_notes),''),auth.uid(),
    original_product,nullif(btrim(p_alternative_reason),''),p_pricing_basis,case when p_pricing_basis <> 'per booking' then price end,
    suggested,nullif(btrim(p_override_reason),''),
    case when offer.id is not null then
      jsonb_build_object('id',offer.id,'code',offer.code,'currency',offer.currency,'unit_price_minor',offer.price_minor,'pricing_basis',offer.pricing_basis)
    end,
    jsonb_build_object('starts_on',departure.starts_on,'ends_on',departure.ends_on),
    p_revises_id,nullif(btrim(p_revision_reason),''),p_request_id,fingerprint)
  returning * into proposal;

  if previous.status in ('draft','sent') then
    update public.workspace_proposals set status = 'superseded' where id = previous.id;
  end if;
  return proposal;
end;
$$;

create function public.workspace_check_proposal_departure(p_proposal public.workspace_proposals)
returns void language plpgsql set search_path = public, pg_temp as $$
declare departure public.workspace_departures;
begin
  if p_proposal.departure_snapshot is null then raise exception 'legacy_proposal_requires_revision'; end if;
  departure := public.workspace_validate_proposal_departure(p_proposal.product_id,p_proposal.departure_id,p_proposal.passenger_count);
  if p_proposal.departure_snapshot is distinct from
    jsonb_build_object('starts_on',departure.starts_on,'ends_on',departure.ends_on) then
    raise exception 'proposal_departure_dates_changed';
  end if;
end;
$$;

create function public.workspace_change_proposal_status(p_proposal_id uuid, p_status text)
returns public.workspace_proposals language plpgsql security definer set search_path = public, pg_temp as $$
declare proposal public.workspace_proposals; offer public.workspace_offers;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select * into proposal from public.workspace_proposals where id = p_proposal_id for update;
  if not found then raise exception 'proposal_not_found'; end if;
  if proposal.status = p_status and p_status in ('sent','accepted','declined','expired','cancelled') then return proposal; end if;
  if p_status is null or not (
    (proposal.status = 'draft' and p_status in ('sent','cancelled','expired'))
    or (proposal.status = 'sent' and p_status in ('accepted','declined','cancelled','expired'))
  ) then
    raise exception 'invalid_proposal_transition';
  end if;
  if p_status in ('sent','accepted') then
    if proposal.valid_until is not null and clock_timestamp() >= proposal.valid_until then raise exception 'proposal_expired'; end if;
    perform public.workspace_check_proposal_departure(proposal);
    if p_status = 'sent' and proposal.offer_id is not null then
      offer := public.workspace_validate_proposal_offer(proposal.offer_id,proposal.departure_id,proposal.passenger_count);
      if offer.price_minor is distinct from (proposal.offer_snapshot->>'unit_price_minor')::bigint
        or offer.pricing_basis is distinct from proposal.pricing_basis then
        raise exception 'proposal_offer_terms_changed';
      end if;
    end if;
    if proposal.valid_until is not null and clock_timestamp() >= proposal.valid_until then raise exception 'proposal_expired'; end if;
  end if;
  if p_status = 'expired' and (proposal.valid_until is null or clock_timestamp() < proposal.valid_until) then
    raise exception 'proposal_not_expired';
  end if;
  update public.workspace_proposals
  set status = p_status,
    sent_at = case when p_status = 'sent' then now() else sent_at end,
    accepted_at = case when p_status = 'accepted' then now() else accepted_at end
  where id = proposal.id returning * into proposal;
  return proposal;
end;
$$;

create function public.workspace_guard_booking_catalogue_terms()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare proposal public.workspace_proposals;
begin
  if old.accepted_proposal_id is not null and
    (new.product_id,new.departure_id,new.currency,new.agreed_price_minor,new.passenger_count,new.quoted_offer_snapshot,
      new.lead_id,new.customer_id,new.accepted_proposal_id)
    is distinct from
    (old.product_id,old.departure_id,old.currency,old.agreed_price_minor,old.passenger_count,old.quoted_offer_snapshot,
      old.lead_id,old.customer_id,old.accepted_proposal_id) then
    raise exception 'accepted_proposal_booking_terms_locked';
  end if;
  if new.status = 'confirmed' and old.status <> 'confirmed' then
    if not exists (
      select 1 from public.workspace_departures d join public.workspace_products p on p.id = d.product_id
      where d.id = new.departure_id and p.id = new.product_id and p.status = 'active'
        and d.starts_on is not null and d.ends_on is not null
    ) then raise exception 'booking_catalogue_unavailable'; end if;
    if new.accepted_proposal_id is not null then
      select * into proposal from public.workspace_proposals where id = new.accepted_proposal_id;
      if proposal.departure_snapshot is distinct from (
        select jsonb_build_object('starts_on',d.starts_on,'ends_on',d.ends_on)
        from public.workspace_departures d where d.id = new.departure_id
      ) then raise exception 'proposal_departure_dates_changed'; end if;
    end if;
  end if;
  return new;
end;
$$;

create trigger workspace_booking_catalogue_terms_guard
before update of status, product_id, departure_id, currency, agreed_price_minor, passenger_count,
  quoted_offer_snapshot, lead_id, customer_id, accepted_proposal_id on public.workspace_bookings
for each row execute function public.workspace_guard_booking_catalogue_terms();

create function public.workspace_convert_accepted_proposal(p_proposal_id uuid)
returns public.workspace_bookings language plpgsql security definer set search_path = public, pg_temp as $$
declare
  lead public.crm_leads;
  proposal public.workspace_proposals;
  booking public.workspace_bookings;
  customer_name text;
  agency_rate integer;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  -- The lead lock is shared with the direct booking path and serializes conversion and revisions.
  select l.* into lead from public.crm_leads l
  join public.workspace_proposals p on p.lead_id = l.id where p.id = p_proposal_id for update of l;
  if not found then raise exception 'proposal_not_found'; end if;
  select * into proposal from public.workspace_proposals where id = p_proposal_id for update;
  select * into booking from public.workspace_bookings where accepted_proposal_id = proposal.id;
  if found then return booking; end if;
  if proposal.status <> 'accepted' then raise exception 'proposal_not_accepted'; end if;
  if lead.status = 'lost' then raise exception 'lead_not_bookable'; end if;
  if proposal.currency <> 'AUD' then raise exception 'proposal_currency_requires_aud'; end if;
  if exists (select 1 from public.workspace_bookings where lead_id = lead.id and status <> 'cancelled') then
    raise exception 'active_booking_exists';
  end if;
  perform public.workspace_check_proposal_departure(proposal);

  select display_name into customer_name from public.crm_customers where id = lead.customer_id;
  insert into public.workspace_bookings(customer_id,lead_id,product_id,departure_id,agency_partner_id,status,currency,
    agreed_price_minor,passenger_count,booked_at,created_by,accepted_proposal_id,quoted_offer_snapshot)
  values (lead.customer_id,lead.id,proposal.product_id,proposal.departure_id,lead.agency_partner_id,'provisional',proposal.currency,
    proposal.quoted_price_minor,proposal.passenger_count,now(),auth.uid(),proposal.id,proposal.offer_snapshot)
  returning * into booking;
  insert into public.workspace_booking_passengers(booking_id,customer_id,display_name,is_lead_passenger)
  values (booking.id,lead.customer_id,customer_name,true);
  if lead.agency_partner_id is not null then
    select default_commission_bps into agency_rate from public.workspace_agency_partners where id = lead.agency_partner_id;
    insert into public.workspace_agency_commissions(booking_id,agency_partner_id,commission_bps,commissionable_amount_minor,currency)
    values (booking.id,lead.agency_partner_id,coalesce(agency_rate,0),booking.agreed_price_minor,booking.currency);
  end if;
  return booking;
end;
$$;

-- Legacy source tables are absent on isolated staging. Resolve them at runtime
-- and expose only the original name and date to an authenticated administrator.
create function public.workspace_legacy_enquiry_identity()
returns table(id uuid, submitted_name text, received_at timestamptz)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if to_regclass('public.workspace_legacy_crm_imports') is null then return; end if;
  if to_regclass('public.leads') is not null then
    return query execute $query$
      select m.lead_id,coalesce(nullif(btrim(s.full_name),''),nullif(btrim(concat_ws(' ',s.first_name,s.last_name)),'')),m.source_created_at
      from public.workspace_legacy_crm_imports m join public.leads s on s.id::text = m.source_id
      where m.source_table = 'leads'
    $query$;
  end if;
  if to_regclass('public.luxury_applications') is not null then
    return query execute $query$
      select m.lead_id,nullif(btrim(s.full_name),''),m.source_created_at
      from public.workspace_legacy_crm_imports m join public.luxury_applications s on s.id::text = m.source_id
      where m.source_table = 'luxury_applications'
    $query$;
  end if;
end;
$$;

revoke all on function public.workspace_audit_proposal(),
  public.workspace_validate_proposal_departure(uuid,uuid,integer),public.workspace_validate_proposal_offer(uuid,uuid,integer),
  public.workspace_check_proposal_departure(public.workspace_proposals),public.workspace_guard_booking_catalogue_terms()
from public, anon, authenticated, service_role;
revoke all on function public.workspace_create_proposal(uuid,uuid,uuid,integer,date,text,uuid,uuid,bigint,text,text,text,text,uuid,text),
  public.workspace_change_proposal_status(uuid,text),public.workspace_convert_accepted_proposal(uuid),public.workspace_legacy_enquiry_identity()
from public, anon, service_role;
grant execute on function public.workspace_create_proposal(uuid,uuid,uuid,integer,date,text,uuid,uuid,bigint,text,text,text,text,uuid,text),
  public.workspace_change_proposal_status(uuid,text),public.workspace_convert_accepted_proposal(uuid),public.workspace_legacy_enquiry_identity()
to authenticated;

commit;
