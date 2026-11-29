-- Owner-operated read-only inventory. Rows returned are investigation scope only.
begin read only;
set local statement_timeout = '30s';

select 'CBT-4D409CD3CD' lookup,count(*) matches from public.workspace_bookings where reference='CBT-4D409CD3CD'
union all select 'teste0001',count(*) from public.workspace_agency_partners where lower(btrim(code))='teste0001'
union all select 'carna2027',count(*) from public.workspace_marketing_campaigns where lower(btrim(code))='carna2027';

with
parameters as (
  select 'CBT-4D409CD3CD'::text booking_reference,'teste0001'::text agency_code,'carna2027'::text campaign_code,
    array[]::text[] verified_enquiry_references,
    array[]::uuid[] verified_customer_ids
),
root_booking as (select b.* from public.workspace_bookings b,parameters p where b.reference=p.booking_reference),
root_agency as (select a.id,a.status from public.workspace_agency_partners a,parameters p where lower(btrim(a.code))=p.agency_code),
root_campaign as (select c.id,c.status from public.workspace_marketing_campaigns c,parameters p where lower(btrim(c.code))=p.campaign_code),
root_submission as (
  select s.id,s.customer_id from public.workspace_form_submissions s,parameters p where s.reference=any(p.verified_enquiry_references)
),
lead_scope as (
  select distinct l.*,case
    when l.submission_id in (select id from root_submission) then 'verified enquiry reference'
    when l.id in (select lead_id from root_booking) then 'named booking relationship'
    when l.agency_partner_id in (select id from root_agency) then 'named agency relationship'
    when (to_jsonb(l)->>'entry_agency_partner_id')::uuid in (select id from root_agency) then 'original agency relationship'
    when l.marketing_campaign_id in (select id from root_campaign) then 'named campaign relationship'
    else 'other enquiry of explicitly supplied customer'
  end provenance
  from public.crm_leads l,parameters p
  where l.submission_id in (select id from root_submission) or l.id in (select lead_id from root_booking)
    or l.agency_partner_id in (select id from root_agency)
    or (to_jsonb(l)->>'entry_agency_partner_id')::uuid in (select id from root_agency)
    or l.marketing_campaign_id in (select id from root_campaign) or l.customer_id=any(p.verified_customer_ids)
),
customer_scope as (
  select customer_id id from lead_scope union select customer_id from root_submission
  union select customer_id from root_booking union select unnest(verified_customer_ids) from parameters
),
submission_scope as (
  select id from root_submission union select submission_id from lead_scope where submission_id is not null
),
booking_scope as (
  select b.id,b.status,b.reference from public.workspace_bookings b
  where b.id in(select id from root_booking) or b.lead_id in(select id from lead_scope) or b.agency_partner_id in(select id from root_agency)
),
proposal_scope as (
  select p.id,p.status,p.reference from public.workspace_proposals p
  where p.lead_id in(select id from lead_scope) or (to_jsonb(p)->>'referred_agency_id')::uuid in(select id from root_agency)
    or p.id in (select b.accepted_proposal_id from public.workspace_bookings b join booking_scope s on s.id=b.id)
),
contact_scope as (
  select id,kind,normalized_value from public.crm_customer_contact_points where customer_id in(select id from customer_scope)
),
records as (
  select 'booking lookup' kind,b.id::text record_id,b.status detail,'exact reference' provenance from root_booking b
  union all select 'agency lookup',id::text,status,'exact normalized code' from root_agency
  union all select 'campaign lookup',id::text,status,'exact normalized code' from root_campaign
  union all select 'lead',id::text,status,provenance from lead_scope
  union all select 'customer',c.id::text,
    (select count(*) from public.crm_leads l where l.customer_id=c.id and l.id not in(select id from lead_scope))||' other lead(s)',
    'check shared customer before action' from public.crm_customers c where c.id in(select id from customer_scope)
  union all select 'submission',s.id::text,s.reference,s.form_type from public.workspace_form_submissions s where s.id in(select id from submission_scope)
  union all select 'contact point',c.id::text,c.kind,'related customer' from contact_scope c
  union all select 'lead status history',id::text,to_status,'related lead' from public.crm_lead_status_history
    where lead_id in(select id from lead_scope)
  union all select 'follow-up',id::text,follow_up_at::text,'related lead' from lead_scope where follow_up_at is not null
  union all select 'interaction',i.id::text,i.interaction_type,'related lead or customer' from public.crm_interactions i
    where i.lead_id in(select id from lead_scope) or i.customer_id in(select id from customer_scope)
  union all select 'proposal',id::text,status,reference from proposal_scope
  union all select 'booking',id::text,status,reference from booking_scope
  union all select 'passenger',p.id::text,p.passenger_type,'related booking' from public.workspace_booking_passengers p
    where p.booking_id in(select id from booking_scope)
  union all select 'booking quote snapshot',p.id::text,p.source,'related booking' from public.workspace_booking_price_snapshots p
    where p.booking_id in(select id from booking_scope)
  union all select 'payment',p.id::text,p.status,'retain ledger evidence' from public.workspace_payments p
    where p.booking_id in(select id from booking_scope)
  union all select 'refund',r.id::text,r.status,'retain ledger evidence' from public.workspace_refunds r
    where r.booking_id in(select id from booking_scope)
  union all select 'compensation',c.id::text,c.status,'related booking or agency' from public.workspace_agency_commissions c
    where c.booking_id in(select id from booking_scope) or c.agency_partner_id in(select id from root_agency)
  union all select 'consent',c.id::text,c.channel||':'||c.action,'related customer' from public.crm_marketing_consent_events c
    where c.customer_id in(select id from customer_scope)
  union all select 'suppression',s.id::text,case when s.lifted_at is null then 'active' else 'lifted' end,'matching stored contact key'
    from public.crm_marketing_suppressions s where exists(select 1 from contact_scope c where c.kind=s.contact_kind and (
      c.normalized_value=s.normalized_value or
      case when c.kind='phone' then regexp_replace(regexp_replace(c.normalized_value,'[ .()-]','','g'),'^00','+')
        =regexp_replace(regexp_replace(s.normalized_value,'[ .()-]','','g'),'^00','+')
      else lower(btrim(c.normalized_value))=lower(btrim(s.normalized_value)) end))
  union all select 'outbox',e.id::text,e.status,'related submission or booking confirmation' from public.workspace_email_outbox_events e
    where e.submission_id in(select id from submission_scope)
      or exists(select 1 from booking_scope b where e.deduplication_key=b.id::text||':booking_confirmation')
  union all select 'intake replay key',k.id::text,'present','related submission' from public.workspace_idempotency_keys k
    where k.submission_id in(select id from submission_scope)
)
select kind,record_id,detail,provenance,count(*) over(partition by kind) inventory_count
from records order by kind,record_id;

-- After resolving candidate UUIDs above, add only those exact IDs to these
-- arrays. Record audit identifiers and dependencies without showing payloads.
with targets as (
  select array[]::uuid[] audited_record_ids,array[]::uuid[] payment_ids,array[]::uuid[] refund_ids,array[]::uuid[] agency_ids
)
select 'workspace audit' kind,a.id::text,a.table_name subject from public.workspace_audit_log a,targets t
where a.record_id=any(t.audited_record_ids)
union all select 'payment audit',a.id::text,'payment' from public.workspace_payment_audit a,targets t where a.payment_id=any(t.payment_ids)
union all select 'refund audit',a.id::text,'refund' from public.workspace_refund_audit a,targets t where a.refund_id=any(t.refund_ids)
order by 1,2;

-- If Patch 4 is already applied, additionally run the query below with the
-- reviewed agency IDs. The agreement table does not exist on old releases.
-- select id,agency_partner_id,product_id,effective_from,effective_until
-- from public.workspace_agency_agreements
-- where agency_partner_id=any(array[]::uuid[]) order by agency_partner_id,effective_from;
rollback;
