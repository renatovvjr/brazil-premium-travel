\set ON_ERROR_STOP on
begin;

create function pg_temp.check_patch2(ok boolean, label text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAIL %',label; end if;
  raise notice 'PASS %',label;
end;
$$;

create function pg_temp.reject_patch2(command text, expected text, code text default 'P0001') returns void language plpgsql as $$
begin
  execute command;
  raise exception 'operation unexpectedly succeeded' using errcode = 'XX000';
exception when others then
  if sqlstate <> code or (expected is not null and sqlerrm <> expected) then raise; end if;
  raise notice 'PASS %',coalesce(expected,'permission denied');
end;
$$;

do $$
declare
  token text := replace(gen_random_uuid()::text,'-','');
  administrator uuid := gen_random_uuid();
  agent uuid := gen_random_uuid();
  customer uuid := gen_random_uuid();
  product uuid := gen_random_uuid();
  alternate uuid := gen_random_uuid();
  departure uuid := gen_random_uuid();
  other_departure uuid := gen_random_uuid();
  closed_departure uuid := gen_random_uuid();
  past_departure uuid := gen_random_uuid();
  planning uuid := gen_random_uuid();
  lead uuid := gen_random_uuid();
  agency uuid := gen_random_uuid();
  twin uuid := gen_random_uuid();
  solo uuid := gen_random_uuid();
  expired_offer uuid := gen_random_uuid();
  inactive_offer uuid := gen_random_uuid();
  other_offer uuid := gen_random_uuid();
  expiry_test uuid := gen_random_uuid();
  offer_submission uuid := gen_random_uuid();
  legacy_fixture boolean := false;
  legacy_lead uuid := gen_random_uuid();
begin
  insert into auth.users(id,email,aud,role) values
    (administrator,token||'-admin@example.invalid','authenticated','authenticated'),
    (agent,token||'-agent@example.invalid','authenticated','authenticated');
  update public.profiles set role = 'admin' where id = administrator;
  insert into public.crm_customers(id,display_name) values(customer,'Synthetic canonical traveller');
  insert into public.workspace_agency_partners(id,code,legal_name) values(agency,'patch2-'||token,'Synthetic agency');
  insert into public.workspace_products(id,code,name,category) values
    (product,'patch2-'||token,'Synthetic main product','carnaval'),
    (alternate,'patch2-alt-'||token,'Synthetic alternative','signature');
  insert into public.workspace_departures(id,product_id,code,starts_on,ends_on,capacity,status) values
    (departure,product,'patch2-main-'||token,current_date+30,current_date+37,6,'open'),
    (other_departure,alternate,'patch2-other-'||token,current_date+30,current_date+37,5,'open'),
    (closed_departure,product,'patch2-closed-'||token,current_date+32,current_date+39,6,'closed'),
    (past_departure,product,'patch2-past-'||token,current_date-40,current_date-30,6,'open'),
    (planning,product,'patch2-plan-'||token,null,null,null,'planning');
  insert into public.workspace_offers(id,departure_id,code,currency,price_minor,pricing_basis,status,valid_until) values
    (twin,departure,'patch2-twin-'||token,'AUD',123456,'per person, twin share','active',null),
    (solo,departure,'patch2-solo-'||token,'AUD',154321,'per person, solo','active',null),
    (expired_offer,departure,'patch2-expired-'||token,'AUD',100,'per booking','active',now()-interval '1 day'),
    (inactive_offer,departure,'patch2-draft-'||token,'AUD',200,'per booking','draft',null),
    (other_offer,other_departure,'patch2-elsewhere-'||token,'AUD',300,'per booking','active',null);
  insert into public.workspace_form_submissions(id,form_type,product_id,departure_id,customer_id,payload,attribution)
  values(offer_submission,'carnaval_enquiry',product,departure,customer,'{"fullName":"Synthetic original name"}',
    jsonb_build_object('agency','patch2-'||token));
  insert into public.crm_leads(id,customer_id,product_id,departure_id,submission_id,follow_up_at,agency_partner_id)
  values(lead,customer,product,departure,offer_submission,'2032-01-06T02:00:00Z',agency);
  insert into public.crm_interactions(lead_id,customer_id,interaction_type,summary)
  values(lead,customer,'note','Synthetic existing interaction');
  insert into public.workspace_proposals(id,lead_id,product_id,departure_id,status,valid_until,sent_at,quoted_price_minor,
    passenger_count,pricing_basis,departure_snapshot)
  values(expiry_test,lead,product,departure,'sent',now()-interval '1 second',now()-interval '1 day',300,2,'per booking',
    jsonb_build_object('starts_on',current_date+30,'ends_on',current_date+37));

  if to_regclass('public.workspace_legacy_crm_imports') is null and to_regclass('public.leads') is null
    and to_regclass('public.luxury_applications') is null then
    create table public.workspace_legacy_crm_imports(lead_id uuid,source_id text,source_table text,source_created_at timestamptz);
    create table public.leads(id uuid, full_name text, first_name text, last_name text);
    create table public.luxury_applications(id uuid,full_name text);
    insert into public.crm_leads(id,customer_id,product_id) values(legacy_lead,customer,product);
    insert into public.leads values(legacy_lead,null,'Synthetic','Legacy name');
    insert into public.workspace_legacy_crm_imports values(legacy_lead,legacy_lead::text,'leads','2026-01-03T00:00:00Z');
    legacy_fixture := true;
  end if;
  perform set_config('patch2.fixture',jsonb_build_object(
    'token',token,'admin',administrator,'agent',agent,'customer',customer,'agency',agency,
    'product',product,'alternate',alternate,'departure',departure,'other',other_departure,'closed',closed_departure,'past',past_departure,
    'planning',planning,'lead',lead,'twin',twin,'solo',solo,'expired_offer',expired_offer,'inactive_offer',inactive_offer,
    'other_offer',other_offer,'expiry_test',expiry_test,'legacy',legacy_lead,'legacy_fixture',legacy_fixture)::text,true);
end;
$$;

create function pg_temp.try_quote(p_departure_key text default 'departure', p_product_key text default 'product',
  p_party integer default 2, p_basis text default 'per booking', p_offer_key text default null, p_price bigint default 300,
  p_currency text default 'AUD', p_alternative text default null, p_override text default null, p_expiry date default date '2032-01-20')
returns public.workspace_proposals language sql as $$
  select public.workspace_create_proposal((f->>'lead')::uuid,(f->>p_product_key)::uuid,(f->>p_departure_key)::uuid,
    p_party,p_expiry,p_basis,gen_random_uuid(),(f->>p_offer_key)::uuid,p_price,p_currency,
    p_alternative_reason=>p_alternative,p_override_reason=>p_override)
  from (select current_setting('patch2.fixture')::jsonb f) row_data
$$;

set local role anon;
select pg_temp.reject_patch2('select * from public.workspace_legacy_enquiry_identity()',null,'42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub',current_setting('patch2.fixture')::jsonb->>'agent',true) is not null;
select pg_temp.reject_patch2('select * from public.workspace_legacy_enquiry_identity()','access_denied');
select pg_temp.reject_patch2('select pg_temp.try_quote()','access_denied');
select pg_temp.reject_patch2('select public.workspace_change_proposal_status(null,''sent'')','access_denied');
select pg_temp.reject_patch2('select public.workspace_convert_accepted_proposal(null)','access_denied');
select set_config('request.jwt.claim.sub',current_setting('patch2.fixture')::jsonb->>'admin',true) is not null;
select pg_temp.reject_patch2('update public.workspace_proposals set quoted_price_minor = 1 where false',null,'42501');
select pg_temp.reject_patch2('insert into public.workspace_proposals(quoted_price_minor) values(1)',null,'42501');

do $$
declare
  f jsonb := current_setting('patch2.fixture')::jsonb;
  proposal public.workspace_proposals;
  second_proposal public.workspace_proposals;
  revision public.workspace_proposals;
  booking public.workspace_bookings;
  alternative_booking public.workspace_bookings;
  request uuid := gen_random_uuid();
  outbox_count bigint;
begin
  if (f->>'legacy_fixture')::boolean then
    perform pg_temp.check_patch2(exists(select 1 from public.workspace_legacy_enquiry_identity()
      where id = (f->>'legacy')::uuid and submitted_name = 'Synthetic Legacy name' and received_at = '2026-01-03T00:00:00Z'),
      'legacy identity reads only mapped original name and date');
  end if;
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_departure_key=>''other'')','proposal_departure_incompatible');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_departure_key=>''closed'')','proposal_departure_unavailable');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_departure_key=>''past'')','proposal_departure_unavailable');
  perform pg_temp.reject_patch2(format('update public.workspace_departures set ends_on=null where id=%L',f->>'departure'),
    'open_departure_requires_dates_and_capacity');
  perform pg_temp.reject_patch2(format('update public.workspace_offers set currency=''USD'' where id=%L',f->>'twin'),
    'catalogue_offer_requires_aud');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_party=>7)','proposal_departure_unavailable');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_departure_key=>''other'',p_product_key=>''alternate'')',
    'proposal_alternative_requires_explicit_reason');
  second_proposal := pg_temp.try_quote(p_departure_key=>'other',p_product_key=>'alternate',p_alternative=>'Synthetic explicit alternative');
  perform pg_temp.check_patch2(second_proposal.product_id = (f->>'alternate')::uuid and
    second_proposal.enquiry_product_id = (f->>'product')::uuid,'alternative product preserves the original enquiry product');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''other_offer'')','proposal_offer_incompatible');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''expired_offer'')','proposal_offer_unavailable');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''inactive_offer'')','proposal_offer_unavailable');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''twin'')','proposal_offer_basis_mismatch');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''twin'',p_party=>1,p_basis=>''per person, twin share'')',
    'proposal_pricing_occupancy_incompatible');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''solo'',p_basis=>''per person, solo'')',
    'proposal_pricing_occupancy_incompatible');
  proposal := pg_temp.try_quote(p_offer_key=>'solo',p_party=>1,p_basis=>'per person, solo',p_price=>null);
  perform pg_temp.check_patch2(proposal.quoted_price_minor=154321 and proposal.price_per_passenger_minor=154321,'configured solo offer');
  proposal := pg_temp.try_quote(p_party=>1,p_basis=>'per person, solo',p_price=>170000);
  perform pg_temp.check_patch2(proposal.quoted_price_minor=170000 and proposal.offer_id is null,'explicit solo quote');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_price=>-1)','invalid_proposal_quote');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_price=>null)','invalid_proposal_quote');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_party=>0)','invalid_proposal_passenger_count');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_party=>100)','invalid_proposal_passenger_count');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_currency=>''USD'')','proposal_currency_requires_aud');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_expiry=>current_date-2)','invalid_proposal_expiry');
  perform pg_temp.reject_patch2('select pg_temp.try_quote(p_offer_key=>''twin'',p_basis=>''per person, twin share'',p_price=>120000)',
    'proposal_override_requires_reason');
  proposal := pg_temp.try_quote(p_offer_key=>'twin',p_basis=>'per person, twin share',p_price=>120000,p_override=>'Synthetic approval');
  perform pg_temp.check_patch2(proposal.suggested_total_minor=246912 and proposal.quoted_price_minor=240000 and
    proposal.price_override_reason='Synthetic approval','explicit override keeps suggested and agreed totals');

  proposal := public.workspace_create_proposal((f->>'lead')::uuid,(f->>'product')::uuid,(f->>'departure')::uuid,2,
    '2032-01-20','per person, twin share',request,(f->>'twin')::uuid);
  perform pg_temp.check_patch2(proposal.valid_until='2032-01-20T13:00:00Z' and proposal.quoted_price_minor=246912
    and proposal.price_per_passenger_minor=123456 and proposal.status='draft','Sydney summer midnight and two-passenger prefill');
  revision := pg_temp.try_quote(p_expiry=>'2032-07-20');
  perform pg_temp.check_patch2(revision.valid_until='2032-07-20T14:00:00Z','Sydney winter midnight');
  perform pg_temp.check_patch2(proposal.id=(public.workspace_create_proposal((f->>'lead')::uuid,(f->>'product')::uuid,
    (f->>'departure')::uuid,2,'2032-01-20','per person, twin share',request,(f->>'twin')::uuid)).id,'idempotent proposal creation');
  perform pg_temp.reject_patch2(format('select public.workspace_change_proposal_status(%L,''accepted'')',proposal.id),'invalid_proposal_transition');
  perform pg_temp.reject_patch2(format('select public.workspace_change_proposal_status(%L,''expired'')',proposal.id),'proposal_not_expired');
  perform pg_temp.reject_patch2(format('select public.workspace_convert_accepted_proposal(%L)',proposal.id),'proposal_not_accepted');
  perform pg_temp.reject_patch2(format('select public.workspace_change_proposal_status(%L,''accepted'')',f->>'expiry_test'),'proposal_expired');
  perform pg_temp.check_patch2((public.workspace_change_proposal_status((f->>'expiry_test')::uuid,'expired')).status='expired','record expiry');
  revision := public.workspace_create_proposal((f->>'lead')::uuid,(f->>'product')::uuid,(f->>'departure')::uuid,2,
    '2032-01-20','per booking',gen_random_uuid(),p_quote_price_minor=>300,
    p_revises_id=>(f->>'expiry_test')::uuid,p_revision_reason=>'Synthetic renewal');
  perform pg_temp.check_patch2(revision.revises_proposal_id=(f->>'expiry_test')::uuid and revision.status='draft','explicit renewing revision');
  perform pg_temp.check_patch2((public.workspace_change_proposal_status(revision.id,'cancelled')).status='cancelled','draft cancellation');
  perform pg_temp.check_patch2((public.workspace_change_proposal_status(second_proposal.id,'sent')).sent_at is not null
    and (public.workspace_change_proposal_status(second_proposal.id,'declined')).status='declined','manual send and decline');
  perform public.workspace_change_proposal_status(proposal.id,'sent');
  update public.workspace_offers set price_minor=200000 where id=(f->>'twin')::uuid;
  perform public.workspace_change_proposal_status(proposal.id,'accepted');
  perform pg_temp.check_patch2((public.workspace_change_proposal_status(proposal.id,'accepted')).quoted_price_minor=246912
    and (select count(*) from public.workspace_audit_log where record_id=proposal.id and table_name='workspace_proposals')=3,
    'issued quote survives offer edits and acceptance replay has one audit entry');
  select count(*) into outbox_count from public.workspace_email_outbox_events;
  booking := public.workspace_convert_accepted_proposal(proposal.id);
  perform pg_temp.check_patch2(booking.id=(public.workspace_convert_accepted_proposal(proposal.id)).id
    and booking.status='provisional' and booking.currency='AUD' and booking.passenger_count=2
    and booking.customer_id=(f->>'customer')::uuid and booking.lead_id=(f->>'lead')::uuid
    and booking.product_id=(f->>'product')::uuid and booking.departure_id=(f->>'departure')::uuid
    and booking.agency_partner_id=(f->>'agency')::uuid and booking.accepted_proposal_id=proposal.id
    and booking.agreed_price_minor=246912 and booking.quoted_offer_snapshot=proposal.offer_snapshot,
    'conversion and retries keep accepted terms, agency and single provisional booking');
  perform pg_temp.check_patch2((select count(*) from public.workspace_booking_passengers where booking_id=booking.id)=1
    and not exists(select 1 from public.workspace_payments where booking_id=booking.id)
    and (select count(*) from public.workspace_booking_price_snapshots where booking_id=booking.id and agreed_price_minor=246912)=1
    and (select count(*) from public.workspace_email_outbox_events)=outbox_count,
    'conversion adds only the initial passenger and queues no email or payment');
  perform pg_temp.reject_patch2(format('select public.workspace_create_booking(%L,246912,2,gen_random_uuid())',f->>'lead'),'active_booking_exists');
  perform pg_temp.reject_patch2(format('select public.workspace_confirm_booking(%L)',booking.id),'passenger_count_mismatch');
  perform pg_temp.reject_patch2(format('select public.workspace_assign_booking_departure(%L,%L)',booking.id,f->>'planning'),
    'accepted_proposal_booking_terms_locked');
  second_proposal := pg_temp.try_quote(p_departure_key=>'other',p_product_key=>'alternate',p_alternative=>'Synthetic accepted alternative');
  perform public.workspace_change_proposal_status(second_proposal.id,'sent');
  perform public.workspace_change_proposal_status(second_proposal.id,'accepted');
  perform pg_temp.reject_patch2(format('select public.workspace_convert_accepted_proposal(%L)',second_proposal.id),'active_booking_exists');
  perform public.workspace_cancel_booking(booking.id,'Synthetic alternative reconciliation');
  perform pg_temp.check_patch2(booking.id=(public.workspace_convert_accepted_proposal(proposal.id)).id,
    'repeated conversion returns the original booking after cancellation');
  alternative_booking := public.workspace_convert_accepted_proposal(second_proposal.id);
  perform pg_temp.check_patch2(alternative_booking.product_id=(f->>'alternate')::uuid
    and alternative_booking.departure_id=(f->>'other')::uuid and alternative_booking.lead_id=booking.lead_id,
    'accepted alternative carries its own product and departure into the provisional booking');
  perform pg_temp.check_patch2(exists(select 1 from public.crm_leads l join public.crm_customers c on c.id=l.customer_id
    join public.workspace_form_submissions s on s.id=l.submission_id where l.id=booking.lead_id
    and l.product_id=(f->>'product')::uuid and l.follow_up_at='2032-01-06T02:00:00Z'
    and c.display_name='Synthetic canonical traveller' and s.payload->>'fullName'='Synthetic original name')
    and exists(select 1 from public.crm_interactions where lead_id=booking.lead_id and summary='Synthetic existing interaction'),
    'customer, enquiry, interaction and follow-up remain intact');
end;
$$;
reset role;

set local role service_role;
select pg_temp.reject_patch2('select public.workspace_convert_accepted_proposal(null)',null,'42501');
do $$
declare f jsonb := current_setting('patch2.fixture')::jsonb; result jsonb; token text := f->>'token';
begin
  result := public.workspace_submit_enquiry('carnaval_enquiry','patch2-'||token,
    jsonb_build_object('fullName','Synthetic availability enquiry','email',token||'-intake@example.invalid','travellers',2),
    '{}',token||'-available','hash',token,'Patch 2 tests','staging');
  perform pg_temp.check_patch2((select departure_id from public.workspace_form_submissions
    where reference=result->>'submissionReference') = (f->>'departure')::uuid,'intake skips past, closed and non-Signature planning departures');
  result := public.workspace_submit_enquiry('carnaval_enquiry','patch2-'||token,
    jsonb_build_object('fullName','Synthetic waitlist enquiry','email',token||'-wait@example.invalid','travellers',7),
    '{}',token||'-unavailable','hash',token,'Patch 2 tests','staging');
  perform pg_temp.check_patch2(exists(select 1 from public.workspace_form_submissions where reference=result->>'submissionReference'
    and departure_id is null),'intake preserves enquiry when no departure has enough places');
  result := public.workspace_submit_enquiry('signature_application','signature-journey',
    jsonb_build_object('fullName','Synthetic planning enquiry','email',token||'-planning@example.invalid'),
    '{}',token||'-planning','hash',token,'Patch 2 tests','staging');
  perform pg_temp.check_patch2(exists(select 1 from public.workspace_form_submissions s join public.workspace_departures d on d.id=s.departure_id
    where s.reference=result->>'submissionReference' and d.status='planning'),'Signature planning intake remains available');
end;
$$;
reset role;
rollback;
