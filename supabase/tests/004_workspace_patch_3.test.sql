\set ON_ERROR_STOP on
begin;
create function pg_temp.check_marketing(result boolean,label text) returns void language plpgsql as $$
begin
  if result is not true then raise exception 'FAIL %',label; end if;
  raise notice 'PASS %',label;
end;
$$;
create function pg_temp.reject_marketing(statement text,expected_code text,expected_error text default null)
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
  tag text := replace(gen_random_uuid()::text,'-','');
  administrator uuid := gen_random_uuid();
  agent uuid := gen_random_uuid();
  campaign uuid := gen_random_uuid();
begin
  insert into auth.users(id,email,aud,role) values
    (administrator,tag||'-admin@example.invalid','authenticated','authenticated'),
    (agent,tag||'-agent@example.invalid','authenticated','authenticated');
  update public.profiles set role='admin' where id=administrator;
  insert into public.workspace_marketing_campaigns(id,code,name,channel,status,utm_source,utm_medium,utm_campaign)
  values(campaign,'  M-'||upper(tag)||'  ','Synthetic campaign','instagram','active','Instagram','social','Summer Sun');
  perform set_config('patch3.fixture',jsonb_build_object('tag',tag,'admin',administrator,'agent',agent,'campaign',campaign)::text,true);
end;
$$;
set local role anon;
select pg_temp.reject_marketing('select * from public.workspace_marketing_campaigns','42501');
select pg_temp.reject_marketing('select * from public.crm_marketing_eligibility','42501');
reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub',current_setting('patch3.fixture')::jsonb->>'agent',true) is not null;
select pg_temp.check_marketing(not exists(select 1 from public.workspace_marketing_campaigns),'non-admin campaign reads denied by RLS');
select pg_temp.reject_marketing('select public.workspace_suppress_marketing_contact(null,null,null)','P0001','access_denied');
select pg_temp.reject_marketing('select public.workspace_record_marketing_withdrawal(null,null,null)','P0001','access_denied');
reset role;
set local role service_role;
do $$
declare
 f jsonb:=current_setting('patch3.fixture')::jsonb;
 tag text:=f->>'tag';
 payload jsonb:=jsonb_build_object('fullName','Synthetic marketing enquiry','email',tag||'@example.invalid');
 first_result jsonb;
 second_result jsonb;
 customer uuid;
begin
 first_result:=public.workspace_submit_enquiry('signature_application','signature-journey',payload,
   jsonb_build_object('source','INSTAGRAM','medium','SOCIAL','campaign','summer sun','campaignCode','  M-'||upper(tag),
     'firstTouch',jsonb_build_object('kind','direct','landingPath','/')),
   tag||'-01','hash-one',tag,'synthetic','staging');
 second_result:=public.workspace_submit_enquiry('signature_application','signature-journey',payload,
   jsonb_build_object('source','email','kind','campaign'),tag||'-02','hash-two',tag,'synthetic','staging');
 select customer_id into customer from public.workspace_form_submissions where reference=first_result->>'submissionReference';
 perform pg_temp.check_marketing(first_result->>'submissionReference'<>second_result->>'submissionReference'
   and customer=(select customer_id from public.workspace_form_submissions where reference=second_result->>'submissionReference'),
   'returning visitor creates independent enquiries for the same customer');
 perform pg_temp.check_marketing(exists(select 1 from public.crm_leads l join public.workspace_form_submissions s on s.id=l.submission_id
   where s.reference=first_result->>'submissionReference' and s.attribution->'firstTouch'->>'kind'='direct'
   and l.marketing_campaign_id=(f->>'campaign')::uuid and l.utm_source='INSTAGRAM'),'stable normalized campaign match and original touch preserved');
 perform pg_temp.check_marketing(not exists(select 1 from public.crm_marketing_consent_events where customer_id=customer),
   'an enquiry creates no marketing consent');
 perform set_config('patch3.customer',customer::text,true);
end;
$$;
reset role;

insert into public.crm_customer_contact_points(customer_id,kind,value,normalized_value)
values(current_setting('patch3.customer')::uuid,'phone','+61 400 123 456','+61400123456');
insert into public.crm_marketing_consent_events(customer_id,channel,action,source,evidence,occurred_at)
select c.customer_id,ch.channel,'granted','customer_verified',
  jsonb_build_object('reference','synthetic-opt-in','contactPointId',c.id,
    'contactHash',encode(sha256(convert_to(c.normalized_value,'UTF8')),'hex')),now()-interval '1 minute'
from public.crm_customer_contact_points c
cross join lateral unnest(case when c.kind='email' then array['email'] else array['sms','whatsapp'] end) ch(channel)
where c.customer_id=current_setting('patch3.customer')::uuid and ch.channel<>'sms';
insert into public.crm_marketing_consent_events(customer_id,channel,action,source)
values(current_setting('patch3.customer')::uuid,'sms','granted','admin_workspace');

set local role authenticated;
select set_config('request.jwt.claim.sub',current_setting('patch3.fixture')::jsonb->>'admin',true) is not null;
select pg_temp.reject_marketing('insert into public.crm_marketing_consent_events(customer_id,channel,action,source) values(null,''email'',''granted'',''admin_workspace'')','42501');
select pg_temp.reject_marketing('insert into public.crm_marketing_suppressions(contact_kind,normalized_value,reason) values(''phone'',''+61400123456'',''synthetic'')','42501');
select pg_temp.reject_marketing('select public.workspace_suppress_marketing_contact(''phone'',''0400123456'',''synthetic'')','P0001','invalid_suppression_contact_or_reason');
select pg_temp.reject_marketing('select public.workspace_suppress_marketing_contact(''email'',''bad@@address'',''synthetic'')','P0001','invalid_suppression_contact_or_reason');
do $$
declare
 f jsonb:=current_setting('patch3.fixture')::jsonb;
 tag text:=f->>'tag';
 customer uuid:=current_setting('patch3.customer')::uuid;
 suppression public.crm_marketing_suppressions;
 event public.crm_marketing_consent_events;
begin
 perform pg_temp.check_marketing((select code from public.workspace_marketing_campaigns where id=(f->>'campaign')::uuid)='m-'||tag,
   'campaign code normalized at insert');
 perform pg_temp.reject_marketing(format('insert into public.workspace_marketing_campaigns(code,name,channel) values(%L,''Duplicate'',''social'')',
   'm-'||tag),'23505');
 perform pg_temp.reject_marketing(format('update public.workspace_marketing_campaigns set code=''different'' where id=%L',f->>'campaign'),
   'P0001','campaign_code_immutable');
 update public.workspace_marketing_campaigns set utm_campaign='Renamed alias' where id=(f->>'campaign')::uuid;
 perform pg_temp.check_marketing((select count(*) from public.crm_leads where customer_id=customer and
   marketing_campaign_id=(f->>'campaign')::uuid)=1,'editing campaign metadata preserves historical links');
 perform pg_temp.reject_marketing(format('update public.crm_leads set utm_source=''changed'' where customer_id=%L',customer),'P0001','enquiry_attribution_immutable');
 perform pg_temp.check_marketing((select count(*) from public.crm_marketing_eligibility where customer_id=customer and eligible)=2
   and exists(select 1 from public.crm_marketing_eligibility where customer_id=customer and channel='sms' and latest_consent is null and not eligible),
   'verified opt-in is channel and contact specific; historical unsupported grant is unknown');
 suppression:=public.workspace_suppress_marketing_contact('phone','0061 (400) 123-456','Synthetic suppression');
 perform pg_temp.check_marketing(suppression.id=(public.workspace_suppress_marketing_contact('phone','+61400123456','Different retry text')).id
   and suppression.normalized_value='+61400123456','normalized suppression replay returns same item');
 perform pg_temp.check_marketing(exists(select 1 from public.crm_marketing_eligibility where customer_id=customer and channel='whatsapp'
   and latest_consent='granted' and suppressed and not eligible),'contact suppression overrides verified consent');
 perform public.workspace_lift_marketing_suppression(suppression.id);
 perform public.workspace_lift_marketing_suppression(suppression.id);
 perform pg_temp.check_marketing((select count(*) from public.workspace_audit_log where record_id=suppression.id)=2,
   'suppression add and lift audited once each');
 event:=public.workspace_record_marketing_withdrawal(customer,'whatsapp','synthetic-customer-request');
 perform pg_temp.check_marketing(event.id=(public.workspace_record_marketing_withdrawal(customer,'whatsapp','synthetic-customer-request')).id
   and event.recorded_by=(f->>'admin')::uuid,'withdrawal carries independent evidence and actor');
 perform pg_temp.check_marketing(exists(select 1 from public.crm_marketing_eligibility where customer_id=customer and channel='whatsapp'
   and latest_consent='withdrawn' and not eligible and not suppressed)
   and exists(select 1 from public.crm_marketing_eligibility where customer_id=customer and channel='email' and eligible),
   'withdrawal only affects the requested channel');
 perform pg_temp.check_marketing((select count(*) from public.workspace_email_outbox_events e join public.workspace_form_submissions s
   on s.id=e.submission_id where s.customer_id=customer)=4,'transactional outbox remains separate from promotional eligibility');
end;
$$;
reset role;
rollback;
