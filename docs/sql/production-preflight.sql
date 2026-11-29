-- Owner-operated. Verify the Supabase project ref in the dashboard first.
begin read only;
set local statement_timeout = '30s';

select version,name from supabase_migrations.schema_migrations order by version;
select n.nspname,p.proname,pg_get_function_identity_arguments(p.oid) arguments,
  pg_get_userbyid(p.proowner) owner,p.prosecdef security_definer,
  has_function_privilege('anon',p.oid,'EXECUTE') anonymous,
  has_function_privilege('authenticated',p.oid,'EXECUTE') authenticated,
  has_function_privilege('service_role',p.oid,'EXECUTE') service_role
from pg_proc p join pg_namespace n on n.oid=p.pronamespace
where n.nspname='public' and p.proname ~ '^(workspace_|crm_)' order by p.proname,arguments;

select c.relname,c.relkind,c.relrowsecurity rls,c.relforcerowsecurity force_rls,pg_get_userbyid(c.relowner) owner,
  role_name,has_table_privilege(role_name,c.oid,'SELECT') can_read,
  has_table_privilege(role_name,c.oid,'INSERT') can_insert,has_table_privilege(role_name,c.oid,'UPDATE') can_update,
  has_table_privilege(role_name,c.oid,'DELETE') can_delete,has_table_privilege(role_name,c.oid,'TRUNCATE') can_truncate
from pg_class c join pg_namespace n on n.oid=c.relnamespace
cross join unnest(array['anon','authenticated','service_role']) r(role_name)
where n.nspname='public' and c.relkind in ('r','v','p')
  and (c.relname ~ '^(workspace_|crm_)' or c.relname in ('profiles','leads','luxury_applications'))
order by c.relname,role_name;

select table_name,column_name,grantee,privilege_type from information_schema.column_privileges
where table_schema='public' and grantee in ('anon','authenticated','service_role')
  and table_name in ('workspace_agency_commissions','workspace_bookings','workspace_payments','workspace_refunds','profiles')
  and privilege_type in ('INSERT','UPDATE') order by table_name,grantee,column_name;

select tablename,policyname,roles,cmd,qual,with_check from pg_policies
where schemaname='public' and (tablename ~ '^(workspace_|crm_)' or tablename in ('profiles','leads','luxury_applications'))
order by tablename,policyname;
select table_name,column_name,data_type from information_schema.columns where table_schema='public'
  and table_name in ('leads','luxury_applications','workspace_legacy_crm_imports') order by table_name,ordinal_position;

select p.code,p.name,p.status product_status,d.code departure_code,d.starts_on,d.ends_on,d.capacity,
  d.status departure_status,coalesce((
    select sum(b.passenger_count) from public.workspace_bookings b
    where b.departure_id=d.id and b.status in ('confirmed','completed')
  ),0) occupied,
  o.code offer_code,o.currency,o.price_minor,o.pricing_basis,o.valid_from,o.valid_until,o.status offer_status
from public.workspace_products p left join public.workspace_departures d on d.product_id=p.id
left join public.workspace_offers o on o.departure_id=d.id order by p.code,d.starts_on,o.code;

select finding,records from (
  select 'proposal_departure_product_mismatch' finding,count(*) records
  from public.workspace_proposals p join public.workspace_departures d on d.id=p.departure_id where d.product_id<>p.product_id
  union all select 'proposal_offer_departure_mismatch',count(*) from public.workspace_proposals p
    join public.workspace_offers o on o.id=p.offer_id where o.departure_id is distinct from p.departure_id
  union all select 'old_proposals_without_snapshot',count(*) from public.workspace_proposals p
    where to_jsonb(p)->>'departure_snapshot' is null
  union all select 'duplicate_accepted_proposal_link_groups',count(*) from (
    select accepted_proposal_id from public.workspace_bookings where accepted_proposal_id is not null group by 1 having count(*)>1
  ) q
  union all select 'booking_departure_product_mismatch',count(*) from public.workspace_bookings b
    join public.workspace_departures d on d.id=b.departure_id where d.product_id<>b.product_id
  union all select 'confirmed_booking_missing_departure',count(*) from public.workspace_bookings
    where status in ('confirmed','completed') and departure_id is null
  union all select 'confirmed_booking_passenger_count_mismatch',count(*) from public.workspace_bookings b
    where b.status in ('confirmed','completed') and b.passenger_count<>(
      select count(*) from public.workspace_booking_passengers p where p.booking_id=b.id)
  union all select 'departures_unset_or_below_occupied_capacity',count(*) from (
    select d.id from public.workspace_departures d join public.workspace_bookings b on b.departure_id=d.id
    where b.status in ('confirmed','completed') group by d.id,d.capacity
    having d.capacity is null or d.capacity<sum(b.passenger_count)
  ) q
  union all select 'open_departures_missing_dates_or_capacity',count(*) from public.workspace_departures
    where status='open' and (starts_on is null or ends_on is null or capacity is null)
  union all select 'offer_currency_or_basis_review',count(*) from public.workspace_offers
    where currency<>'AUD' or pricing_basis not in ('per person, twin share','per person','per person, solo','per booking')
  union all select 'payment_currency_mismatches',count(*) from public.workspace_payments l
    join public.workspace_bookings b on b.id=l.booking_id where l.currency is distinct from b.currency
  union all select 'refund_currency_mismatches',count(*) from public.workspace_refunds l
    join public.workspace_bookings b on b.id=l.booking_id where l.currency is distinct from b.currency
  union all select 'booking_currency_code_review',count(*) from public.workspace_bookings
    where currency::text !~ '^[A-Z]{3}$'
  union all select 'payment_reference_collision_groups',count(*) from (
    select upper(btrim(regexp_replace(reference,'[[:space:]]+',' ','g')) collate "C") from public.workspace_payments
    group by 1 having count(*)>1
  ) q
  union all select 'refund_reference_collision_groups',count(*) from (
    select upper(btrim(regexp_replace(reference,'[[:space:]]+',' ','g')) collate "C") from public.workspace_refunds
    group by 1 having count(*)>1
  ) q
  union all select 'agency_code_collision_groups',count(*) from (
    select lower(btrim(code)) from public.workspace_agency_partners group by 1 having count(*)>1
  ) q
  union all select 'campaign_code_collision_groups',count(*) from (
    select lower(btrim(code)) from public.workspace_marketing_campaigns group by 1 having count(*)>1
  ) q
  union all select 'agency_booking_history_mismatch',count(*) from public.workspace_agency_commissions c
    join public.workspace_bookings b on b.id=c.booking_id where c.agency_partner_id is distinct from b.agency_partner_id
) checks order by finding;

select channel,action,count(*) records,
  count(*) filter(where source='customer_verified' and evidence ?& array['reference','contactPointId','contactHash']) evidenced_shape
from public.crm_marketing_consent_events group by 1,2 order by 1,2;
select contact_kind,count(*) filter(where lifted_at is null) active,count(*) total
from public.crm_marketing_suppressions group by 1 order by 1;
select status,currency,count(*) from public.workspace_agency_commissions group by 1,2 order by 1,2;
select case when to_regclass('public.workspace_agency_agreements') is not null then
  query_to_xml($query$
    select count(*) overlap_pairs from public.workspace_agency_agreements a
    join public.workspace_agency_agreements b on a.id<b.id and a.agency_partner_id=b.agency_partner_id and a.product_id is not distinct from b.product_id
    where daterange(a.effective_from,a.effective_until,'[)') && daterange(b.effective_from,b.effective_until,'[)')
  $query$,false,false,'')
end existing_agreement_overlap_check;
select case when to_regclass('cron.job') is not null then
  query_to_xml($query$select jobname,active,schedule from cron.job where jobname='workspace-outbox-every-minute'$query$,false,false,'')
end outbox_schedule_metadata;

rollback;
