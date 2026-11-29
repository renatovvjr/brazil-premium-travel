\set ON_ERROR_STOP on
begin;

create function pg_temp.assert_patch1(ok boolean, label text) returns void
language plpgsql as $$
begin
  if ok is not true then raise exception 'FAIL %', label; end if;
  raise notice 'PASS %', label;
end;
$$;

create function pg_temp.expect_patch1_error(command text, expected_state text, expected_message text default null)
returns void language plpgsql as $$
begin
  execute command;
  raise exception 'statement unexpectedly succeeded' using errcode = 'XX000';
exception when others then
  if sqlstate <> expected_state or (expected_message is not null and sqlerrm <> expected_message) then raise; end if;
  raise notice 'PASS %', coalesce(expected_message, 'permission denied');
end;
$$;

do $$
declare
  token text := replace(gen_random_uuid()::text, '-', '');
  administrator uuid := gen_random_uuid();
  agent uuid := gen_random_uuid();
  customer uuid;
  product uuid;
  other_product uuid;
  departure uuid;
  planning_departure uuid;
  other_departure uuid;
  missing_capacity uuid;
  lead_a uuid;
  lead_b uuid;
  lead_c uuid;
  incompatible uuid;
begin
  insert into auth.users(id, email, aud, role) values
    (administrator, token || '-admin@example.invalid', 'authenticated', 'authenticated'),
    (agent, token || '-agent@example.invalid', 'authenticated', 'authenticated');
  update public.profiles set role = 'admin' where id = administrator;
  insert into public.crm_customers(display_name) values ('Synthetic Patch 1 traveller') returning id into customer;
  insert into public.crm_customer_contact_points(customer_id,kind,value,normalized_value)
  values (customer,'email',token || '@example.invalid',token || '@example.invalid');
  insert into public.workspace_products(code,name,category) values ('patch1-'||token,'Synthetic Patch 1','custom') returning id into product;
  insert into public.workspace_products(code,name,category) values ('patch1-other-'||token,'Synthetic other','custom') returning id into other_product;
  insert into public.workspace_departures(product_id,code,starts_on,ends_on,capacity,status)
  values (product,'patch1-open-'||token,current_date + 30,current_date + 35,2,'open') returning id into departure;
  insert into public.workspace_departures(product_id,code,starts_on,capacity,status)
  values (product,'patch1-planning-'||token,current_date + 30,2,'planning') returning id into planning_departure;
  -- This one fixture represents an already-existing open departure with no capacity.
  if exists (select 1 from pg_trigger where tgrelid = 'public.workspace_departures'::regclass
    and tgname = 'workspace_departure_catalogue_guard') then
    alter table public.workspace_departures disable trigger workspace_departure_catalogue_guard;
  end if;
  insert into public.workspace_departures(product_id,code,starts_on,ends_on,status)
  values (product,'patch1-no-capacity-'||token,current_date + 30,current_date + 35,'open') returning id into missing_capacity;
  if exists (select 1 from pg_trigger where tgrelid = 'public.workspace_departures'::regclass
    and tgname = 'workspace_departure_catalogue_guard') then
    alter table public.workspace_departures enable trigger workspace_departure_catalogue_guard;
  end if;
  insert into public.workspace_departures(product_id,code,starts_on,ends_on,capacity,status)
  values (other_product,'patch1-other-'||token,current_date + 30,current_date + 35,2,'open') returning id into other_departure;
  insert into public.crm_leads(customer_id,product_id,departure_id) values (customer,product,planning_departure) returning id into lead_a;
  insert into public.crm_leads(customer_id,product_id,departure_id) values (customer,product,departure) returning id into lead_b;
  insert into public.crm_leads(customer_id,product_id) values (customer,product) returning id into lead_c;
  -- Model a historical inconsistency without mutating any pre-existing row.
  insert into public.workspace_bookings(customer_id,product_id,departure_id,status,agreed_price_minor,passenger_count)
  values (customer,product,other_departure,'provisional',1000,1) returning id into incompatible;
  insert into public.workspace_booking_passengers(booking_id,display_name) values (incompatible,'Synthetic traveller');
  perform set_config('patch1.fixture',jsonb_build_object('admin',administrator,'agent',agent,'customer',customer,
    'departure',departure,'other_departure',other_departure,'missing_capacity',missing_capacity,
    'lead_a',lead_a,'lead_b',lead_b,'lead_c',lead_c,'incompatible',incompatible,'token',token)::text,true);
end;
$$;

set local role anon;
select pg_temp.expect_patch1_error('select id from public.crm_customers limit 0','42501');
select pg_temp.expect_patch1_error('select id from public.workspace_bookings limit 0','42501');
select pg_temp.expect_patch1_error('select id from public.workspace_payments limit 0','42501');
select pg_temp.expect_patch1_error('select id from public.workspace_agency_partners limit 0','42501');
select pg_temp.expect_patch1_error('select public.workspace_confirm_booking(null)','42501');
reset role;

set local role authenticated;
select set_config('request.jwt.claim.sub',current_setting('patch1.fixture')::jsonb->>'agent',true) is not null;
select pg_temp.assert_patch1(not exists(select 1 from public.crm_customers)
  and not exists(select 1 from public.workspace_bookings)
  and not exists(select 1 from public.workspace_payments)
  and not exists(select 1 from public.workspace_refunds)
  and not exists(select 1 from public.workspace_agency_partners),'non-admin private reads are empty');
select pg_temp.expect_patch1_error('select public.workspace_confirm_booking(null)','P0001','access_denied');
select pg_temp.expect_patch1_error('truncate public.workspace_email_outbox_events','42501');
select pg_temp.expect_patch1_error('insert into public.crm_customers(display_name) values (''Synthetic forbidden'')','42501');
select pg_temp.expect_patch1_error('insert into public.workspace_agency_partners(code,legal_name) values (''patch1-forbidden'',''Synthetic forbidden'')','42501');

select set_config('request.jwt.claim.sub',current_setting('patch1.fixture')::jsonb->>'admin',true) is not null;
select pg_temp.assert_patch1(public.workspace_is_admin() and exists (
  select 1 from public.crm_customers where id = (current_setting('patch1.fixture')::jsonb->>'customer')::uuid
),'administrator access');
select pg_temp.expect_patch1_error('update public.workspace_bookings set currency = ''USD'' where false','42501');
select pg_temp.expect_patch1_error('insert into public.workspace_booking_passengers(booking_id,display_name) values (null,''Synthetic'')','42501');
select pg_temp.expect_patch1_error('update public.workspace_payments set status = ''processor_verified'' where false','42501');
select pg_temp.expect_patch1_error('update public.workspace_refunds set amount_minor = 42 where false','42501');
select pg_temp.expect_patch1_error('delete from public.workspace_booking_price_snapshots where false','42501');

do $$
declare
  fixture jsonb := current_setting('patch1.fixture')::jsonb;
  booking_a public.workspace_bookings;
  booking_b public.workspace_bookings;
  booking_c public.workspace_bookings;
  first_payment public.workspace_payments;
  pending_payment public.workspace_payments;
  excess_pending public.workspace_payments;
  refund public.workspace_refunds;
  finance public.workspace_booking_financial_summary;
  booking_request uuid := gen_random_uuid();
  passenger_request uuid := gen_random_uuid();
  token text := fixture->>'token';
begin
  booking_a := public.workspace_create_booking((fixture->>'lead_a')::uuid,10000,2,booking_request);
  booking_b := public.workspace_create_booking((fixture->>'lead_b')::uuid,10000,1,gen_random_uuid());
  booking_c := public.workspace_create_booking((fixture->>'lead_c')::uuid,10000,1,gen_random_uuid());
  perform pg_temp.assert_patch1(booking_a.status = 'provisional' and booking_a.currency = 'AUD' and booking_a.id =
    (public.workspace_create_booking((fixture->>'lead_a')::uuid,10000,2,booking_request)).id,'idempotent booking creation');
  perform pg_temp.assert_patch1((select count(*) from public.workspace_booking_price_snapshots where booking_id = booking_a.id) = 1,
    'one booking creation snapshot');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',booking_a.id),'P0001','passenger_count_mismatch');
  perform public.workspace_add_booking_passenger(booking_a.id,'Synthetic second traveller',passenger_request);
  perform pg_temp.assert_patch1((public.workspace_add_booking_passenger(booking_a.id,'Synthetic second traveller',passenger_request)).id =
    passenger_request,'idempotent passenger addition');
  perform pg_temp.expect_patch1_error(format('select public.workspace_add_booking_passenger(%L,%L,%L)',
    booking_a.id,'Synthetic extra traveller',gen_random_uuid()),'P0001','passenger_count_limit');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',booking_a.id),'P0001','departure_not_saleable');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',fixture->>'incompatible'),
    'P0001','booking_departure_product_mismatch');
  perform pg_temp.expect_patch1_error(format('select public.workspace_assign_booking_departure(%L,%L)',booking_a.id,fixture->>'other_departure'),
    'P0001','booking_departure_product_mismatch');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',booking_c.id),'P0001','booking_departure_required');
  perform public.workspace_assign_booking_departure(booking_c.id,(fixture->>'missing_capacity')::uuid);
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',booking_c.id),'P0001','departure_capacity_unavailable');
  perform public.workspace_assign_booking_departure(booking_a.id,(fixture->>'departure')::uuid);
  perform pg_temp.assert_patch1((public.workspace_confirm_booking_and_notify(booking_a.id,true)).status = 'confirmed'
    and (public.workspace_confirm_booking_and_notify(booking_a.id,true)).status = 'confirmed','idempotent confirmation');
  perform pg_temp.assert_patch1((select count(*) from public.workspace_email_outbox_events
    where deduplication_key = booking_a.id::text || ':booking_confirmation') = 1,'confirmation email queues once');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_booking(%L)',booking_b.id),'P0001','departure_capacity_unavailable');
  perform pg_temp.expect_patch1_error(format('update public.workspace_departures set capacity = 1 where id = %L',fixture->>'departure'),
    'P0001','capacity_below_occupancy');
  perform pg_temp.expect_patch1_error(format('select public.workspace_add_booking_passenger(%L,%L,%L)',
    booking_a.id,'Synthetic late traveller',gen_random_uuid()),'P0001','passenger_changes_closed');

  first_payment := public.workspace_record_manual_payment(booking_a.id,token||'-installment 1',4000,'bank_transfer',
    p_confirm_received=>true,p_transaction_reference=>token||'-bank-01');
  perform pg_temp.assert_patch1(first_payment.status = 'manual_confirmed' and first_payment.source = 'manual','manual receipt is distinct from processor verification');
  perform pg_temp.assert_patch1(first_payment.id = (public.workspace_record_manual_payment(booking_a.id,
    ' '||upper(token)||'-INSTALLMENT  1 ',4000,'bank_transfer',p_confirm_received=>true,p_transaction_reference=>upper(token)||'-BANK-01')).id
    and first_payment.id = (public.workspace_record_manual_payment(booking_a.id,token||'-new-label',4000,'bank_transfer',
      p_confirm_received=>true,p_transaction_reference=>token||'-bank-01')).id,'payment replay by normalized reference and transaction ID');
  perform pg_temp.expect_patch1_error(format('select public.workspace_record_manual_payment(%L,%L,5000,''bank_transfer'',p_confirm_received=>true,p_transaction_reference=>%L)',
    booking_a.id,token||'-different-amount',token||'-bank-01'),'P0001','payment_reference_conflict');
  perform pg_temp.expect_patch1_error(format('select public.workspace_record_manual_payment(%L,%L,6001,''cash'')',booking_a.id,token||'-excess'),
    'P0001','payment_exceeds_outstanding');
  perform pg_temp.expect_patch1_error(format('select public.workspace_record_manual_payment(%L,%L,1,''cash'',p_confirm_received=>true)',
    booking_a.id,token||'-no-evidence'),'P0001','transaction_reference_required');
  pending_payment := public.workspace_record_manual_payment(booking_a.id,token||'-installment-2',4000,'bank_transfer');
  excess_pending := public.workspace_record_manual_payment(booking_a.id,token||'-uncollected',3000,'bank_transfer');
  select * into finance from public.workspace_booking_financial_summary where booking_id = booking_a.id;
  perform pg_temp.assert_patch1(finance.payments_minor = 4000 and finance.outstanding_minor = 6000,'partial payment balance excludes pending payments');
  perform pg_temp.assert_patch1((public.workspace_confirm_manual_payment(pending_payment.id,token||'-bank-02')).status = 'manual_confirmed'
    and (public.workspace_confirm_manual_payment(pending_payment.id,token||'-bank-02')).id = pending_payment.id,
    'legitimate equal instalments and idempotent received confirmation');
  select * into finance from public.workspace_booking_financial_summary where booking_id = booking_a.id;
  perform pg_temp.assert_patch1(finance.payments_minor = 8000 and finance.outstanding_minor = 2000,'received instalments reconcile');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_manual_payment(%L,%L)',excess_pending.id,token||'-bank-excess'),
    'P0001','payment_exceeds_outstanding');
  perform pg_temp.expect_patch1_error(format('select public.workspace_cancel_booking(%L,''synthetic cancellation'')',booking_a.id),
    'P0001','reconcile_received_funds_before_cancellation');

  refund := public.workspace_record_refund(booking_a.id,token||'-refund',6000,'Synthetic refund');
  perform pg_temp.assert_patch1((public.workspace_record_refund(booking_a.id,upper(token)||'-REFUND',6000,'Synthetic refund')).id = refund.id,
    'idempotent refund request');
  perform pg_temp.expect_patch1_error(format('select public.workspace_record_refund(%L,%L,2001,''Synthetic excess'')',booking_a.id,token||'-excess-refund'),
    'P0001','refund_exceeds_unallocated_receipts');
  select * into finance from public.workspace_booking_financial_summary where booking_id = booking_a.id;
  perform pg_temp.assert_patch1(finance.refunds_minor = 0 and finance.net_received_minor = 8000,'requested refunds leave received balance intact');
  perform pg_temp.assert_patch1((public.workspace_complete_refund(refund.id)).status = 'completed'
    and (public.workspace_complete_refund(refund.id)).status = 'completed','idempotent refund completion');
  perform pg_temp.assert_patch1((select count(*) from public.workspace_refund_audit where refund_id = refund.id) = 2,
    'one refund creation and one completion audit');
  perform public.workspace_record_refund(booking_a.id,token||'-refund-remainder',2000,'Synthetic remainder',p_completed=>true);
  pending_payment := public.workspace_record_manual_payment(booking_a.id,token||'-prior-pending',1000,'cash');
  booking_a := public.workspace_cancel_booking(booking_a.id,'synthetic cancellation');
  perform pg_temp.assert_patch1((public.workspace_cancel_booking(booking_a.id,'synthetic cancellation')).status = 'cancelled'
    and (public.workspace_create_booking((fixture->>'lead_a')::uuid,10000,2,booking_request)).id = booking_a.id,
    'cancellation and stale create retries are idempotent');
  perform pg_temp.assert_patch1((public.workspace_confirm_booking_and_notify(booking_b.id,false)).status = 'confirmed',
    'cancellation releases capacity and provisional bookings do not reserve it');
  perform pg_temp.assert_patch1((public.workspace_confirm_booking_and_notify(booking_b.id,true)).status = 'confirmed'
    and not exists (select 1 from public.workspace_email_outbox_events where deduplication_key = booking_b.id::text || ':booking_confirmation'),
    'confirmation replay preserves the original notification choice');
  perform pg_temp.expect_patch1_error(format('select public.workspace_record_manual_payment(%L,%L,1000,''cash'')',booking_a.id,token||'-after'),
    'P0001','booking_payment_collection_closed');
  perform pg_temp.expect_patch1_error(format('select public.workspace_confirm_manual_payment(%L,%L)',pending_payment.id,token||'-receipt'),
    'P0001','pre_cancellation_receipt_date_required');
  perform public.workspace_confirm_manual_payment(pending_payment.id,token||'-receipt',booking_a.cancelled_at - interval '1 minute');
  select * into finance from public.workspace_booking_financial_summary where booking_id = booking_a.id;
  perform pg_temp.assert_patch1(finance.net_received_minor = 1000 and finance.outstanding_minor = 0
    and finance.payments_minor = 9000 and finance.refunds_minor = 8000,'cancelled booking can reconcile an earlier receipt without reopening collection');
  perform public.workspace_record_refund(booking_a.id,token||'-cancelled-refund',1000,'Synthetic reconciliation',
    p_payment_id=>pending_payment.id,p_completed=>true);
  perform set_config('patch1.booking',booking_a.id::text,true);
end;
$$;
reset role;

select pg_temp.expect_patch1_error(format(
  'insert into public.workspace_payments(booking_id,reference,amount_minor,currency,payment_method) values (%L,%L,1,''USD'',''cash'')',
  current_setting('patch1.booking'),'WRONG-'||gen_random_uuid()),'P0001','ledger_currency_mismatch');
select pg_temp.expect_patch1_error(format('update public.workspace_bookings set currency = ''USD'' where id = %L',
  current_setting('patch1.booking')),'P0001','booking_currency_has_ledger');

set local role service_role;
select pg_temp.expect_patch1_error('select public.workspace_confirm_booking(null)','42501');
select pg_temp.expect_patch1_error('update public.workspace_bookings set status = ''confirmed'' where false','42501');
select pg_temp.expect_patch1_error('update public.workspace_payments set status = ''processor_verified'' where false','42501');
select pg_temp.expect_patch1_error('delete from public.workspace_payment_audit where false','42501');
select pg_temp.expect_patch1_error('delete from public.workspace_refund_audit where false','42501');
select pg_temp.expect_patch1_error('update public.workspace_email_outbox_events set status = ''sent'' where false','42501');
select pg_temp.expect_patch1_error('select public.workspace_intake_submit(null,null,null,null,null,null,null,null,null)','42501');
select pg_temp.expect_patch1_error('select public.workspace_submit_enquiry(null,null,null,null,null,null,null,null,''production'')',
  'P0001','intake_ip_required');

do $$
declare
  token text := current_setting('patch1.fixture')::jsonb->>'token';
  payload jsonb := jsonb_build_object('fullName','Synthetic enquiry','email',token||'-intake@example.invalid');
  first_result jsonb;
  retry_result jsonb;
begin
  first_result := public.workspace_submit_enquiry('signature_application','signature-journey',payload,'{}',token,'hash',token,'Patch 1 SQL test','staging');
  retry_result := public.workspace_submit_enquiry('signature_application','signature-journey',payload,'{}',token,'hash',token,'Patch 1 SQL test','staging');
  perform pg_temp.assert_patch1(first_result->>'submissionReference' = retry_result->>'submissionReference'
    and (retry_result->>'replayed')::boolean,'service-role public intake and idempotent replay');
end;
$$;
reset role;
rollback;
