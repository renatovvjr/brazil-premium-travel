begin;

alter table public.workspace_marketing_campaigns drop constraint workspace_marketing_campaigns_channel_check;
alter table public.workspace_marketing_campaigns add constraint workspace_marketing_campaigns_channel_check
  check (channel in ('email','search','social','partner','referral','other','instagram','facebook','tiktok','website','whatsapp'));

create unique index workspace_campaign_normalized_code_uidx
on public.workspace_marketing_campaigns (lower(btrim(code)));

create function public.workspace_guard_campaign()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  new.code := lower(btrim(new.code));
  if tg_op='UPDATE' and new.code is distinct from old.code then raise exception 'campaign_code_immutable'; end if;
  if new.code !~ '^[a-z0-9][a-z0-9-]{0,63}$' or char_length(btrim(new.name)) not between 1 and 160 then
    raise exception 'invalid_campaign_identity';
  end if;
  new.name := btrim(new.name);
  new.utm_source := nullif(btrim(new.utm_source),'');
  new.utm_medium := nullif(btrim(new.utm_medium),'');
  new.utm_campaign := nullif(btrim(new.utm_campaign),'');
  if exists(select 1 from unnest(array[new.utm_source,new.utm_medium,new.utm_campaign]) v
    where v is not null and v !~ '^[[:alnum:] ._:+&()-]{1,120}$') then
    raise exception 'invalid_campaign_utm';
  end if;
  return new;
end;
$$;
create trigger workspace_guard_campaign_write before insert or update on public.workspace_marketing_campaigns
for each row execute function public.workspace_guard_campaign();
revoke delete, truncate on public.workspace_marketing_campaigns from public,anon,authenticated,service_role;

-- Existing campaign links remain stored on the enquiry. Resolve new links once.
create or replace function public.workspace_apply_lead_attribution()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare touch jsonb; supplied_code text; campaign_key text; matches uuid[];
begin
  if new.submission_id is null then return new; end if;
  select attribution into touch from public.workspace_form_submissions where id=new.submission_id;
  new.utm_source := nullif(touch->>'source','');
  new.utm_medium := nullif(touch->>'medium','');
  new.utm_term := nullif(touch->>'term','');
  new.utm_content := nullif(touch->>'content','');
  new.referrer := nullif(touch->>'referrer','');
  new.marketing_campaign_id := null;
  supplied_code := nullif(lower(btrim(touch->>'campaignCode')),'');
  campaign_key := nullif(lower(btrim(touch->>'campaign')),'');
  select id into new.marketing_campaign_id from public.workspace_marketing_campaigns
  where lower(btrim(code))=coalesce(supplied_code,campaign_key)
    and status='active' and (starts_at is null or starts_at<=now()) and (ends_at is null or ends_at>now());
  if new.marketing_campaign_id is null and supplied_code is null and campaign_key is not null then
    select array_agg(id) into matches from public.workspace_marketing_campaigns
    where lower(btrim(utm_campaign))=campaign_key and status='active'
      and (starts_at is null or starts_at<=now()) and (ends_at is null or ends_at>now())
      and (nullif(btrim(utm_source),'') is null or lower(btrim(utm_source))=lower(btrim(new.utm_source)))
      and (nullif(btrim(utm_medium),'') is null or lower(btrim(utm_medium))=lower(btrim(new.utm_medium)));
    if cardinality(matches)=1 then new.marketing_campaign_id := matches[1]; end if;
  end if;
  return new;
end;
$$;

create function public.workspace_guard_lead_acquisition()
returns trigger language plpgsql set search_path=public,pg_temp as $$
begin
  if (new.submission_id,new.source,new.campaign,new.marketing_campaign_id,new.utm_source,new.utm_medium,
      new.utm_term,new.utm_content,new.referrer)
    is distinct from
    (old.submission_id,old.source,old.campaign,old.marketing_campaign_id,old.utm_source,old.utm_medium,
      old.utm_term,old.utm_content,old.referrer) then raise exception 'enquiry_attribution_immutable'; end if;
  return new;
end;
$$;
create trigger workspace_guard_lead_acquisition before update on public.crm_leads
for each row execute function public.workspace_guard_lead_acquisition();

-- Revocation is channel-specific. Existing global suppressions remain in force
-- until explicitly lifted. The unsubscribe RPC continues to append withdrawals.
drop trigger crm_marketing_withdrawal_suppression on public.crm_marketing_consent_events;
revoke insert,update,delete,truncate on public.crm_marketing_consent_events,public.crm_marketing_suppressions
from public,anon,authenticated,service_role;

create function public.workspace_marketing_contact_key(p_kind text,p_value text)
returns text language sql immutable strict set search_path=public,pg_temp as $$
  with raw(value) as (
    select case when p_kind='email' then lower(btrim(p_value))
      else regexp_replace(btrim(p_value),'[ .()-]','','g') end
  )
  select case
    when p_kind='email' and char_length(value)<=254 and
      value ~ '^[a-z0-9.!#$%&''*+/=?^_`{|}~-]+@([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
      and length(split_part(value,'@',1))<=64
      and split_part(value,'@',1) not like '.%' and split_part(value,'@',1) not like '%.'
      and position('..' in value)=0 then value
    when p_kind='phone' and value ~ '^\+[1-9][0-9]{6,14}$' then value
    when p_kind='phone' and value ~ '^00[1-9][0-9]{6,14}$' then '+'||substring(value from 3)
  end from raw
$$;

create or replace view public.crm_marketing_eligibility with (security_invoker=true) as
select contact.customer_id,contact.id as contact_point_id,contact.kind as contact_kind,contact.value as contact_value,
  case when consent.action='withdrawn' or verified.valid then consent.action end as latest_consent,
  suppressed.active as suppressed,
  (verified.valid and key.normalized is not null and not suppressed.active) as eligible,
  channels.channel
from public.crm_customer_contact_points contact
cross join lateral (select channel from unnest(case when contact.kind='email' then array['email']
  else array['sms','whatsapp'] end) channel) channels
cross join lateral (select public.workspace_marketing_contact_key(contact.kind,contact.value) normalized) key
left join lateral (
  select e.action,e.source,e.evidence from public.crm_marketing_consent_events e
  where e.customer_id=contact.customer_id and e.channel=channels.channel and e.occurred_at<=now()
  order by e.occurred_at desc,(e.action='withdrawn') desc,e.id desc limit 1
) consent on true
cross join lateral (
  select coalesce(consent.action='granted' and consent.source='customer_verified'
    and nullif(btrim(consent.evidence->>'reference'),'') is not null
    and consent.evidence->>'contactPointId'=contact.id::text
    and consent.evidence->>'contactHash'=encode(sha256(convert_to(key.normalized,'UTF8')),'hex'),false) valid
) verified
cross join lateral (select exists (
  select 1 from public.crm_marketing_suppressions s where s.contact_kind=contact.kind and s.lifted_at is null
    and (s.normalized_value=contact.normalized_value
      or public.workspace_marketing_contact_key(s.contact_kind,s.normalized_value)=key.normalized)
) active) suppressed
where contact.active;

create function public.workspace_record_marketing_withdrawal(p_customer uuid,p_channel text,p_evidence text)
returns public.crm_marketing_consent_events language plpgsql security definer set search_path=public,pg_temp as $$
declare event public.crm_marketing_consent_events;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if p_channel is null or p_channel not in ('email','sms','whatsapp')
    or coalesce(char_length(btrim(p_evidence)),0) not between 5 and 300 then
    raise exception 'withdrawal_evidence_required';
  end if;
  perform 1 from public.crm_customers where id=p_customer for update;
  if not found then raise exception 'customer_not_found'; end if;
  select * into event from public.crm_marketing_consent_events
  where customer_id=p_customer and channel=p_channel order by occurred_at desc,(action='withdrawn') desc,id desc limit 1;
  if event.action='withdrawn' and event.evidence->>'reference'=btrim(p_evidence) then return event; end if;
  insert into public.crm_marketing_consent_events(customer_id,channel,action,source,evidence,recorded_by)
  values(p_customer,p_channel,'withdrawn','admin_recorded_customer_withdrawal',jsonb_build_object('reference',btrim(p_evidence)),auth.uid())
  returning * into event;
  return event;
end;
$$;

create function public.workspace_audit_suppression()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
begin
  insert into public.workspace_audit_log(table_name,record_id,action,actor_id,before_state,after_state)
  values('crm_marketing_suppressions',new.id,lower(tg_op),auth.uid(),
    case when tg_op='UPDATE' then to_jsonb(old) end,to_jsonb(new));
  return new;
end;
$$;
create trigger workspace_audit_suppression_write after insert or update on public.crm_marketing_suppressions
for each row execute function public.workspace_audit_suppression();

create function public.workspace_suppress_marketing_contact(p_kind text,p_contact text,p_reason text)
returns public.crm_marketing_suppressions language plpgsql security definer set search_path=public,pg_temp as $$
declare normalized text := public.workspace_marketing_contact_key(p_kind,p_contact); result public.crm_marketing_suppressions;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if normalized is null or coalesce(char_length(btrim(p_reason)),0) not between 1 and 300 then
    raise exception 'invalid_suppression_contact_or_reason';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('workspace-suppression:'||p_kind||':'||normalized,0));
  select * into result from public.crm_marketing_suppressions where contact_kind=p_kind and lifted_at is null
    and public.workspace_marketing_contact_key(contact_kind,normalized_value)=normalized order by id limit 1;
  if found then return result; end if;
  insert into public.crm_marketing_suppressions(contact_kind,normalized_value,reason)
  values(p_kind,normalized,btrim(p_reason)) on conflict(contact_kind,normalized_value) do update
  set reason=excluded.reason,lifted_at=null returning * into result;
  return result;
end;
$$;

create function public.workspace_lift_marketing_suppression(p_id uuid)
returns public.crm_marketing_suppressions language plpgsql security definer set search_path=public,pg_temp as $$
declare result public.crm_marketing_suppressions;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select * into result from public.crm_marketing_suppressions where id=p_id for update;
  if not found then raise exception 'suppression_not_found'; end if;
  if result.lifted_at is not null then return result; end if;
  update public.crm_marketing_suppressions set lifted_at=now() where id=p_id returning * into result;
  return result;
end;
$$;

revoke execute on function public.workspace_guard_campaign(),public.workspace_guard_lead_acquisition(),
  public.workspace_audit_suppression() from public,anon,authenticated,service_role;
revoke all on function public.workspace_marketing_contact_key(text,text),public.workspace_record_marketing_withdrawal(uuid,text,text),
  public.workspace_suppress_marketing_contact(text,text,text),public.workspace_lift_marketing_suppression(uuid)
from public,anon,service_role;
grant execute on function public.workspace_marketing_contact_key(text,text),public.workspace_record_marketing_withdrawal(uuid,text,text),
  public.workspace_suppress_marketing_contact(text,text,text),public.workspace_lift_marketing_suppression(uuid) to authenticated;

-- Retain the original view for compatibility inspection by the database owner.
-- Its mixed-currency "revenue" aggregate is no longer an application contract.
revoke all on public.workspace_commercial_kpis from public,anon,authenticated,service_role;

commit;
