-- =============================================================================
-- 기존 이벤트를 가등록 이벤트로 전환 + 완등록금을 "실제로 기록된 가등록 입금액" 기준으로 계산
--
--   * 완등록금(남은 금액) = 할인 적용 총액 - 기록된 prereg_paid_amount (이벤트 설정 prereg_amount 가 아님).
--     정상 경로(가등록 입금 확인)에서는 기록액 == 설정이라 결과가 같다. 전환으로 만든 가등록 행만 다를 수 있다.
--     기록액이 할인 총액 이상이면 남은 완등록금은 0 이고 완등록금 확인은 거절한다.
--   * admin_convert_event_to_prereg: 이벤트 수정과 이미 낸 행 재분류를 한 트랜잭션으로 한다.
--       완등록으로: 이미 낸 행은 완납 유지(낸 금액만 기록, 할인 없음)
--       가등록으로: 낸 금액 >= 할인 총액이면 완납 유지, 아니면 가등록 입금 상태로 바꾸고 낸 금액을 가등록 입금액으로 기록
--     낸 금액 = coalesce(paid_amount, amount_override, 수정 전 이벤트 금액).
--     paid_amount 가 비어 있는 옛 행은 events_freeze_paid_amounts 트리거(20261025)가 이벤트 UPDATE 직후 고정한다.
--     (재분류 UPDATE 는 그 뒤에 실행되므로 같은 값을 다시 계산하지 않고 고정된 값을 읽는다.)
--   * 입금이 연결된 행도 한 번의 UPDATE 로 confirmed_deposit_id -> prereg_deposit_id 로 옮겨,
--     sync_deposit_after_unlink 가 연결이 끊긴 순간을 보지 않게 한다(입금은 matched 유지).
--
-- 잠금 순서(admin_convert_event_to_prereg): events 행 -> event_payments(id순).
--   (다른 구간의 캠퍼스 advisory lock -> textbook_orders -> event_payments -> bank_deposits 순서와 어긋나지 않게
--    bank_deposits 는 건드리지 않는다. 연결된 입금 행은 유지되므로 잠글 필요가 없다.)
-- =============================================================================

-- -----------------------------------------------------------------------------
-- get_event_payment_amount: 가등록 입금 상태의 완등록금은 기록된 가등록 입금액 기준
-- -----------------------------------------------------------------------------
create or replace function public.get_event_payment_amount(
  p_event_id uuid,
  p_event_payment_id uuid,
  p_deposit_date date default null,
  p_deposit_amount integer default null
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
  v_prereg_amount integer;
  v_discount integer;
  v_end_date date;
  v_full integer;
  v_state text;
  v_prereg_paid boolean;
  v_prereg_paid_amount integer;
  v_discounted integer;
  v_balance integer;
  v_recorded_balance integer;
begin
  select e.prereg_amount, e.prereg_discount, e.prereg_end_date,
         coalesce(ep.amount_override, e.amount), ep.payment_state,
         ep.prereg_paid_at is not null, ep.prereg_paid_amount
  into v_prereg_amount, v_discount, v_end_date, v_full, v_state, v_prereg_paid,
       v_prereg_paid_amount
  from public.event_payments ep
  join public.events e on e.id = ep.event_id
  where ep.id = p_event_payment_id and e.id = p_event_id;
  if not found then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;

  if v_prereg_amount is null then
    period := case when p_deposit_date is null then 'none' else 'full' end;
    payable_type := 'full';
    expected_amount := v_full;
    -- 가등록 설정이 꺼진 이벤트에 가등록 입금이 남아 있으면 그만큼 뺀 금액이 남은 금액이다(0 미만 없음).
    remaining := case
      when v_state = 'full_paid' then 0
      else greatest(v_full - coalesce(v_prereg_paid_amount, 0), 0)
    end;
    return next;
    return;
  end if;

  v_discounted := v_full - v_discount;
  -- 설정 기준 잔금(가등록/합산을 받을 수 있는지)과 기록 기준 잔금(가등록 입금 후 남은 금액)을 나눠 본다.
  v_balance := v_discounted - v_prereg_amount;
  v_recorded_balance := v_discounted - coalesce(v_prereg_paid_amount, v_prereg_amount);

  period := case
    when p_deposit_date is null then 'none'
    when p_deposit_date <= v_end_date then 'prereg'
    else 'full'
  end;

  if v_state = 'full_paid' then
    payable_type := 'full';
    expected_amount := case when v_prereg_paid then v_discounted else v_full end;
    remaining := 0;
  elsif v_state = 'prereg_paid' then
    payable_type := 'balance';
    expected_amount := greatest(v_recorded_balance, 0);
    remaining := greatest(v_recorded_balance, 0);
  elsif period = 'prereg' and v_balance > 0 and p_deposit_amount = v_discounted then
    payable_type := 'prereg_and_balance';
    expected_amount := v_discounted;
    remaining := v_discounted;
  elsif period = 'prereg' then
    payable_type := 'prereg';
    expected_amount := v_prereg_amount;
    remaining := v_prereg_amount;
  else
    payable_type := 'full';
    expected_amount := v_full;
    remaining := v_full;
  end if;

  if v_state = 'none' and v_balance <= 0 then
    expected_amount := 0;
    remaining := 0;
  end if;
  return next;
end;
$$;

-- 자동 매칭: 받을 금액이 0 이면 후보가 아니다.
create or replace function private.event_auto_match_type(
  p_event_id uuid,
  p_payment_id uuid,
  p_date date,
  p_amount integer
)
returns text
language sql
stable
set search_path = ''
as $$
  select case
    when r.expected_amount <= 0 or r.expected_amount is distinct from p_amount then null
    when r.period = 'prereg'
         and r.payable_type in ('prereg', 'prereg_and_balance')
         and ep.amount_override is null then r.payable_type
    when r.period = 'full'
         and (r.payable_type = 'balance'
              or (r.payable_type = 'full' and ep.payment_state = 'none')) then r.payable_type
  end
  from public.event_payments ep
  cross join lateral public.get_event_payment_amount(p_event_id, p_payment_id, p_date, p_amount) r
  where ep.id = p_payment_id;
$$;

-- -----------------------------------------------------------------------------
-- admin_set_event_payment_paid: 완등록금은 기록된 가등록 입금액 기준, 0 이면 거절
-- -----------------------------------------------------------------------------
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
  v_amount integer;
  v_required_state text;
begin
  if p_payment_type not in ('prereg', 'balance', 'full', 'prereg_and_balance') then
    raise exception '유효하지 않은 송금 유형입니다.';
  end if;

  select * into v_payment from public.event_payments where id = p_payment_id for update;
  if not found then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  select * into v_event from public.events where id = v_payment.event_id;
  if private.can_admin_campus(v_event.campus_id) is not true then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if v_payment.payment_state <> p_expected_state then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.' using errcode = 'P0009';
  end if;

  if v_event.prereg_amount is null and v_payment.payment_state = 'prereg_paid' then
    raise exception '가등록 설정이 꺼진 이벤트의 가등록 입금 건입니다. 가등록 입금 확인을 먼저 취소해 주세요.';
  end if;
  v_required_state := case when p_payment_type = 'balance' then 'prereg_paid' else 'none' end;
  if v_payment.payment_state <> v_required_state then
    raise exception '현재 상태에서는 확인할 수 없는 송금 유형입니다.';
  end if;

  v_full := coalesce(v_payment.amount_override, v_event.amount);
  if v_event.prereg_amount is null then
    if p_payment_type <> 'full' then
      raise exception '가등록이 없는 이벤트는 전액만 확인할 수 있습니다.';
    end if;
    v_amount := v_full;
  else
    v_discounted := v_full - v_event.prereg_discount;
    if p_payment_type = 'balance' then
      -- 기록된 가등록 입금액 기준(전환으로 만든 가등록 행은 이벤트 설정과 다를 수 있다).
      v_balance := v_discounted - v_payment.prereg_paid_amount;
      if v_balance <= 0 then
        raise exception '낸 금액이 이미 할인 적용 금액 이상이라 남은 완등록금이 없습니다.';
      end if;
    else
      v_balance := v_discounted - v_event.prereg_amount;
      if p_payment_type <> 'full' and v_balance <= 0 then
        raise exception '회원 금액이 가등록 설정보다 낮아 가등록/잔금으로 확인할 수 없습니다.';
      end if;
    end if;
    v_amount := case p_payment_type
      when 'prereg' then v_event.prereg_amount
      when 'balance' then v_balance
      when 'prereg_and_balance' then v_discounted
      else v_full
    end;
  end if;

  perform private.apply_event_payment(p_payment_id, p_payment_type, null, v_amount);
  return 1;
end;
$$;

-- -----------------------------------------------------------------------------
-- admin_link_deposit_to_event: 남은 완등록금이 0 인 가등록 입금 건에는 입금을 연결하지 않는다.
-- -----------------------------------------------------------------------------
create or replace function public.admin_link_deposit_to_event(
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
  v_campus_id uuid;
  v_deposit public.bank_deposits;
  v_payment public.event_payments;
  v_event_campus uuid;
  v_event_found boolean;
  v_amount record;
begin
  select campus_id into v_campus_id from public.bank_deposits where id = p_deposit_id;
  if not found or private.can_admin_campus(v_campus_id) is not true then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;

  select ep.* into v_payment
  from public.event_payments ep
  where ep.id = p_event_payment_id
  for update;
  v_event_found := found;
  select e.campus_id into v_event_campus
  from public.events e where e.id = v_payment.event_id;

  select * into v_deposit from public.bank_deposits where id = p_deposit_id for update;
  if not found or private.can_admin_campus(v_deposit.campus_id) is not true then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;
  if v_deposit.status not in ('unmatched', 'ambiguous', 'undone', 'ignored')
     or v_deposit.amount is null then
    raise exception '연결할 수 없는 입금 상태입니다.';
  end if;
  if not v_event_found or v_event_campus <> v_deposit.campus_id then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if v_payment.is_paid then
    raise exception '이미 송금 확인된 대상입니다.';
  end if;
  if v_payment.payment_state = 'prereg_paid'
     and not exists (
       select 1 from public.events where id = v_payment.event_id and prereg_amount is not null
     ) then
    raise exception '가등록 설정이 꺼진 이벤트의 가등록 입금 건입니다. 가등록 입금 확인을 먼저 취소해 주세요.';
  end if;

  select * into v_amount
  from public.get_event_payment_amount(
    v_payment.event_id,
    v_payment.id,
    (v_deposit.deposited_at at time zone 'Asia/Seoul')::date,
    v_deposit.amount
  );
  if v_amount.payable_type = 'balance' and v_amount.remaining <= 0 then
    raise exception '낸 금액이 이미 할인 적용 금액 이상이라 남은 완등록금이 없습니다.';
  end if;
  if v_amount.expected_amount <> v_deposit.amount
     and coalesce(p_allow_amount_mismatch, false) is not true then
    raise exception '입금 금액과 선택한 이벤트 금액이 다릅니다. 금액 불일치를 확인한 뒤 다시 연결해 주세요.';
  end if;

  perform private.apply_event_payment(
    p_event_payment_id, v_amount.payable_type, p_deposit_id, v_deposit.amount
  );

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

-- -----------------------------------------------------------------------------
-- stamp_event_payment: 전환 RPC 가 옛 확인자를 가등록 확인자로 옮길 수 있게 한다.
--   트랜잭션 로컬 설정 private.keep_prereg_confirmed_by = 'on' 일 때만 UPDATE 가 넣은 prereg_confirmed_by 를 유지한다.
-- -----------------------------------------------------------------------------
create or replace function private.stamp_event_payment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.is_paid is distinct from old.is_paid then
    if new.is_paid then
      new.paid_at := now();
      new.confirmed_by := auth.uid();
    else
      new.paid_at := null;
      new.confirmed_by := null;
    end if;
  else
    new.paid_at := old.paid_at;
    new.confirmed_by := old.confirmed_by;
  end if;

  if tg_op = 'INSERT' or new.prereg_paid_at is distinct from old.prereg_paid_at then
    if tg_op = 'UPDATE'
       and coalesce(current_setting('private.keep_prereg_confirmed_by', true), '') = 'on' then
      null;
    else
      new.prereg_confirmed_by := case when new.prereg_paid_at is not null then auth.uid() end;
    end if;
  else
    new.prereg_confirmed_by := old.prereg_confirmed_by;
  end if;
  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- admin_convert_event_to_prereg
--   p_paid_as: 'full'(완등록으로) | 'prereg'(가등록으로). 가등록 설정이 이미 있으면 P0009.
-- -----------------------------------------------------------------------------
create function public.admin_convert_event_to_prereg(
  p_event_id uuid,
  p_title text,
  p_amount integer,
  p_due_date date,
  p_description text,
  p_deposit_name text,
  p_auto_enroll_new_members boolean,
  p_prereg_amount integer,
  p_prereg_discount integer,
  p_prereg_end_date date,
  p_paid_as text
)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_event public.events;
  v_converted integer := 0;
begin
  if p_paid_as is null or p_paid_as not in ('full', 'prereg') then
    raise exception '이미 낸 금액 처리 방식이 올바르지 않습니다.';
  end if;
  if p_prereg_amount is null or p_prereg_discount is null or p_prereg_end_date is null then
    raise exception '가등록금, 가등록 할인액, 가등록 종료일을 모두 입력해 주세요.';
  end if;

  select * into v_event from public.events where id = p_event_id for update;
  if not found or private.can_admin_campus(v_event.campus_id) is not true then
    raise exception '이벤트를 찾을 수 없습니다.';
  end if;
  if v_event.prereg_amount is not null
     or v_event.prereg_discount is not null
     or v_event.prereg_end_date is not null then
    raise exception '이미 가등록 이벤트입니다. 새로고침 후 다시 시도해 주세요.' using errcode = 'P0009';
  end if;

  perform 1 from public.event_payments where event_id = p_event_id order by id for update;

  -- 이벤트 UPDATE 직후 events_freeze_paid_amounts 가 낸 금액이 비어 있는 옛 완납 행을 수정 전 금액으로 고정한다.
  update public.events
  set title = p_title,
      amount = p_amount,
      due_date = p_due_date,
      description = p_description,
      deposit_name = coalesce(p_deposit_name, ''),
      auto_enroll_new_members = coalesce(p_auto_enroll_new_members, false),
      prereg_amount = p_prereg_amount,
      prereg_discount = p_prereg_discount,
      prereg_end_date = p_prereg_end_date
  where id = p_event_id;

  if p_paid_as = 'prereg' then
    -- 입금 연결을 가등록 슬롯으로 옮기는 일을 UPDATE 한 번으로 끝낸다(입금은 연결을 잃지 않는다).
    perform set_config('private.keep_prereg_confirmed_by', 'on', true);
    update public.event_payments ep
    set prereg_paid_at = ep.paid_at,
        prereg_paid_amount = coalesce(ep.paid_amount, ep.amount_override, v_event.amount),
        prereg_deposit_id = ep.confirmed_deposit_id,
        prereg_confirmed_by = ep.confirmed_by,
        is_paid = false,
        confirmed_deposit_id = null,
        paid_amount = null,
        paid_whole_total = false
    where ep.event_id = p_event_id
      and ep.is_paid
      and ep.prereg_paid_at is null
      and coalesce(ep.paid_amount, ep.amount_override, v_event.amount) > 0
      and coalesce(ep.paid_amount, ep.amount_override, v_event.amount)
          < coalesce(ep.amount_override, p_amount) - p_prereg_discount;
    get diagnostics v_converted = row_count;
    perform set_config('private.keep_prereg_confirmed_by', 'off', true);
  end if;

  return v_converted;
end;
$$;

revoke execute on function
  public.admin_convert_event_to_prereg(
    uuid, text, integer, date, text, text, boolean, integer, integer, date, text
  )
from public, anon;
grant execute on function
  public.admin_convert_event_to_prereg(
    uuid, text, integer, date, text, text, boolean, integer, integer, date, text
  )
to authenticated;
