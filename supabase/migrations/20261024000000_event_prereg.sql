alter table public.events
  add column prereg_amount integer,
  add column prereg_discount integer,
  add column prereg_end_date date;

alter table public.events
  add constraint events_prereg_all_or_none
    check (
      (prereg_amount is null and prereg_discount is null and prereg_end_date is null)
      or (prereg_amount is not null and prereg_discount is not null and prereg_end_date is not null)
    ),
  add constraint events_prereg_discount
    check (prereg_discount is null or (prereg_discount >= 0 and prereg_discount < amount)),
  add constraint events_prereg_amount
    check (prereg_amount is null or prereg_amount > 0),
  add constraint events_prereg_end_before_due
    check (
      prereg_end_date is null
      or (due_date is not null and prereg_end_date < due_date)
    );

alter table public.events
  add constraint events_prereg_balance
    check (
      prereg_amount is null
      or (
        prereg_amount < amount - prereg_discount
        and amount - prereg_discount - prereg_amount > 0
      )
    );

alter table public.event_payments
  add column prereg_deposit_id uuid references public.bank_deposits (id) on delete set null,
  add column prereg_paid_at timestamptz,
  add column prereg_confirmed_by uuid references public.profiles (id) on delete set null,
  add column prereg_paid_amount integer
    check (prereg_paid_amount is null or prereg_paid_amount > 0),
  add column paid_amount integer
    check (paid_amount is null or paid_amount > 0),
  add column paid_whole_total boolean not null default false,
  add column payment_state text generated always as (
    case
      when is_paid then 'full_paid'
      when prereg_paid_at is not null then 'prereg_paid'
      else 'none'
    end
  ) stored;

create unique index event_payments_prereg_deposit_unique
  on public.event_payments (prereg_deposit_id)
  where prereg_deposit_id is not null;

create or replace function public.get_event_payment_amount(
  p_event_id uuid,
  p_event_payment_id uuid,
  p_deposit_date date default null
)
returns table (
  period text,
  payable_type text,
  expected_amount integer,
  remaining integer
)
language plpgsql
stable
set search_path = ''
as $$
declare
  v_event public.events;
  v_payment public.event_payments;
  v_full integer;
  v_discounted integer;
  v_balance integer;
begin
  select * into v_event from public.events where id = p_event_id;
  if not found then
    raise exception '이벤트를 찾을 수 없습니다.';
  end if;

  select * into v_payment
  from public.event_payments
  where id = p_event_payment_id and event_id = p_event_id;
  if not found then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;

  v_full := coalesce(v_payment.amount_override, v_event.amount);
  if v_event.prereg_amount is null then
    period := case
      when p_deposit_date is null then 'none'
      else 'full'
    end;
    payable_type := 'full';
    expected_amount := v_full;
    remaining := case when v_payment.is_paid then 0 else v_full end;
    return next;
    return;
  end if;

  v_discounted := v_full - v_event.prereg_discount;
  v_balance := v_discounted - v_event.prereg_amount;
  if v_full <= 0 or v_discounted <= 0 or v_balance <= 0 then
    period := 'none';
    payable_type := 'full';
    expected_amount := 0;
    remaining := 0;
    return next;
    return;
  end if;

  if p_deposit_date is null then
    period := 'none';
  elsif p_deposit_date <= v_event.prereg_end_date then
    period := 'prereg';
  else
    period := 'full';
  end if;

  if v_payment.payment_state = 'full_paid' then
    payable_type := 'full';
    expected_amount := v_full;
    remaining := 0;
  elsif v_payment.payment_state = 'prereg_paid' then
    payable_type := 'balance';
    expected_amount := v_balance;
    remaining := v_balance;
  elsif period = 'prereg' then
    payable_type := 'prereg';
    expected_amount := v_event.prereg_amount;
    remaining := v_event.prereg_amount;
  else
    payable_type := 'full';
    expected_amount := v_full;
    remaining := v_full;
  end if;

  return next;
end;
$$;

revoke execute on function public.get_event_payment_amount(uuid, uuid, date) from public, anon;
grant execute on function public.get_event_payment_amount(uuid, uuid, date) to authenticated;

create or replace function private.stamp_event_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.is_paid is distinct from old.is_paid then
    if new.is_paid then
      new.paid_at := coalesce(new.paid_at, now());
      new.confirmed_by := coalesce(new.confirmed_by, auth.uid());
    else
      new.paid_at := null;
      new.confirmed_by := null;
    end if;
  elsif tg_op = 'UPDATE' then
    new.paid_at := old.paid_at;
    new.confirmed_by := old.confirmed_by;
  end if;

  if tg_op = 'INSERT' or new.prereg_paid_at is distinct from old.prereg_paid_at then
    if new.prereg_paid_at is not null then
      new.prereg_confirmed_by := coalesce(new.prereg_confirmed_by, auth.uid());
    else
      new.prereg_confirmed_by := null;
    end if;
  elsif tg_op = 'UPDATE' then
    new.prereg_confirmed_by := old.prereg_confirmed_by;
  end if;
  return new;
end;
$$;

create or replace function private.clear_event_payment_deposit_on_unpay()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.confirmed_deposit_id is not null and not new.is_paid then
    new.confirmed_deposit_id := null;
  end if;
  if old.prereg_deposit_id is not null and new.prereg_paid_at is null then
    new.prereg_deposit_id := null;
  end if;
  if not new.is_paid then
    new.paid_at := null;
    new.confirmed_by := null;
    new.paid_amount := null;
  end if;
  if new.prereg_paid_at is null then
    new.prereg_confirmed_by := null;
  end if;
  return new;
end;
$$;

-- Backfill legacy payment state and preserve the amount that was actually recorded as paid.
update public.event_payments
set
  paid_amount = coalesce(
    amount_override,
    (select e.amount from public.events e where e.id = event_payments.event_id)
  )
where is_paid and paid_amount is null;

create or replace function public.admin_set_event_payment_paid(
  p_payment_id uuid,
  p_expected_state text,
  p_payment_type text
)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.event_payments;
  v_event public.events;
  v_full integer;
  v_discounted integer;
  v_balance integer;
  v_updated integer;
begin
  if p_payment_type not in ('prereg', 'balance', 'full', 'prereg_and_balance') then
    raise exception '유효하지 않은 송금 유형입니다.';
  end if;

  select ep.*
  into v_payment
  from public.event_payments ep
  where ep.id = p_payment_id
  for update;

  if not found or not private.can_admin_campus(
    (select campus_id from public.events where id = v_payment.event_id)
  ) then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if v_payment.payment_state <> p_expected_state then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;

  select * into v_event from public.events where id = v_payment.event_id;
  v_full := coalesce(v_payment.amount_override, v_event.amount);
  v_discounted := v_full - coalesce(v_event.prereg_discount, 0);
  v_balance := v_discounted - coalesce(v_event.prereg_amount, 0);

  if v_event.prereg_amount is null then
    if p_payment_type <> 'full' or v_payment.is_paid then
      raise exception '유효하지 않은 송금 유형입니다.';
    end if;
    update public.event_payments
    set is_paid = true,
        paid_amount = v_full
    where id = p_payment_id and payment_state = p_expected_state;
  elsif p_payment_type = 'prereg' then
    if v_payment.payment_state <> 'none' then
      raise exception '가등록 상태로만 확인할 수 있습니다.';
    end if;
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_paid_amount = v_event.prereg_amount
    where id = p_payment_id and payment_state = p_expected_state;
  elsif p_payment_type = 'balance' then
    if v_payment.payment_state <> 'prereg_paid' or v_balance <= 0 then
      raise exception '잔금 납부 상태가 올바르지 않습니다.';
    end if;
    update public.event_payments
    set is_paid = true,
        paid_amount = v_balance
    where id = p_payment_id and payment_state = p_expected_state;
  elsif p_payment_type = 'full' then
    if v_payment.payment_state <> 'none' then
      raise exception '완납 상태로만 확인할 수 있습니다.';
    end if;
    update public.event_payments
    set is_paid = true,
        paid_amount = v_full
    where id = p_payment_id and payment_state = p_expected_state;
  else
    if v_payment.payment_state <> 'none' or v_discounted <= 0
       or v_event.prereg_amount <= 0 then
      raise exception '가등록과 완등록을 동시에 확인할 수 없습니다.';
    end if;
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_paid_amount = v_event.prereg_amount,
        is_paid = true,
        paid_amount = v_discounted,
        paid_whole_total = true
    where id = p_payment_id and payment_state = p_expected_state;
  end if;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;
  return v_updated;
end;
$$;

create or replace function public.admin_undo_event_payment_paid(
  p_payment_id uuid,
  p_expected_state text
)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.event_payments;
  v_event public.events;
  v_deposit_id uuid;
  v_updated integer;
begin
  select ep.*
  into v_payment
  from public.event_payments ep
  where ep.id = p_payment_id
  for update;

  if not found or not private.can_admin_campus(
    (select campus_id from public.events where id = v_payment.event_id)
  ) then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if v_payment.payment_state <> p_expected_state then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;

  select * into v_event from public.events where id = v_payment.event_id;

  if p_expected_state = 'prereg_paid' then
    if v_payment.is_paid then
      raise exception '잔금 먼저 취소';
    end if;
    v_deposit_id := v_payment.prereg_deposit_id;
    update public.event_payments
    set prereg_paid_at = null,
        prereg_confirmed_by = null,
        prereg_deposit_id = null,
        prereg_paid_amount = null,
        paid_whole_total = false
    where id = p_payment_id
      and payment_state = p_expected_state;
  elsif p_expected_state = 'full_paid' then
    if v_event.prereg_amount is not null
       and v_payment.prereg_paid_at is not null
       and v_payment.confirmed_deposit_id is not null
       and v_payment.prereg_deposit_id is not null
       and v_payment.confirmed_deposit_id is distinct from v_payment.prereg_deposit_id then
      v_deposit_id := v_payment.confirmed_deposit_id;
      update public.event_payments
      set is_paid = false,
          paid_at = null,
          confirmed_by = null,
          confirmed_deposit_id = null,
          paid_amount = null,
          paid_whole_total = false
      where id = p_payment_id
        and payment_state = p_expected_state;
    elsif v_payment.paid_whole_total
       or (
         v_event.prereg_amount is not null
         and v_payment.prereg_paid_at is not null
         and v_payment.confirmed_deposit_id is not null
         and v_payment.confirmed_deposit_id is not distinct from v_payment.prereg_deposit_id
       ) then
      v_deposit_id := v_payment.confirmed_deposit_id;
      update public.event_payments
      set is_paid = false,
          paid_at = null,
          confirmed_by = null,
          confirmed_deposit_id = null,
          paid_amount = null,
          paid_whole_total = false,
          prereg_paid_at = null,
          prereg_confirmed_by = null,
          prereg_deposit_id = null,
          prereg_paid_amount = null
      where id = p_payment_id
        and payment_state = p_expected_state;
    else
      v_deposit_id := v_payment.confirmed_deposit_id;
      update public.event_payments
      set is_paid = false,
          paid_at = null,
          confirmed_by = null,
          confirmed_deposit_id = null,
          paid_amount = null
      where id = p_payment_id
        and payment_state = p_expected_state;
    end if;
  else
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;

  if v_deposit_id is not null then
    if not exists (
      select 1 from public.event_payments
      where confirmed_deposit_id = v_deposit_id
         or prereg_deposit_id = v_deposit_id
    ) then
      update public.bank_deposits
      set status = 'undone',
          undone_at = now(),
          undone_by = auth.uid(),
          matched_at = null,
          matched_by = null
      where id = v_deposit_id
        and status in ('auto_matched', 'manual_matched');
    end if;
  end if;
  return v_updated;
end;
$$;

create or replace function public.admin_set_event_payment_override(
  p_payment_id uuid,
  p_old_amount integer,
  p_amount integer
)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_payment public.event_payments;
  v_updated integer;
begin
  select ep.* into v_payment
  from public.event_payments ep
  where ep.id = p_payment_id
  for update;

  if not found or not private.can_admin_campus(
    (select campus_id from public.events where id = v_payment.event_id)
  ) then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if p_amount is not null and p_amount < 0 then
    raise exception '유효하지 않은 금액입니다.';
  end if;

  update public.event_payments
  set amount_override = p_amount
  where id = p_payment_id
    and amount_override is not distinct from p_old_amount;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception '회원 금액이 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;
  return v_updated;
end;
$$;

revoke execute on function
  public.admin_set_event_payment_paid(uuid, text, text),
  public.admin_undo_event_payment_paid(uuid, text),
  public.admin_set_event_payment_override(uuid, integer, integer)
from public, anon;
grant execute on function
  public.admin_set_event_payment_paid(uuid, text, text),
  public.admin_undo_event_payment_paid(uuid, text),
  public.admin_set_event_payment_override(uuid, integer, integer)
to authenticated;

revoke update (is_paid, amount_override, prereg_paid_at, prereg_deposit_id,
               prereg_confirmed_by, prereg_paid_amount, paid_amount,
               paid_whole_total)
on public.event_payments
from authenticated;

revoke update (is_paid)
on public.event_payments
from authenticated;

grant insert (title, amount, due_date, description,
              prereg_amount, prereg_discount, prereg_end_date)
on public.events
to authenticated;
grant update (title, amount, due_date, description,
              prereg_amount, prereg_discount, prereg_end_date)
on public.events
to authenticated;

create or replace view public.event_payment_summaries
with (security_invoker = true)
as
select
  e.id as event_id,
  count(p.id)::int as target_count,
  (count(p.id) filter (where p.is_paid))::int as paid_count,
  coalesce(sum(coalesce(p.amount_override, e.amount)) filter (where p.is_paid), 0)::bigint
    as collected_amount,
  coalesce(sum(coalesce(p.amount_override, e.amount)), 0)::bigint as expected_amount,
  (count(p.id) filter (where p.prereg_paid_at is not null))::int as prereg_count,
  coalesce(sum(p.prereg_paid_amount) filter (where p.prereg_paid_at is not null), 0)::bigint
    as prereg_collected,
  (count(p.id) filter (where p.payment_state = 'prereg_paid'))::int as balance_paid_count,
  (count(p.id) filter (where p.payment_state = 'full_paid'))::int as full_paid_count,
  coalesce(sum(
    coalesce(p.paid_amount, coalesce(p.amount_override, e.amount))
  ) filter (where p.is_paid), 0)::bigint as collected_amount_v2
from public.events e
left join public.event_payments p on p.event_id = e.id
group by e.id;

drop function if exists public.admin_link_deposit_to_event(uuid, uuid, boolean);

create function public.admin_link_deposit_to_event(
  p_deposit_id uuid,
  p_event_payment_id uuid,
  p_allow_amount_mismatch boolean default false
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deposit public.bank_deposits;
  v_payment public.event_payments;
  v_event public.events;
  v_expected integer;
  v_period text;
  v_payable text;
  v_remaining integer;
  v_updated integer;
begin
  select * into v_deposit
  from public.bank_deposits
  where id = p_deposit_id
  for update;
  if not found or not private.can_admin_campus(v_deposit.campus_id) then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;

  select ep.*, e.*
  into v_payment
  from public.event_payments ep
  join public.events e on e.id = ep.event_id
  where ep.id = p_event_payment_id
  for update of ep;
  if not found then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  select * into v_event from public.events where id = v_payment.event_id;
  if v_event.campus_id <> v_deposit.campus_id then
    raise exception '같은 캠퍼스의 이벤트만 연결할 수 있습니다.';
  end if;
  if v_deposit.status not in ('unmatched', 'ambiguous', 'undone', 'ignored')
     or v_deposit.amount is null then
    raise exception '연결할 수 없는 입금 상태입니다.';
  end if;

  select r.period, r.payable_type, r.expected_amount, r.remaining
  into v_period, v_payable, v_expected, v_remaining
  from public.get_event_payment_amount(
    v_event.id,
    v_payment.id,
    coalesce(v_deposit.deposited_at, now())::date
  ) r;

  if v_event.prereg_amount is not null
     and v_payment.amount_override is null
     and v_payment.payment_state = 'none'
     and v_period = 'prereg'
     and v_deposit.amount =
         coalesce(v_payment.amount_override, v_event.amount)
         - v_event.prereg_discount then
    v_payable := 'prereg_and_balance';
    v_expected := v_deposit.amount;
  elsif v_event.prereg_amount is not null
     and v_payment.amount_override is null
     and v_payment.payment_state = 'none'
     and v_period = 'prereg'
     and v_deposit.amount = v_event.prereg_amount then
    v_payable := 'prereg';
    v_expected := v_event.prereg_amount;
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'prereg_paid'
     and v_period = 'full'
     and v_deposit.amount =
         coalesce(v_payment.amount_override, v_event.amount)
         - v_event.prereg_discount
         - v_event.prereg_amount then
    v_payable := 'balance';
    v_expected := v_deposit.amount;
  elsif v_event.prereg_amount is null
     and v_deposit.amount = v_expected then
    v_payable := 'full';
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'none'
     and v_period = 'full'
     and v_deposit.amount = v_expected then
    v_payable := 'full';
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'prereg_paid'
     and v_period = 'full' then
    v_payable := 'balance';
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'none'
     and v_period = 'prereg' then
    v_payable := 'prereg';
  elsif v_event.prereg_amount is null
     and v_payment.payment_state = 'none' then
    v_payable := 'full';
  end if;

  if v_deposit.amount <> v_expected
     and coalesce(p_allow_amount_mismatch, false) is not true then
    raise exception '입금 금액과 선택한 이벤트 금액이 다릅니다. 금액 불일치를 확인한 뒤 다시 연결해 주세요.';
  end if;

  if v_payable = 'prereg' then
    update public.event_payments
    set prereg_paid_at = coalesce(prereg_paid_at, now()),
        prereg_confirmed_by = coalesce(prereg_confirmed_by, auth.uid()),
        prereg_deposit_id = p_deposit_id,
        prereg_paid_amount = v_event.prereg_amount
    where id = p_event_payment_id
      and payment_state = 'none';
  elsif v_payable = 'balance' then
    update public.event_payments
    set is_paid = true,
        paid_amount = v_expected,
        confirmed_deposit_id = p_deposit_id
    where id = p_event_payment_id
      and payment_state = 'prereg_paid';
  elsif v_payable = 'prereg_and_balance' then
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_deposit_id = p_deposit_id,
        prereg_paid_amount = v_event.prereg_amount,
        is_paid = true,
        paid_amount = v_deposit.amount,
        confirmed_deposit_id = p_deposit_id,
        paid_whole_total = true
    where id = p_event_payment_id
      and payment_state = 'none';
  else
    update public.event_payments
    set is_paid = true,
        paid_amount = v_expected,
        confirmed_deposit_id = p_deposit_id
    where id = p_event_payment_id
      and payment_state = 'none';
  end if;

  if not found then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
      using errcode = 'P0009';
  end if;

  update public.bank_deposits
  set status = 'manual_matched',
      match_reason = 'manual_link_event',
      candidate_snapshot = null,
      raw_title = null,
      raw_text = null,
      raw_package = null,
      raw_expires_at = null,
      matched_at = now(),
      matched_by = auth.uid(),
      ignored_at = null,
      ignored_by = null
  where id = p_deposit_id;
end;
$$;

revoke execute on function public.admin_link_deposit_to_event(uuid, uuid, boolean)
from public, anon;
grant execute on function public.admin_link_deposit_to_event(uuid, uuid, boolean)
to authenticated;

create or replace function private.clear_event_payment_deposit_on_unpay()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if old.confirmed_deposit_id is not null and not new.is_paid then
    new.confirmed_deposit_id := null;
  end if;
  if old.prereg_deposit_id is not null and new.prereg_paid_at is null then
    new.prereg_deposit_id := null;
  end if;
  if not new.is_paid then
    new.paid_at := null;
    new.confirmed_by := null;
    new.paid_amount := null;
  end if;
  if new.prereg_paid_at is null then
    new.prereg_confirmed_by := null;
  end if;
  return new;
end;
$$;

create or replace function private.sync_deposit_after_unlink()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
  v_status text;
begin
  if tg_table_name = 'textbook_orders' then
    v_id := old.confirmed_deposit_id;
  elsif tg_table_name = 'event_payments' then
    v_id := old.confirmed_deposit_id;
  end if;

  if tg_table_name = 'textbook_orders' then
    if v_id is null then
      return null;
    end if;

    select status into v_status
    from public.bank_deposits
    where id = v_id
    for update;

    if found
       and v_status in ('auto_matched', 'manual_matched')
       and not exists (
         select 1 from public.textbook_orders
         where confirmed_deposit_id = v_id
       )
       and not exists (
         select 1 from public.event_payments
         where confirmed_deposit_id = v_id
            or prereg_deposit_id = v_id
       ) then
      update public.bank_deposits
      set status = 'undone',
          undone_at = now(),
          undone_by = auth.uid(),
          matched_at = null,
          matched_by = null
      where id = v_id;
    end if;
  elsif tg_table_name = 'event_payments' then
    if tg_op = 'DELETE'
       and old.prereg_deposit_id is null
       and not old.paid_whole_total then
      return null;
    end if;
    foreach v_id in array array[
      old.confirmed_deposit_id,
      old.prereg_deposit_id
    ] loop
      if v_id is null then
        continue;
      end if;
      select status into v_status
      from public.bank_deposits
      where id = v_id
      for update;
      if found
         and v_status in ('auto_matched', 'manual_matched')
         and not exists (
           select 1 from public.textbook_orders
           where confirmed_deposit_id = v_id
         )
         and not exists (
           select 1 from public.event_payments
           where confirmed_deposit_id = v_id
              or prereg_deposit_id = v_id
         ) then
        update public.bank_deposits
        set status = 'undone',
            undone_at = now(),
            undone_by = auth.uid(),
            matched_at = null,
            matched_by = null
        where id = v_id;
      end if;
    end loop;
  end if;
  return null;
end;
$$;

create or replace function public.admin_undo_deposit(p_deposit_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_campus_id uuid;
  v_order_ids uuid[];
  v_payment_ids uuid[];
  v_deposit public.bank_deposits;
begin
  select campus_id into v_campus_id
  from public.bank_deposits
  where id = p_deposit_id;
  if not found or private.can_admin_campus(v_campus_id) is not true then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;

  select coalesce(array_agg(id order by id), '{}'::uuid[])
  into v_order_ids
  from public.textbook_orders
  where confirmed_deposit_id = p_deposit_id;

  select coalesce(array_agg(id order by id), '{}'::uuid[])
  into v_payment_ids
  from public.event_payments
  where confirmed_deposit_id = p_deposit_id
     or prereg_deposit_id = p_deposit_id;

  if cardinality(v_order_ids) > 0 then
    perform 1 from public.textbook_orders
    where id = any (v_order_ids)
    order by id
    for update;
  end if;
  if cardinality(v_payment_ids) > 0 then
    perform 1 from public.event_payments
    where id = any (v_payment_ids)
    order by id
    for update;
  end if;

  select * into v_deposit
  from public.bank_deposits
  where id = p_deposit_id
  for update;
  if not found or v_deposit.status not in ('auto_matched', 'manual_matched') then
    raise exception '확인 완료된 입금만 취소할 수 있습니다.';
  end if;

  update public.bank_deposits
  set status = 'undone',
      undone_at = now(),
      undone_by = auth.uid(),
      matched_at = null,
      matched_by = null
  where id = p_deposit_id;

  if cardinality(v_order_ids) > 0 then
    update public.textbook_orders
    set status = case when status = 'paid' then 'requested' else status end,
        confirmed_deposit_id = null
    where id = any (v_order_ids)
      and confirmed_deposit_id = p_deposit_id;
  end if;

  if cardinality(v_payment_ids) > 0 then
    update public.event_payments
    set is_paid = case
          when paid_whole_total
            and confirmed_deposit_id is not distinct from p_deposit_id
          then false
          when confirmed_deposit_id is not distinct from p_deposit_id
          then false
          else is_paid
        end,
        paid_at = case
          when confirmed_deposit_id is not distinct from p_deposit_id
          then null else paid_at
        end,
        confirmed_by = case
          when confirmed_deposit_id is not distinct from p_deposit_id
          then null else confirmed_by
        end,
        confirmed_deposit_id = case
          when confirmed_deposit_id is not distinct from p_deposit_id
          then null else confirmed_deposit_id
        end,
        paid_amount = case
          when confirmed_deposit_id is not distinct from p_deposit_id
          then null else paid_amount
        end,
        prereg_paid_at = case
          when prereg_deposit_id is not distinct from p_deposit_id
          then null else prereg_paid_at
        end,
        prereg_confirmed_by = case
          when prereg_deposit_id is not distinct from p_deposit_id
          then null else prereg_confirmed_by
        end,
        prereg_deposit_id = case
          when prereg_deposit_id is not distinct from p_deposit_id
          then null else prereg_deposit_id
        end,
        prereg_paid_amount = case
          when prereg_deposit_id is not distinct from p_deposit_id
          then null else prereg_paid_amount
        end,
        paid_whole_total = case
          when paid_whole_total
            and (
              confirmed_deposit_id is not distinct from p_deposit_id
              or prereg_deposit_id is not distinct from p_deposit_id
            )
          then false else paid_whole_total
        end
    where id = any (v_payment_ids);
  end if;
end;
$$;

alter function private.match_and_confirm_deposit(uuid)
  rename to match_and_confirm_deposit_legacy;

revoke execute on function private.match_and_confirm_deposit_legacy(uuid)
from public, anon, authenticated;

create or replace function private.match_and_confirm_deposit(p_deposit_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_campus_id uuid;
  v_deposit public.bank_deposits;
  v_dep_norm text;
  v_period text;
  v_received_period text;
  v_count integer;
  v_snapshot jsonb;
  v_candidate record;
  v_updated integer;
begin
  select campus_id into v_campus_id
  from public.bank_deposits
  where id = p_deposit_id;
  if not found then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('deposit_match:' || v_campus_id::text, 0));

  perform 1 from public.textbook_orders o
  where o.campus_id = v_campus_id and o.status = 'requested'
  order by o.id
  for update of o;

  perform 1 from public.event_payments ep
  join public.events e on e.id = ep.event_id
  where e.campus_id = v_campus_id
  order by ep.id
  for update of ep;

  select * into v_deposit
  from public.bank_deposits
  where id = p_deposit_id
  for update;

  if v_deposit.depositor_name is null
     or v_deposit.amount is null
     or v_deposit.deposited_at is null then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'no_candidate',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;
  if v_deposit.status not in ('unmatched', 'ambiguous', 'undone') then
    raise exception '다시 매칭할 수 없는 상태입니다.';
  end if;
  if v_deposit.duplicate_of_id is not null
     and v_deposit.duplicate_cleared_at is null then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = 'possible_duplicate',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  v_dep_norm := private.normalize_depositor_name(v_deposit.depositor_name);

  select case
    when exists (
      select 1 from public.events e
      where e.campus_id = v_campus_id
        and e.prereg_amount is not null
        and ((v_deposit.deposited_at at time zone 'Asia/Seoul')::date <= e.prereg_end_date)
    ) then 'prereg'
    else 'full'
  end into v_period;

  if v_deposit.received_at is not null then
    select case
      when exists (
        select 1 from public.events e
        where e.campus_id = v_campus_id
          and e.prereg_amount is not null
          and ((v_deposit.received_at at time zone 'Asia/Seoul')::date <= e.prereg_end_date)
      ) then 'prereg'
      else 'full'
    end into v_received_period;
  end if;
  if v_received_period is not null
     and v_period <> v_received_period then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'period_boundary',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;

  with candidates as (
    select
      ep.id as event_payment_id,
      e.id as event_id,
      ep.user_id,
      case
        when ((v_deposit.deposited_at at time zone 'Asia/Seoul')::date
              <= e.prereg_end_date)
             and ep.amount_override is null
             and ep.payment_state = 'none'
             and v_deposit.amount = e.prereg_amount
        then 'prereg'
        when ((v_deposit.deposited_at at time zone 'Asia/Seoul')::date
              <= e.prereg_end_date)
             and ep.amount_override is null
             and ep.payment_state = 'none'
             and v_deposit.amount =
                 coalesce(ep.amount_override, e.amount) - e.prereg_discount
        then 'prereg_and_balance'
        when ((v_deposit.deposited_at at time zone 'Asia/Seoul')::date
              > e.prereg_end_date)
             and ep.payment_state = 'prereg_paid'
             and v_deposit.amount =
                 coalesce(ep.amount_override, e.amount)
                 - e.prereg_discount
                 - e.prereg_amount
        then 'balance'
        when ((v_deposit.deposited_at at time zone 'Asia/Seoul')::date
              > e.prereg_end_date)
             and ep.payment_state = 'none'
             and v_deposit.amount =
                 coalesce(ep.amount_override, e.amount)
        then 'full'
        else null
      end as payment_type
    from public.event_payments ep
    join public.events e on e.id = ep.event_id
    join public.profiles p on p.id = ep.user_id
    where e.campus_id = v_campus_id
      and e.prereg_amount is not null
      and p.is_approved
      and p.deactivated_at is null
      and private.depositor_name_matches(
        v_dep_norm,
        private.normalize_depositor_name(
          private.render_event_deposit_name(e.deposit_name, p.name, p.student_id)
        )
      )
  )
  select
    count(*)::int,
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'event_payment_id', event_payment_id,
          'event_id', event_id,
          'user_id', user_id,
          'payment_type', payment_type
        )
        order by event_payment_id
      ) filter (where payment_type is not null),
      '[]'::jsonb
    )
  into v_count, v_snapshot
  from candidates
  where payment_type is not null;

  if v_count = 0 then
    if exists (
      select 1
      from public.event_payments ep
      join public.events e on e.id = ep.event_id
      join public.profiles p on p.id = ep.user_id
      where e.campus_id = v_campus_id
        and e.prereg_amount is not null
        and private.depositor_name_matches(
          v_dep_norm,
          private.normalize_depositor_name(
            private.render_event_deposit_name(e.deposit_name, p.name, p.student_id)
          )
        )
    ) then
      update public.bank_deposits
      set status = 'unmatched',
          match_reason = 'no_candidate',
          candidate_snapshot = null,
          matched_at = null,
          matched_by = null
      where id = v_deposit.id;
      return 'unmatched';
    end if;
    return private.match_and_confirm_deposit_legacy(p_deposit_id);
  end if;

  if v_count > 1 then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = 'multiple_candidates',
        candidate_snapshot = v_snapshot,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  select
    (x ->> 'event_id')::uuid as event_id,
    (x ->> 'event_payment_id')::uuid as event_payment_id,
    x ->> 'payment_type' as payment_type
  into v_candidate
  from jsonb_array_elements(v_snapshot) as x
  limit 1;

  if v_candidate.payment_type = 'prereg' then
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_deposit_id = v_deposit.id,
        prereg_paid_amount = (
          select prereg_amount from public.events
          where id = v_candidate.event_id
        )
    where id = v_candidate.event_payment_id
      and payment_state = 'none';
  elsif v_candidate.payment_type = 'prereg_and_balance' then
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_deposit_id = v_deposit.id,
        prereg_paid_amount = (
          select prereg_amount from public.events
          where id = v_candidate.event_id
        ),
        is_paid = true,
        paid_at = now(),
        confirmed_by = auth.uid(),
        confirmed_deposit_id = v_deposit.id,
        paid_amount = v_deposit.amount,
        paid_whole_total = true
    where id = v_candidate.event_payment_id
      and payment_state = 'none';
  elsif v_candidate.payment_type = 'balance' then
    update public.event_payments
    set is_paid = true,
        paid_at = now(),
        confirmed_by = auth.uid(),
        confirmed_deposit_id = v_deposit.id,
        paid_amount = v_deposit.amount
    where id = v_candidate.event_payment_id
      and payment_state = 'prereg_paid';
  else
    update public.event_payments
    set is_paid = true,
        paid_at = now(),
        confirmed_by = auth.uid(),
        confirmed_deposit_id = v_deposit.id,
        paid_amount = v_deposit.amount
    where id = v_candidate.event_payment_id
      and payment_state = 'none';
  end if;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = 'state_race',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  update public.bank_deposits
  set status = 'auto_matched',
      match_reason = 'event_' || v_candidate.payment_type,
      candidate_snapshot = v_snapshot,
      matched_at = now(),
      matched_by = null
  where id = v_deposit.id;
  return 'auto_matched';
end;
$$;

revoke execute on function private.match_and_confirm_deposit(uuid)
from public, anon, authenticated;

drop trigger if exists event_payments_sync_deposit_unlink_delete on public.event_payments;
create trigger event_payments_sync_deposit_unlink_delete
  after delete on public.event_payments
  for each row execute function private.sync_deposit_after_unlink();
