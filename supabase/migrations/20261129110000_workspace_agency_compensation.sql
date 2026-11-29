begin;

create unique index workspace_agency_normalized_code_uidx on public.workspace_agency_partners(lower(btrim(code)));
create function public.workspace_guard_agency_identity()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  new.code:=lower(btrim(new.code));
  if new.code !~ '^[a-z0-9][a-z0-9-]{0,63}$' or nullif(btrim(new.legal_name),'') is null then
    raise exception 'invalid_agency_identity';
  end if;
  if tg_op='UPDATE' and (new.code is distinct from lower(btrim(old.code)) or new.default_commission_bps is distinct from old.default_commission_bps) then
    raise exception 'agency_code_and_legacy_rate_immutable';
  end if;
  if tg_op='INSERT' and current_user in ('authenticated','service_role') and new.default_commission_bps<>0 then
    raise exception 'use_guarded_agency_agreement';
  end if;
  return new;
end;
$$;
create trigger workspace_guard_agency_identity_write before insert or update on public.workspace_agency_partners
for each row execute function public.workspace_guard_agency_identity();
revoke delete,truncate on public.workspace_agency_partners from public,anon,authenticated,service_role;
revoke insert,update on public.workspace_agency_partners from service_role;

create table public.workspace_agency_agreements (
  id uuid primary key default gen_random_uuid(),
  agency_partner_id uuid not null references public.workspace_agency_partners(id),
  product_id uuid references public.workspace_products(id),
  compensation_model text not null check(compensation_model in ('percentage','per_passenger','per_booking','none')),
  rate_bps integer check(rate_bps between 0 and 10000),
  amount_minor bigint check(amount_minor between 0 and 9007199254740991),
  currency char(3) not null check(currency='AUD'),
  calculation_basis text not null,
  effective_from date not null,
  effective_until date,
  reason text not null,
  created_at timestamptz not null default now(),
  created_by uuid not null,
  check(effective_until is null or effective_until>effective_from),
  check(
    (compensation_model='percentage' and rate_bps is not null and amount_minor is null and calculation_basis in ('pending_basis','agreed_booking_total'))
    or (compensation_model in ('per_passenger','per_booking') and rate_bps is null and amount_minor is not null and calculation_basis=compensation_model)
    or (compensation_model='none' and rate_bps is null and amount_minor is null and calculation_basis='none')
  )
);
create index workspace_agency_agreement_scope_idx on public.workspace_agency_agreements(agency_partner_id,product_id,effective_from);
alter table public.workspace_agency_agreements enable row level security;
create policy workspace_agency_agreement_admin_read on public.workspace_agency_agreements
for select to authenticated using(public.workspace_is_admin());
revoke all on public.workspace_agency_agreements from public,anon,authenticated,service_role;
grant select on public.workspace_agency_agreements to authenticated;

create function public.workspace_audit_agency_row()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  insert into public.workspace_audit_log(table_name,record_id,action,actor_id,before_state,after_state)
  values(tg_table_name,new.id,lower(tg_op),auth.uid(),case when tg_op='UPDATE' then to_jsonb(old) end,to_jsonb(new));
  return new;
end;
$$;
create trigger workspace_audit_agreement after insert or update on public.workspace_agency_agreements
for each row execute function public.workspace_audit_agency_row();

create function public.workspace_add_agency_agreement(
  p_agency uuid,p_product uuid,p_model text,p_rate_bps integer,p_amount_minor bigint,p_currency text,
  p_basis text,p_from date,p_until date,p_reason text
) returns public.workspace_agency_agreements language plpgsql security definer set search_path=public,pg_temp as $$
declare agreement public.workspace_agency_agreements; basis text;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  perform 1 from public.workspace_agency_partners where id=p_agency and status='active' for update;
  if not found then raise exception 'agency_not_active'; end if;
  if p_product is not null and not exists(select 1 from public.workspace_products where id=p_product) then
    raise exception 'agency_product_not_found';
  end if;
  if p_currency is distinct from 'AUD' then raise exception 'agency_agreement_requires_aud'; end if;
  if p_from is null or not isfinite(p_from) or (p_until is not null and (not isfinite(p_until) or p_until<=p_from))
    or coalesce(length(btrim(p_reason)),0) not between 3 and 300 then raise exception 'invalid_agreement_dates_or_reason'; end if;
  if p_model='percentage' then
    basis:=coalesce(p_basis,'pending_basis');
    if p_rate_bps is null or p_rate_bps not between 0 and 10000 or p_amount_minor is not null
      or basis not in ('pending_basis','agreed_booking_total') then raise exception 'invalid_percentage_agreement'; end if;
  elsif p_model in ('per_passenger','per_booking') then
    basis:=p_model;
    if p_rate_bps is not null or p_amount_minor is null or p_amount_minor not between 0 and 9007199254740991
      or (p_basis is not null and p_basis<>basis) then raise exception 'invalid_fixed_agreement'; end if;
  elsif p_model='none' then
    basis:='none';
    if p_rate_bps is not null or p_amount_minor is not null or (p_basis is not null and p_basis<>basis) then
      raise exception 'invalid_no_compensation_agreement';
    end if;
  else raise exception 'invalid_compensation_model';
  end if;
  select * into agreement from public.workspace_agency_agreements
  where agency_partner_id=p_agency and product_id is not distinct from p_product
    and (compensation_model,rate_bps,amount_minor,calculation_basis,effective_from,effective_until,reason)
      is not distinct from (p_model,p_rate_bps,p_amount_minor,basis,p_from,p_until,btrim(p_reason));
  if found then return agreement; end if;
  if exists(select 1 from public.workspace_agency_agreements where agency_partner_id=p_agency
    and product_id is not distinct from p_product and daterange(effective_from,effective_until,'[)') && daterange(p_from,p_until,'[)')) then
    raise exception 'agency_agreement_overlaps';
  end if;
  insert into public.workspace_agency_agreements(agency_partner_id,product_id,compensation_model,rate_bps,amount_minor,currency,
    calculation_basis,effective_from,effective_until,reason,created_by)
  values(p_agency,p_product,p_model,p_rate_bps,p_amount_minor,p_currency,basis,p_from,p_until,btrim(p_reason),auth.uid())
  returning * into agreement;
  update public.workspace_agency_partners set updated_at=now() where id=p_agency;
  return agreement;
end;
$$;

create function public.workspace_end_agency_agreement(p_id uuid,p_until date)
returns public.workspace_agency_agreements language plpgsql security definer set search_path=public,pg_temp as $$
declare agreement public.workspace_agency_agreements;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  perform 1 from public.workspace_agency_partners a join public.workspace_agency_agreements g on g.agency_partner_id=a.id
    where g.id=p_id for update of a;
  if not found then raise exception 'agency_agreement_not_found'; end if;
  select * into agreement from public.workspace_agency_agreements where id=p_id;
  if p_until is not null and agreement.effective_until=p_until then return agreement; end if;
  if p_until is null or not isfinite(p_until) or p_until<=(now() at time zone 'Australia/Sydney')::date or
    p_until<=agreement.effective_from or (agreement.effective_until is not null and p_until>=agreement.effective_until) then
    raise exception 'invalid_agreement_end_date';
  end if;
  update public.workspace_agency_agreements set effective_until=p_until where id=p_id returning * into agreement;
  update public.workspace_agency_partners set updated_at=now() where id=agreement.agency_partner_id;
  return agreement;
end;
$$;

alter table public.crm_leads add column entry_agency_partner_id uuid references public.workspace_agency_partners(id),
  add column referral_reviewed_at timestamptz,add column referral_reviewed_by uuid;
alter table public.workspace_proposals add column referred_agency_id uuid references public.workspace_agency_partners(id),
  add column agency_attribution_snapshot jsonb;
alter table public.workspace_bookings add column agency_attribution_snapshot jsonb;

revoke insert,delete on public.crm_leads from public,anon,authenticated,service_role;

create function public.workspace_guard_lead_agency_review()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  if new.entry_agency_partner_id is distinct from old.entry_agency_partner_id or
    (current_user in ('authenticated','service_role') and
      (new.agency_partner_id,new.referral_reviewed_at,new.referral_reviewed_by)
      is distinct from (old.agency_partner_id,old.referral_reviewed_at,old.referral_reviewed_by)) then
    raise exception 'agency_attribution_requires_review';
  end if;
  return new;
end;
$$;
create trigger workspace_guard_lead_agency_review_write before update on public.crm_leads
for each row execute function public.workspace_guard_lead_agency_review();

create function public.workspace_capture_agency_referral()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare ref text;
begin
  if new.submission_id is not null then
    select lower(btrim(attribution->>'agency')) into ref from public.workspace_form_submissions where id=new.submission_id;
    new.agency_partner_id:=null;
    if ref ~ '^[a-z0-9][a-z0-9-]{0,63}$' then
      select id into new.agency_partner_id from public.workspace_agency_partners
      where lower(btrim(code))=ref and status='active';
    end if;
  end if;
  new.entry_agency_partner_id:=new.agency_partner_id;
  new.referral_reviewed_at:=null;
  new.referral_reviewed_by:=null;
  return new;
end;
$$;
create trigger workspace_capture_agency_referral_write before insert on public.crm_leads
for each row execute function public.workspace_capture_agency_referral();

create function public.workspace_review_lead_agency(p_lead uuid,p_agency uuid,p_reason text)
returns public.crm_leads language plpgsql security definer set search_path=public,pg_temp as $$
declare old_lead public.crm_leads; result public.crm_leads;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if coalesce(length(btrim(p_reason)),0) not between 5 and 300 then raise exception 'agency_review_reason_required'; end if;
  select * into old_lead from public.crm_leads where id=p_lead for update;
  if not found then raise exception 'lead_not_found'; end if;
  if p_agency is not null then
    perform 1 from public.workspace_agency_partners where id=p_agency and status='active' for share;
    if not found then raise exception 'agency_not_active'; end if;
  end if;
  if old_lead.agency_partner_id is not distinct from p_agency and old_lead.referral_reviewed_at is not null then return old_lead; end if;
  update public.crm_leads set agency_partner_id=p_agency,referral_reviewed_at=now(),referral_reviewed_by=auth.uid()
  where id=p_lead returning * into result;
  insert into public.workspace_audit_log(table_name,record_id,action,actor_id,before_state,after_state)
  values('crm_leads',p_lead,'agency_reviewed',auth.uid(),
    jsonb_build_object('agencyId',old_lead.agency_partner_id,'verifiedAt',old_lead.referral_reviewed_at),
    jsonb_build_object('agencyId',p_agency,'originalAgencyId',old_lead.entry_agency_partner_id,'reason',btrim(p_reason)));
  return result;
end;
$$;

create function public.workspace_capture_agency_terms()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare lead public.crm_leads; proposal public.workspace_proposals; attribution jsonb;
begin
  select * into lead from public.crm_leads where id=new.lead_id;
  attribution:=jsonb_build_object('entryAgencyId',lead.entry_agency_partner_id,'reviewedAt',lead.referral_reviewed_at,
    'reviewedBy',lead.referral_reviewed_by);
  if tg_table_name='workspace_proposals' then
    new.referred_agency_id:=lead.agency_partner_id;
  elsif new.accepted_proposal_id is not null then
    select * into proposal from public.workspace_proposals where id=new.accepted_proposal_id;
    if proposal.agency_attribution_snapshot is not null then
      new.agency_partner_id:=proposal.referred_agency_id;
      attribution:=proposal.agency_attribution_snapshot;
    else
      attribution:=jsonb_build_object('entryAgencyId',lead.entry_agency_partner_id);
    end if;
  end if;
  new.agency_attribution_snapshot:=attribution;
  return new;
end;
$$;
create trigger workspace_proposal_agency_snapshot before insert on public.workspace_proposals
for each row execute function public.workspace_capture_agency_terms();
create trigger workspace_booking_agency_attribution before insert on public.workspace_bookings
for each row execute function public.workspace_capture_agency_terms();

alter table public.workspace_agency_commissions
  add column snapshot_at timestamptz,
  add column snapshot_product_id uuid references public.workspace_products(id),
  add column agreement_id uuid references public.workspace_agency_agreements(id),
  add column compensation_model text,
  add column negotiated_bps integer,
  add column negotiated_amount_minor bigint,
  add column snapshot_currency char(3),
  add column eligible_passengers integer,
  add column calculation_basis text,
  add column basis_minor bigint,
  add column calculated_amount_minor bigint,
  add column review_reason text,
  add column cancellation_review_at timestamptz,
  add column refund_review_at timestamptz;
do $$
begin
  if exists(select 1 from public.workspace_agency_commissions c join public.workspace_bookings b on b.id=c.booking_id
    where c.agency_partner_id is distinct from b.agency_partner_id) then
    raise exception 'historical_compensation_agency_mismatch';
  end if;
end;
$$;
revoke update(status,paid_at) on public.workspace_agency_commissions from authenticated;
revoke insert,update,delete,truncate on public.workspace_agency_commissions from public,anon,authenticated,service_role;
revoke select on public.workspace_agency_commissions from service_role;
drop trigger workspace_agency_commissions_audit on public.workspace_agency_commissions;
create trigger workspace_agency_commissions_audit after insert or update on public.workspace_agency_commissions
for each row execute function public.workspace_audit_agency_row();

-- The existing booking commands still attempt to insert their historical
-- preview row. Deliberately suppress it until the booking is confirmed.
create function public.workspace_skip_provisional_compensation()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if not exists(select 1 from public.workspace_bookings where id=new.booking_id and status='confirmed') then return null; end if;
  return new;
end;
$$;
create trigger workspace_skip_provisional_compensation_write before insert on public.workspace_agency_commissions
for each row execute function public.workspace_skip_provisional_compensation();

create function public.workspace_snapshot_agency_compensation()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare
  agency public.workspace_agency_partners;
  agreement public.workspace_agency_agreements;
  model text; basis text; bps integer; fixed_minor bigint; booked_basis bigint; calculated numeric;
  reason text:='pending_review';
  snapshot_currency char(3):=new.currency;
  at_time timestamptz:=now();
  effective_day date;
begin
  if new.status='cancelled' and old.status<>'cancelled' then
    update public.workspace_agency_commissions set cancellation_review_at=at_time
    where booking_id=new.id and cancellation_review_at is null;
    return new;
  end if;
  if new.status<>'confirmed' or old.status='confirmed' or new.agency_partner_id is null then return new; end if;
  select * into agency from public.workspace_agency_partners where id=new.agency_partner_id for update;
  effective_day:=(clock_timestamp() at time zone 'Australia/Sydney')::date;
  if new.agency_attribution_snapshot->>'reviewedAt' is null or new.agency_attribution_snapshot->>'reviewedBy' is null then
    reason:='referral_unverified';
  elsif agency.status<>'active' then
    reason:='agency_not_active';
  else
    select * into agreement from public.workspace_agency_agreements
    where agency_partner_id=agency.id and (product_id is null or product_id=new.product_id)
      and effective_from<=effective_day and (effective_until is null or effective_until>effective_day)
    order by (product_id is not null) desc limit 1;
    if found then
      model:=agreement.compensation_model; basis:=agreement.calculation_basis; bps:=agreement.rate_bps;
      fixed_minor:=agreement.amount_minor; snapshot_currency:=agreement.currency;
    else
      model:=case when agency.default_commission_bps=0 then 'none' else 'percentage' end;
      basis:=case when model='none' then 'none' else 'pending_basis' end;
      bps:=agency.default_commission_bps;
    end if;
    if snapshot_currency<>new.currency then reason:='currency_mismatch';
    elsif model='none' then calculated:=0;
    elsif model='per_booking' then calculated:=fixed_minor;
    elsif model='per_passenger' then calculated:=fixed_minor::numeric*new.passenger_count;
    elsif basis='agreed_booking_total' then
      booked_basis:=new.agreed_price_minor;
      calculated:=floor(booked_basis::numeric*bps/10000);
    else reason:='calculation_basis_pending';
    end if;
    if calculated>9007199254740991 then calculated:=null; reason:='calculation_out_of_range'; end if;
  end if;
  insert into public.workspace_agency_commissions(booking_id,agency_partner_id,commission_bps,commissionable_amount_minor,currency,
    snapshot_at,snapshot_product_id,agreement_id,compensation_model,negotiated_bps,negotiated_amount_minor,snapshot_currency,
    eligible_passengers,calculation_basis,basis_minor,calculated_amount_minor,review_reason,refund_review_at)
  values(new.id,new.agency_partner_id,0,0,new.currency,at_time,new.product_id,agreement.id,model,bps,fixed_minor,snapshot_currency,
    new.passenger_count,basis,booked_basis,calculated,reason,
    case when exists(select 1 from public.workspace_refunds where booking_id=new.id and status in ('requested','approved','completed')) then at_time end)
  on conflict(booking_id) do update set
    snapshot_at=excluded.snapshot_at,snapshot_product_id=excluded.snapshot_product_id,agreement_id=excluded.agreement_id,
    compensation_model=excluded.compensation_model,negotiated_bps=excluded.negotiated_bps,
    negotiated_amount_minor=excluded.negotiated_amount_minor,snapshot_currency=excluded.snapshot_currency,
    eligible_passengers=excluded.eligible_passengers,calculation_basis=excluded.calculation_basis,basis_minor=excluded.basis_minor,
    calculated_amount_minor=excluded.calculated_amount_minor,review_reason=excluded.review_reason,
    refund_review_at=coalesce(workspace_agency_commissions.refund_review_at,excluded.refund_review_at)
  where workspace_agency_commissions.snapshot_at is null;
  return new;
end;
$$;
create trigger workspace_booking_agency_confirmation after update of status on public.workspace_bookings
for each row when(old.status is distinct from new.status) execute function public.workspace_snapshot_agency_compensation();

create function public.workspace_flag_agency_refund()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  if new.status in ('requested','approved','completed') then
    update public.workspace_agency_commissions set refund_review_at=now()
    where booking_id=new.booking_id and refund_review_at is null;
  end if;
  return new;
end;
$$;
create trigger workspace_agency_refund_review after insert or update of status on public.workspace_refunds
for each row execute function public.workspace_flag_agency_refund();

revoke execute on function public.workspace_guard_agency_identity(),public.workspace_audit_agency_row(),
  public.workspace_guard_lead_agency_review(),public.workspace_capture_agency_referral(),public.workspace_capture_agency_terms(),public.workspace_skip_provisional_compensation(),
  public.workspace_snapshot_agency_compensation(),public.workspace_flag_agency_refund() from public,anon,authenticated,service_role;
revoke all on function public.workspace_add_agency_agreement(uuid,uuid,text,integer,bigint,text,text,date,date,text),
  public.workspace_end_agency_agreement(uuid,date),public.workspace_review_lead_agency(uuid,uuid,text) from public,anon,service_role;
grant execute on function public.workspace_add_agency_agreement(uuid,uuid,text,integer,bigint,text,text,date,date,text),
  public.workspace_end_agency_agreement(uuid,date),public.workspace_review_lead_agency(uuid,uuid,text) to authenticated;

commit;
