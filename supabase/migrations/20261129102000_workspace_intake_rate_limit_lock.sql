begin;

-- Keep the existing validation and replay semantics. Lock each IP before
-- entering the count-and-insert transaction, including across different keys.
create or replace function public.workspace_submit_enquiry(
  p_form_type text, p_product_code text, p_payload jsonb, p_attribution jsonb,
  p_idempotency_key text, p_request_hash text, p_ip_hash text, p_user_agent text, p_environment text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  -- PostgREST uses READ COMMITTED. The count must see the transaction
  -- that previously held the IP lock, even if this request started earlier.
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'intake_requires_read_committed';
  end if;
  if p_environment = 'production' and nullif(p_ip_hash, '') is null then
    raise exception 'intake_ip_required';
  end if;
  if nullif(p_ip_hash, '') is not null then
    perform pg_advisory_xact_lock(hashtextextended('workspace-intake-ip:' || p_ip_hash, 0));
  end if;
  perform pg_advisory_xact_lock(hashtextextended('workspace-contact:' || lower(trim(p_payload->>'email')), 0));
  return public.workspace_intake_submit(
    p_form_type, p_product_code, p_payload, p_attribution,
    p_idempotency_key, p_request_hash, p_ip_hash, p_user_agent, p_environment
  );
end;
$$;

revoke all on function public.workspace_intake_submit(text, text, jsonb, jsonb, text, text, text, text, text)
from public, anon, authenticated, service_role;
revoke all on function public.workspace_submit_enquiry(text, text, jsonb, jsonb, text, text, text, text, text)
from public, anon, authenticated;
grant execute on function public.workspace_submit_enquiry(text, text, jsonb, jsonb, text, text, text, text, text)
to service_role;

commit;
