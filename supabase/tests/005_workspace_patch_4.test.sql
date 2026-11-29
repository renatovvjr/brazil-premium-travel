\set ON_ERROR_STOP on
begin;
create function pg_temp.check_terms(ok boolean,label text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAIL %',label; end if;
  raise notice 'PASS %',label;
end;
$$;
create function pg_temp.reject_terms(statement text,expected_code text,expected_error text default null)
returns void language plpgsql as $$
begin
  execute statement;
  raise exception 'unexpected success' using errcode='XX000';
exception when others then
  if sqlstate<>expected_code or (expected_error is not null and sqlerrm<>expected_error) then raise; end if;
  raise notice 'PASS rejected %',coalesce(expected_error,expected_code);
end;
$$;
do $$
declare
  token text:=replace(gen_random_uuid()::text,'-','');
  administrator uuid:=gen_random_uuid(); agent uuid:=gen_random_uuid();
  agency uuid:=gen_random_uuid(); legacy uuid:=gen_random_uuid(); inactive uuid:=gen_random_uuid();
  product uuid:=gen_random_uuid(); other_product uuid:=gen_random_uuid(); departure uuid:=gen_random_uuid();
  other_departure uuid:=gen_random_uuid(); customer uuid:=gen_random_uuid();
  legacy_lead uuid:=gen_random_uuid(); default_lead uuid:=gen_random_uuid(); unverified_lead uuid:=gen_random_uuid();
  percentage_lead uuid:=gen_random_uuid(); zero_lead uuid:=gen_random_uuid(); inactive_lead uuid:=gen_random_uuid();
begin
  insert into auth.users(id,email,aud,role) values
    (administrator,token||'-admin@example.invalid','authenticated','authenticated'),
    (agent,token||'-agent@example.invalid','authenticated','authenticated');
  update public.profiles set role='admin' where id=administrator;
  insert into public.workspace_agency_partners(id,code,legal_name,default_commission_bps,status) values
    (agency,'  A-'||upper(token)||'  ','Synthetic current agency',0,'active'),
    (legacy,'legacy-'||token,'Synthetic historical agency',850,'active'),
    (inactive,'inactive-'||token,'Synthetic inactive agency',0,'inactive');
  insert into public.workspace_products(id,code,name,category) values
    (product,'p-'||token,'Synthetic tour','carnaval'),(other_product,'other-'||token,'Synthetic alternative','custom');
  insert into public.workspace_departures(id,product_id,code,starts_on,ends_on,capacity,status) values
    (departure,product,'p-'||token,current_date+30,current_date+37,20,'open'),
    (other_departure,other_product,'other-'||token,current_date+31,current_date+38,20,'open');
  insert into public.crm_customers(id,display_name) values(customer,'Synthetic booking contact');
  insert into public.crm_leads(id,customer_id,product_id,departure_id,agency_partner_id) values
    (legacy_lead,customer,product,departure,legacy),(default_lead,customer,other_product,other_departure,agency),
    (unverified_lead,customer,product,departure,agency),(percentage_lead,customer,other_product,other_departure,legacy),
    (zero_lead,customer,product,departure,legacy),(inactive_lead,customer,product,departure,inactive);
  perform set_config('patch4.fixture',jsonb_build_object(
    'token',token,'admin',administrator,'agent',agent,'agency',agency,'legacy',legacy,'inactive',inactive,
    'product',product,'other_product',other_product,'departure',departure,'legacy_lead',legacy_lead,'default_lead',default_lead,
    'unverified_lead',unverified_lead,'percentage_lead',percentage_lead,'zero_lead',zero_lead,'inactive_lead',inactive_lead)::text,true);
end;
$$;

set local role service_role;
select pg_temp.reject_terms('select * from public.workspace_agency_agreements','42501');
select pg_temp.reject_terms('select * from public.workspace_agency_commissions','42501');
do $$
declare f jsonb:=current_setting('patch4.fixture')::jsonb; token text:=f->>'token'; inbound jsonb; unassigned jsonb; lid uuid;
begin
  inbound:=public.workspace_submit_enquiry('carnaval_enquiry','p-'||token,
    jsonb_build_object('fullName','Synthetic submitted traveller','email',token||'@example.invalid','travellers',2),
    jsonb_build_object('agency',' A-'||upper(token)),token||'-referral','first',token,'synthetic','staging');
  unassigned:=public.workspace_submit_enquiry('carnaval_enquiry','p-'||token,
    jsonb_build_object('fullName','Synthetic submitted traveller','email',token||'@example.invalid','travellers',2),
    jsonb_build_object('agency','inactive-'||token),token||'-inactive','second',token,'synthetic','staging');
  select l.id into lid from public.crm_leads l join public.workspace_form_submissions s on s.id=l.submission_id
  where s.reference=inbound->>'submissionReference' and l.entry_agency_partner_id=(f->>'agency')::uuid and l.referral_reviewed_at is null;
  perform pg_temp.check_terms(lid is not null,'normalized active public referral captured without verification');
  perform pg_temp.check_terms(exists(select 1 from public.crm_leads l join public.workspace_form_submissions s on s.id=l.submission_id
    where s.reference=unassigned->>'submissionReference' and l.agency_partner_id is null),'inactive public referral is ignored');
  perform set_config('patch4.lead',lid::text,true);
end;
$$;
reset role;

set local role anon;
select pg_temp.reject_terms('select * from public.workspace_agency_agreements','42501');
select pg_temp.reject_terms('select * from public.workspace_agency_commissions','42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub',current_setting('patch4.fixture')::jsonb->>'agent',true) is not null;
select pg_temp.check_terms(not exists(select 1 from public.workspace_agency_agreements)
  and not exists(select 1 from public.workspace_agency_commissions),'non-admin agreement and compensation reads blocked');
select pg_temp.reject_terms('select public.workspace_add_agency_agreement(null,null,null,null,null,null,null,null,null,null)','P0001','access_denied');
select pg_temp.reject_terms('select public.workspace_review_lead_agency(null,null,null)','P0001','access_denied');
select set_config('request.jwt.claim.sub',current_setting('patch4.fixture')::jsonb->>'admin',true) is not null;
select pg_temp.reject_terms('update public.workspace_agency_commissions set status=''paid'' where false','42501');
select pg_temp.reject_terms('insert into public.workspace_agency_agreements default values','42501');

create function pg_temp.agreement(p_model text,p_agency text default 'agency',p_product text default null,
  p_rate integer default null,p_amount bigint default null,p_currency text default 'AUD',p_basis text default null,
  p_offset integer default -15,p_end integer default null)
returns public.workspace_agency_agreements language sql as $$
  select public.workspace_add_agency_agreement((f->>p_agency)::uuid,(f->>p_product)::uuid,p_model,p_rate,p_amount,
    p_currency,p_basis,((now() at time zone 'Australia/Sydney')::date)+p_offset,
    ((now() at time zone 'Australia/Sydney')::date)+p_end,'Synthetic negotiated reference')
  from (select current_setting('patch4.fixture')::jsonb f) data
$$;
create function pg_temp.confirm_agency(p_lead uuid,party integer default 1)
returns public.workspace_bookings language plpgsql as $$
declare booking public.workspace_bookings;
begin
  booking:=public.workspace_create_booking(p_lead,10001,party,gen_random_uuid());
  perform pg_temp.check_terms(not exists(select 1 from public.workspace_agency_commissions where booking_id=booking.id),
    'provisional booking creates no compensation');
  for i in 2..party loop
    perform public.workspace_add_booking_passenger(booking.id,'Synthetic second passenger',gen_random_uuid());
  end loop;
  booking:=public.workspace_confirm_booking(booking.id);
  return booking;
end;
$$;

do $$
declare
  f jsonb:=current_setting('patch4.fixture')::jsonb;
  lead uuid:=current_setting('patch4.lead')::uuid;
  agency uuid:=(f->>'agency')::uuid; legacy uuid:=(f->>'legacy')::uuid;
  today date:=(now() at time zone 'Australia/Sydney')::date;
  base public.workspace_agency_agreements; specific public.workspace_agency_agreements;
  quote public.workspace_proposals; booking public.workspace_bookings; other public.workspace_bookings;
  estimate public.workspace_agency_commissions; refund public.workspace_refunds;
begin
  perform pg_temp.reject_terms(format('insert into public.workspace_agency_partners(code,legal_name) values(%L,''Duplicate'')',
    'A-'||upper(f->>'token')),'23505');
  perform pg_temp.reject_terms(format('update public.workspace_agency_partners set default_commission_bps=5 where id=%L',agency),
    'P0001','agency_code_and_legacy_rate_immutable');
  perform pg_temp.reject_terms(format('update public.crm_leads set agency_partner_id=%L where id=%L',legacy,lead),
    'P0001','agency_attribution_requires_review');
  perform pg_temp.reject_terms(format('select public.workspace_review_lead_agency(%L,%L,''synthetic evidence'')',lead,f->>'inactive'),'P0001','agency_not_active');
  perform pg_temp.reject_terms('select pg_temp.agreement(''per_booking'',p_agency=>''inactive'',p_amount=>10)','P0001','agency_not_active');
  perform pg_temp.reject_terms('select pg_temp.agreement(''percentage'',p_rate=>10001)','P0001','invalid_percentage_agreement');
  perform pg_temp.reject_terms('select pg_temp.agreement(''per_booking'',p_amount=>-1)','P0001','invalid_fixed_agreement');
  perform pg_temp.reject_terms('select pg_temp.agreement(''per_booking'',p_amount=>100,p_currency=>''USD'')','P0001','agency_agreement_requires_aud');
  base:=pg_temp.agreement('per_booking',p_amount=>17000);
  specific:=pg_temp.agreement('per_passenger',p_product=>'product',p_amount=>3500);
  perform pg_temp.agreement('per_passenger',p_product=>'product',p_amount=>70000,p_offset=>-30,p_end=>-15);
  perform pg_temp.reject_terms('select pg_temp.agreement(''per_booking'',p_amount=>100,p_offset=>1)','P0001','agency_agreement_overlaps');
  perform pg_temp.check_terms(base.id=(pg_temp.agreement('per_booking',p_amount=>17000)).id,'exact agreement retries are idempotent');
  perform public.workspace_review_lead_agency(lead,agency,'Synthetic referral evidence');
  quote:=public.workspace_create_proposal(lead,(f->>'product')::uuid,(f->>'departure')::uuid,2,today+15,
    'per booking',gen_random_uuid(),p_quote_price_minor=>170000);
  perform public.workspace_change_proposal_status(quote.id,'sent');
  perform public.workspace_change_proposal_status(quote.id,'accepted');
  perform public.workspace_review_lead_agency(lead,legacy,'Synthetic later referral reassignment');
  perform pg_temp.check_terms((select entry_agency_partner_id from public.crm_leads where id=lead)=agency
    and (select referred_agency_id from public.workspace_proposals where id=quote.id)=agency,'original referral and quote association retained');
  booking:=public.workspace_convert_accepted_proposal(quote.id);
  perform pg_temp.check_terms(booking.agency_partner_id=agency and booking.id=(public.workspace_convert_accepted_proposal(quote.id)).id
    and not exists(select 1 from public.workspace_agency_commissions where booking_id=booking.id),
    'accepted proposal conversion preserves the reviewed agency and creates no compensation');
  perform public.workspace_add_booking_passenger(booking.id,'Synthetic other traveller',gen_random_uuid());
  perform public.workspace_confirm_booking_and_notify(booking.id,true);
  perform public.workspace_confirm_booking_and_notify(booking.id,true);
  select * into estimate from public.workspace_agency_commissions where booking_id=booking.id;
  perform pg_temp.check_terms(estimate.agreement_id=specific.id and estimate.calculated_amount_minor=7000 and
    estimate.eligible_passengers=2 and estimate.snapshot_product_id=booking.product_id and estimate.status='estimated' and estimate.paid_at is null,
    'confirmation snapshots product agreement once with two passenger units and no payable status');
  perform pg_temp.check_terms((select count(*) from public.workspace_email_outbox_events
    where deduplication_key=booking.id::text||':booking_confirmation')=1,'integrated enquiry through confirmation queues one transactional event');
  perform public.workspace_end_agency_agreement(specific.id,today+4);
  perform pg_temp.agreement('per_passenger',p_product=>'product',p_amount=>9999,p_offset=>4);
  perform pg_temp.check_terms((select calculated_amount_minor from public.workspace_agency_commissions where booking_id=booking.id)=7000,
    'future agreement changes preserve confirmed terms');
  perform public.workspace_record_manual_payment(booking.id,(f->>'token')||'-deposit',40000,'bank_transfer',
    p_confirm_received=>true,p_transaction_reference=>(f->>'token')||'-bank');
  refund:=public.workspace_record_refund(booking.id,(f->>'token')||'-refund',40000,'Synthetic refund');
  perform pg_temp.check_terms((select net_received_minor from public.workspace_booking_financial_summary where booking_id=booking.id)=40000,
    'pending refund leaves partial receipts intact');
  perform public.workspace_complete_refund(refund.id);
  perform public.workspace_cancel_booking(booking.id,'Synthetic cancellation');
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=booking.id
    and refund_review_at is not null and cancellation_review_at is not null and calculated_amount_minor=7000 and status='estimated'),
    'refund and cancellation flag review and preserve the compensation snapshot');

  perform public.workspace_review_lead_agency((f->>'default_lead')::uuid,agency,'Synthetic default verification');
  other:=pg_temp.confirm_agency((f->>'default_lead')::uuid,2);
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=other.id
    and agreement_id=base.id and calculated_amount_minor=17000),'default fixed per booking applies once to two passengers');
  other:=pg_temp.confirm_agency((f->>'unverified_lead')::uuid);
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=other.id
    and review_reason='referral_unverified' and calculated_amount_minor is null and paid_at is null),'unverified referral only creates a review record');
  perform public.workspace_review_lead_agency((f->>'legacy_lead')::uuid,legacy,'Synthetic legacy verification');
  other:=pg_temp.confirm_agency((f->>'legacy_lead')::uuid);
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=other.id
    and negotiated_bps=850 and review_reason='calculation_basis_pending' and calculated_amount_minor is null),
    'legacy rate preserved and unspecified percentage basis stays pending');
  perform pg_temp.agreement('percentage','legacy','other_product',p_rate=>750,p_basis=>'agreed_booking_total');
  perform public.workspace_review_lead_agency((f->>'percentage_lead')::uuid,legacy,'Synthetic percentage verification');
  other:=pg_temp.confirm_agency((f->>'percentage_lead')::uuid);
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=other.id
    and negotiated_bps=750 and basis_minor=10001 and calculated_amount_minor=750 and status='estimated'),
    'explicit percentage basis uses integer minor units without creating obligation');
  perform pg_temp.agreement('none','legacy','product');
  perform public.workspace_review_lead_agency((f->>'zero_lead')::uuid,legacy,'Synthetic zero verification');
  other:=pg_temp.confirm_agency((f->>'zero_lead')::uuid);
  perform pg_temp.check_terms(exists(select 1 from public.workspace_agency_commissions where booking_id=other.id
    and compensation_model='none' and calculated_amount_minor=0 and paid_at is null),'no compensation is recorded as zero');
end;
$$;
reset role;
rollback;
