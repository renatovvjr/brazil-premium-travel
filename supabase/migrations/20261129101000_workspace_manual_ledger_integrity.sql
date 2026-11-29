begin;

revoke insert, update, delete, truncate on
  public.workspace_payments, public.workspace_refunds, public.workspace_payment_audit, public.workspace_refund_audit
from public, anon, authenticated, service_role;

create function public.workspace_normalize_ledger_reference(p_reference text)
returns text
language sql
immutable strict
set search_path = public, pg_temp
as $$
  select upper(btrim(regexp_replace(p_reference, '[[:space:]]+', ' ', 'g')) collate "C")
$$;

alter table public.workspace_payments add column manual_transaction_reference text;

-- Index existing references without rewriting them. Resolve historical
-- collisions explicitly before applying this migration if the indexes fail.
create unique index workspace_payment_normalized_reference_uidx
on public.workspace_payments(public.workspace_normalize_ledger_reference(reference));
create unique index workspace_refund_normalized_reference_uidx
on public.workspace_refunds(public.workspace_normalize_ledger_reference(reference));
create unique index workspace_payment_manual_transaction_uidx
on public.workspace_payments(manual_transaction_reference)
where manual_transaction_reference is not null;

do $$
begin
  if exists (
    select 1 from public.workspace_payments p join public.workspace_bookings b on b.id = p.booking_id
    where p.currency <> b.currency
  ) or exists (
    select 1 from public.workspace_refunds r join public.workspace_bookings b on b.id = r.booking_id
    where r.currency <> b.currency
  ) then
    raise exception 'historical_ledger_currency_mismatch';
  end if;
end;
$$;

create function public.workspace_guard_ledger_currency()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking_currency char(3);
begin
  -- Advance the booking row version on every ledger mutation. In addition to
  -- the command's lock this rejects stale repeatable-read transactions.
  update public.workspace_bookings set updated_at = now()
  where id = new.booking_id returning currency into booking_currency;
  if not found or new.currency is distinct from booking_currency then
    raise exception 'ledger_currency_mismatch';
  end if;
  return new;
end;
$$;

create function public.workspace_guard_booking_currency()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if new.currency is distinct from old.currency and (
    exists (select 1 from public.workspace_payments where booking_id = old.id)
    or exists (select 1 from public.workspace_refunds where booking_id = old.id)
  ) then
    raise exception 'booking_currency_has_ledger';
  end if;
  return new;
end;
$$;

create trigger workspace_payments_currency_guard
before insert or update on public.workspace_payments
for each row execute function public.workspace_guard_ledger_currency();
create trigger workspace_refunds_currency_guard
before insert or update on public.workspace_refunds
for each row execute function public.workspace_guard_ledger_currency();
create trigger workspace_booking_currency_guard
before update of currency on public.workspace_bookings
for each row execute function public.workspace_guard_booking_currency();

create or replace view public.workspace_booking_financial_summary
with (security_invoker = true)
as
select
  b.id as booking_id,
  b.reference,
  b.currency,
  b.agreed_price_minor,
  coalesce(p.payments_minor, 0)::bigint as payments_minor,
  coalesce(r.refunds_minor, 0)::bigint as refunds_minor,
  (coalesce(p.payments_minor, 0) - coalesce(r.refunds_minor, 0))::bigint as net_received_minor,
  case when b.status = 'cancelled' then 0::bigint
    else greatest(b.agreed_price_minor - (coalesce(p.payments_minor, 0) - coalesce(r.refunds_minor, 0)), 0)::bigint end as outstanding_minor,
  case
    when coalesce(p.payments_minor, 0) - coalesce(r.refunds_minor, 0) <= 0 then 'pending'
    when b.agreed_price_minor - (coalesce(p.payments_minor, 0) - coalesce(r.refunds_minor, 0)) <= 0 then 'paid'
    else 'partial'
  end as payment_state
from public.workspace_bookings b
left join lateral (
  select sum(amount_minor)::bigint as payments_minor from public.workspace_payments
  where booking_id = b.id and currency = b.currency and status in ('manual_confirmed', 'processor_verified')
) p on true
left join lateral (
  select sum(amount_minor)::bigint as refunds_minor from public.workspace_refunds
  where booking_id = b.id and currency = b.currency and status = 'completed'
) r on true;

drop function public.workspace_record_manual_payment(uuid, text, bigint, text, date, boolean, text);
drop function public.workspace_confirm_manual_payment(uuid);

create function public.workspace_record_manual_payment(
  p_booking_id uuid, p_reference text, p_amount_minor bigint, p_method text,
  p_due_on date default null, p_confirm_received boolean default false, p_note text default null,
  p_transaction_reference text default null
)
returns public.workspace_payments
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  booking public.workspace_bookings;
  payment public.workspace_payments;
  reference_key text := public.workspace_normalize_ledger_reference(p_reference);
  transaction_key text := nullif(public.workspace_normalize_ledger_reference(p_transaction_reference), '');
  outstanding bigint;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if reference_key is null or reference_key !~ '^[A-Z0-9][A-Z0-9 ._:/#-]{0,99}$' then
    raise exception 'invalid_payment_reference';
  end if;
  if transaction_key is not null and transaction_key !~ '^[A-Z0-9][A-Z0-9 ._:/#-]{0,99}$' then
    raise exception 'invalid_transaction_reference';
  end if;
  if p_method is null or p_method not in ('bank_transfer', 'cash', 'other')
    or p_amount_minor is null or p_amount_minor not between 1 and 9007199254740991
    or p_confirm_received is null then
    raise exception 'invalid_manual_payment';
  end if;

  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found then raise exception 'booking_not_found'; end if;
  select * into payment from public.workspace_payments
  where public.workspace_normalize_ledger_reference(reference) = reference_key;
  if not found and transaction_key is not null then
    select * into payment from public.workspace_payments where manual_transaction_reference = transaction_key;
  end if;
  if found then
    if (payment.booking_id, payment.amount_minor, payment.payment_method, payment.due_on, payment.note, payment.source)
      is distinct from (p_booking_id, p_amount_minor, p_method, p_due_on, p_note, 'manual'::text)
      or (transaction_key is not null and payment.manual_transaction_reference is distinct from transaction_key)
      or (p_confirm_received and payment.status <> 'manual_confirmed') then
      raise exception 'payment_reference_conflict';
    end if;
    return payment;
  end if;
  if booking.status = 'cancelled' then raise exception 'booking_payment_collection_closed'; end if;
  if booking.currency <> 'AUD' then raise exception 'new_manual_payments_require_aud'; end if;
  if p_confirm_received and transaction_key is null then raise exception 'transaction_reference_required'; end if;
  select outstanding_minor into outstanding from public.workspace_booking_financial_summary where booking_id = booking.id;
  if p_amount_minor > outstanding then raise exception 'payment_exceeds_outstanding'; end if;

  insert into public.workspace_payments(
    booking_id, reference, amount_minor, currency, status, payment_method, source,
    due_on, received_at, note, created_by, manual_transaction_reference
  ) values (
    booking.id, reference_key, p_amount_minor, booking.currency,
    case when p_confirm_received then 'manual_confirmed' else 'pending' end,
    p_method, 'manual', p_due_on, case when p_confirm_received then now() end, p_note, auth.uid(), transaction_key
  ) returning * into payment;
  return payment;
end;
$$;

create function public.workspace_confirm_manual_payment(
  p_payment_id uuid, p_transaction_reference text default null, p_received_at timestamptz default null
)
returns public.workspace_payments
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  booking public.workspace_bookings;
  payment public.workspace_payments;
  transaction_key text := nullif(public.workspace_normalize_ledger_reference(p_transaction_reference), '');
  received_total bigint;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  -- Look up the parent first, then lock booking before touching the ledger.
  select b.* into booking from public.workspace_bookings b
  join public.workspace_payments p on p.booking_id = b.id where p.id = p_payment_id for update of b;
  if not found then raise exception 'pending_manual_payment_not_found'; end if;
  select * into payment from public.workspace_payments where id = p_payment_id;
  if payment.source <> 'manual' or payment.status not in ('pending', 'manual_confirmed') then
    raise exception 'pending_manual_payment_not_found';
  end if;
  if (payment.manual_transaction_reference is not null and transaction_key is not null
    and payment.manual_transaction_reference <> transaction_key)
    or (payment.status = 'manual_confirmed' and p_received_at is not null
      and p_received_at is distinct from payment.received_at) then
    raise exception 'payment_reconciliation_conflict';
  end if;
  if payment.status = 'manual_confirmed' then return payment; end if;

  transaction_key := coalesce(transaction_key, payment.manual_transaction_reference);
  if transaction_key is null then raise exception 'transaction_reference_required'; end if;
  if transaction_key !~ '^[A-Z0-9][A-Z0-9 ._:/#-]{0,99}$' then raise exception 'invalid_transaction_reference'; end if;
  if exists (select 1 from public.workspace_payments where manual_transaction_reference = transaction_key and id <> payment.id) then
    raise exception 'payment_transaction_already_recorded';
  end if;
  if booking.status = 'cancelled' and (p_received_at is null or p_received_at > booking.cancelled_at) then
    raise exception 'pre_cancellation_receipt_date_required';
  end if;
  if p_received_at > now() then raise exception 'receipt_date_in_future'; end if;
  select net_received_minor into received_total from public.workspace_booking_financial_summary where booking_id = booking.id;
  if payment.amount_minor > greatest(booking.agreed_price_minor - received_total, 0) then
    raise exception 'payment_exceeds_outstanding';
  end if;
  update public.workspace_payments
  set status = 'manual_confirmed', received_at = coalesce(p_received_at, now()),
    manual_transaction_reference = transaction_key
  where id = payment.id returning * into payment;
  return payment;
end;
$$;

create function public.workspace_assert_refundable(
  p_booking public.workspace_bookings, p_payment_id uuid, p_amount_minor bigint, p_reserve_pending boolean
)
returns void
language plpgsql
set search_path = public, pg_temp
as $$
declare
  eligible bigint;
  allocated numeric;
  payment public.workspace_payments;
begin
  select net_received_minor into eligible
  from public.workspace_booking_financial_summary where booking_id = p_booking.id;
  if p_reserve_pending then
    select coalesce(sum(amount_minor), 0) into allocated from public.workspace_refunds
    where booking_id = p_booking.id and currency = p_booking.currency and status in ('requested', 'approved');
    if p_amount_minor > greatest(eligible - allocated, 0) then
      raise exception 'refund_exceeds_unallocated_receipts';
    end if;
  elsif p_amount_minor > greatest(eligible, 0) then
    raise exception 'refund_exceeds_net_received';
  end if;

  if p_payment_id is not null then
    select * into payment from public.workspace_payments where id = p_payment_id and booking_id = p_booking.id;
    if not found or payment.currency <> p_booking.currency or payment.status not in ('manual_confirmed', 'processor_verified') then
      raise exception 'payment_not_refundable_for_booking';
    end if;
    select coalesce(sum(amount_minor), 0) into allocated from public.workspace_refunds
    where payment_id = payment.id and currency = payment.currency
      and (status = 'completed' or (p_reserve_pending and status in ('requested', 'approved')));
    if p_amount_minor > greatest(payment.amount_minor - allocated, 0) then
      raise exception 'refund_exceeds_payment_receipts';
    end if;
  end if;
end;
$$;

create or replace function public.workspace_record_refund(
  p_booking_id uuid, p_reference text, p_amount_minor bigint, p_reason text,
  p_payment_id uuid default null, p_completed boolean default false, p_note text default null
)
returns public.workspace_refunds
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  booking public.workspace_bookings;
  refund public.workspace_refunds;
  reference_key text := public.workspace_normalize_ledger_reference(p_reference);
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  if reference_key is null or reference_key !~ '^[A-Z0-9][A-Z0-9 ._:/#-]{0,99}$'
    or p_amount_minor is null or p_amount_minor not between 1 and 9007199254740991
    or nullif(btrim(p_reason), '') is null or p_completed is null then
    raise exception 'invalid_refund';
  end if;
  select * into booking from public.workspace_bookings where id = p_booking_id for update;
  if not found then raise exception 'booking_not_found'; end if;
  select * into refund from public.workspace_refunds
  where public.workspace_normalize_ledger_reference(reference) = reference_key;
  if found then
    if (refund.booking_id, refund.amount_minor, refund.payment_id, btrim(refund.reason), refund.note)
      is distinct from (p_booking_id, p_amount_minor, p_payment_id, btrim(p_reason), p_note)
      or (p_completed and refund.status <> 'completed') then
      raise exception 'refund_reference_conflict';
    end if;
    return refund;
  end if;
  perform public.workspace_assert_refundable(booking, p_payment_id, p_amount_minor, true);
  insert into public.workspace_refunds(
    booking_id, payment_id, reference, amount_minor, currency, status, reason, completed_at, note, created_by
  ) values (
    booking.id, p_payment_id, reference_key, p_amount_minor, booking.currency,
    case when p_completed then 'completed' else 'requested' end,
    btrim(p_reason), case when p_completed then now() end, p_note, auth.uid()
  ) returning * into refund;
  return refund;
end;
$$;

create or replace function public.workspace_complete_refund(p_refund_id uuid)
returns public.workspace_refunds
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare booking public.workspace_bookings; refund public.workspace_refunds;
begin
  if not public.workspace_is_admin() then raise exception 'access_denied'; end if;
  select b.* into booking from public.workspace_bookings b
  join public.workspace_refunds r on r.booking_id = b.id where r.id = p_refund_id for update of b;
  if not found then raise exception 'pending_refund_not_found'; end if;
  select * into refund from public.workspace_refunds where id = p_refund_id;
  if refund.status = 'completed' then return refund; end if;
  if refund.status not in ('requested', 'approved') then raise exception 'pending_refund_not_found'; end if;
  perform public.workspace_assert_refundable(booking, refund.payment_id, refund.amount_minor, false);
  update public.workspace_refunds set status = 'completed', completed_at = now()
  where id = refund.id returning * into refund;
  return refund;
end;
$$;

revoke all on function public.workspace_normalize_ledger_reference(text),
  public.workspace_guard_ledger_currency(), public.workspace_guard_booking_currency(),
  public.workspace_assert_refundable(public.workspace_bookings, uuid, bigint, boolean)
from public, anon, authenticated, service_role;
revoke all on function public.workspace_record_manual_payment(uuid, text, bigint, text, date, boolean, text, text),
  public.workspace_confirm_manual_payment(uuid, text, timestamptz),
  public.workspace_record_refund(uuid, text, bigint, text, uuid, boolean, text),
  public.workspace_complete_refund(uuid) from public, anon, service_role;
grant execute on function public.workspace_record_manual_payment(uuid, text, bigint, text, date, boolean, text, text),
  public.workspace_confirm_manual_payment(uuid, text, timestamptz),
  public.workspace_record_refund(uuid, text, bigint, text, uuid, boolean, text),
  public.workspace_complete_refund(uuid) to authenticated;

commit;
