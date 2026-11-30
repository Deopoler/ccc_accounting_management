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
  add column payment_state text generated always as (
    case
      when is_paid then 'full_paid'
      when prereg_paid_at is not null then 'prereg_paid'
      else 'none'
    end
  ) stored;

create index event_payments_prereg_deposit_idx
  on public.event_payments (prereg_deposit_id)
  where prereg_deposit_id is not null;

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
      when v_event.prereg_end_date is not null
       and p_deposit_date <= v_event.prereg_end_date then 'prereg'
      else 'full'
    end if;
    payable_type := case when v_payment.is_paid then 'full' else 'full' end;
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
  where ep.id = p_payment_id;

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

  if p_payment_type = 'full' and p_expected_state = 'full_paid' then
    if v_payment.prereg_paid_at is not null and v_payment.prereg_deposit_id is not null then
      raise exception '잔금 먼저 취소';
    end if;
    update public.event_payments
    set is_paid = false,
        paid_at = null,
        confirmed_by = null,
        confirmed_deposit_id = null,
        paid_amount = null
    where id = p_payment_id and payment_state = p_expected_state;
    get diagnostics v_updated = row_count;
    if v_updated <> 1 then
      raise exception '송금 상태가 변경됨, 다시 확인해 주세요.'
        using errcode = 'P0009';
    end if;
    return v_updated;
  end if;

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
        paid_amount = v_discounted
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
  public.admin_set_event_payment_override(uuid, integer, integer)
from public, anon;
grant execute on function
  public.admin_set_event_payment_paid(uuid, text, text),
  public.admin_set_event_payment_override(uuid, integer, integer)
to authenticated;

revoke update (is_paid, amount_override, prereg_paid_at, prereg_deposit_id,
               prereg_confirmed_by, prereg_paid_amount, paid_amount)
on public.event_payments
from authenticated;

revoke update (is_paid)
on public.event_payments
from authenticated;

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
    case
      when e.prereg_amount is null then coalesce(p.paid_amount, coalesce(p.amount_override, e.amount))
      else coalesce(p.paid_amount, coalesce(p.amount_override, e.amount))
    end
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
     and v_payment.payment_state = 'none'
     and v_deposit.amount =
         coalesce(v_payment.amount_override, v_event.amount)
         - v_event.prereg_discount then
    v_expected :=
      coalesce(v_payment.amount_override, v_event.amount)
      - v_event.prereg_discount;
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'none'
     and v_deposit.amount = v_event.prereg_amount then
    v_expected := v_event.prereg_amount;
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'prereg_paid'
     and v_deposit.amount =
         coalesce(v_payment.amount_override, v_event.amount)
         - v_event.prereg_discount
         - v_event.prereg_amount then
    v_expected :=
      coalesce(v_payment.amount_override, v_event.amount)
      - v_event.prereg_discount
      - v_event.prereg_amount;
  end if;

  if v_deposit.amount <> v_expected
     and coalesce(p_allow_amount_mismatch, false) is not true then
    raise exception '입금 금액과 선택한 이벤트 금액이 다릅니다. 금액 불일치를 확인한 뒤 다시 연결해 주세요.';
  end if;

  if v_event.prereg_amount is not null
     and v_payment.payment_state = 'none'
     and v_deposit.amount = v_event.prereg_amount then
    update public.event_payments
    set prereg_paid_at = coalesce(prereg_paid_at, now()),
        prereg_confirmed_by = coalesce(prereg_confirmed_by, auth.uid()),
        prereg_deposit_id = p_deposit_id,
        prereg_paid_amount = v_event.prereg_amount
    where id = p_event_payment_id
      and payment_state = 'none';
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'prereg_paid'
     and v_deposit.amount = v_expected then
    update public.event_payments
    set is_paid = true,
        paid_amount = v_expected,
        confirmed_deposit_id = p_deposit_id
    where id = p_event_payment_id
      and payment_state = 'prereg_paid';
  elsif v_event.prereg_amount is not null
     and v_payment.payment_state = 'none'
     and v_deposit.amount =
         coalesce(v_payment.amount_override, v_event.amount)
         - v_event.prereg_discount then
    update public.event_payments
    set prereg_paid_at = now(),
        prereg_confirmed_by = auth.uid(),
        prereg_deposit_id = p_deposit_id,
        prereg_paid_amount = v_event.prereg_amount,
        is_paid = true,
        paid_amount =
          coalesce(v_payment.amount_override, v_event.amount)
          - v_event.prereg_discount,
        confirmed_deposit_id = p_deposit_id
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

grant update (prereg_amount, prereg_discount, prereg_end_date)
on public.events
to authenticated;
