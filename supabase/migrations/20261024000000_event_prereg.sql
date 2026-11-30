-- =============================================================================
-- 이벤트 가등록(가등록 -> 완등록)
--
--   * events: prereg_amount(가등록 입금액) / prereg_discount(가등록 할인) / prereg_end_date(가등록 마감일)
--     세 값은 모두 null 이거나 모두 값이 있어야 한다. 값이 없으면 기존 이벤트와 똑같이 동작한다.
--   * event_payments: 가등록 입금 슬롯(prereg_*)과 기록된 총 납부액(paid_amount)을 추가한다.
--     is_paid / confirmed_deposit_id 는 기존대로 "완납"과 그 입금을 뜻한다.
--       payment_state = full_paid(is_paid) > prereg_paid(가등록 입금만) > none
--     할인이 적용된 회원 = prereg_paid_at 이 있는 회원. 합산 입금(가등록+잔금 한 번에)은
--     두 슬롯을 같은 입금으로 채우고 paid_whole_total 을 켠다.
--   * 금액 규칙은 get_event_payment_amount 하나가 정한다(Dart 미러: lib/features/events/domain/event.dart).
--   * 송금 상태/개인 금액 변경은 관리자 RPC 로만 가능하다(CAS, 실패 시 P0009).
--   * 입금 후에도 이벤트 금액/할인/가등록 설정(끄기 포함)을 바꿀 수 있다. 기록된 납부액은 그대로 두고,
--     바뀐 설정 기준의 기대액과 기록액의 차이를 함수/요약 뷰로 보여준다.
--
-- 잠금 순서(전 구간 공통): 캠퍼스 매칭 advisory lock -> textbook_orders(id순) -> event_payments(id순) -> bank_deposits.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- events
-- -----------------------------------------------------------------------------
alter table public.events
  add column prereg_amount integer,
  add column prereg_discount integer,
  add column prereg_end_date date;

alter table public.events
  add constraint events_prereg_all_or_none check (
    (prereg_amount is null and prereg_discount is null and prereg_end_date is null)
    or (prereg_amount is not null and prereg_discount is not null and prereg_end_date is not null)
  ),
  add constraint events_prereg_discount check (
    prereg_discount is null or (prereg_discount >= 0 and prereg_discount < amount)
  ),
  -- 잔금(amount - discount - prereg_amount)은 항상 0보다 커야 한다.
  add constraint events_prereg_amount check (
    prereg_amount is null or (prereg_amount > 0 and prereg_amount < amount - prereg_discount)
  ),
  add constraint events_prereg_end_before_due check (
    prereg_end_date is null or (due_date is not null and prereg_end_date < due_date)
  );

grant insert (prereg_amount, prereg_discount, prereg_end_date),
      update (prereg_amount, prereg_discount, prereg_end_date)
  on public.events to authenticated;

-- -----------------------------------------------------------------------------
-- event_payments
-- -----------------------------------------------------------------------------
alter table public.event_payments
  add column prereg_deposit_id uuid references public.bank_deposits (id) on delete set null,
  add column prereg_paid_at timestamptz,
  add column prereg_confirmed_by uuid references public.profiles (id) on delete set null,
  add column prereg_paid_amount integer check (prereg_paid_amount is null or prereg_paid_amount > 0),
  -- 완납으로 기록된 총 납부액. 레거시 행은 null (coalesce(amount_override, events.amount) 로 대체).
  add column paid_amount integer check (paid_amount is null or paid_amount >= 0),
  add column paid_whole_total boolean not null default false,
  add column payment_state text generated always as (
    case
      when is_paid then 'full_paid'
      when prereg_paid_at is not null then 'prereg_paid'
      else 'none'
    end
  ) stored,
  add constraint event_payments_prereg_slot check (
    (prereg_paid_at is null) = (prereg_paid_amount is null)
    and (prereg_deposit_id is null or prereg_paid_at is not null)
  ),
  add constraint event_payments_whole_total check (
    not paid_whole_total or (is_paid and prereg_paid_at is not null)
  );

create unique index event_payments_prereg_deposit_unique
  on public.event_payments (prereg_deposit_id)
  where prereg_deposit_id is not null;

-- -----------------------------------------------------------------------------
-- 금액 규칙: 기간 / 지불 유형 / 기대 금액 (단일 기준)
--   기간: 입금일(Asia/Seoul 날짜, 호출자가 계산해 넘김) <= prereg_end_date 이면 prereg, 이후 full.
--         날짜가 없으면 none. 가등록이 없는 이벤트는 날짜가 있으면 항상 full(유형 full, 기대 금액 = 유효 전체 금액).
--   유형: 완납이면 full, 가등록 입금 상태면 balance, 아니면 가등록 기간 prereg / 그 외 full.
--         가등록 기간 + 미입금 상태에서 p_deposit_amount 가 할인 총액이면 prereg_and_balance (합산).
--   개인 금액이 너무 낮아 할인 총액/잔금이 0 이하가 되면 expected/remaining 은 0 (자동 매칭 불가, 수동만).
-- -----------------------------------------------------------------------------
create function public.get_event_payment_amount(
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
  v_balance := v_discounted - v_prereg_amount;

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
    expected_amount := v_balance;
    remaining := v_balance;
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

  if v_balance <= 0 and v_state <> 'full_paid' then
    expected_amount := 0;
    remaining := 0;
  end if;
  return next;
end;
$$;

revoke execute on function public.get_event_payment_amount(uuid, uuid, date, integer) from public, anon;
grant execute on function public.get_event_payment_amount(uuid, uuid, date, integer) to authenticated;

-- 자동 매칭이 허용하는 지불 유형. 허용되지 않으면 null.
--   가등록 기간: 미입금 + 개인 금액 없음 + (가등록 입금액 | 할인 총액) 정확히 일치 -> prereg | prereg_and_balance
--   이후 기간:   가등록 입금 상태 + 잔금 일치 -> balance, 미입금 + 유효 전체 금액 일치 -> full
--   가등록이 없는 이벤트는 기존처럼 금액만 일치하면 full.
create function private.event_auto_match_type(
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
    when r.expected_amount is distinct from p_amount then null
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

-- 지불 한 건을 기록한다. 필요한 현재 상태가 아니면 P0009. 금액은 실제로 기록할 금액(입금액 또는 기대 금액).
--   prereg: 가등록 슬롯, balance: 잔금 -> 완납, full: 전액 -> 완납, prereg_and_balance: 두 슬롯 한 번에(합산).
create function private.apply_event_payment(
  p_payment_id uuid,
  p_type text,
  p_deposit_id uuid,
  p_amount integer
)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_prereg_amount integer;
  v_updated integer;
begin
  select e.prereg_amount into v_prereg_amount
  from public.event_payments ep
  join public.events e on e.id = ep.event_id
  where ep.id = p_payment_id;

  update public.event_payments
  set prereg_paid_at = case
        when p_type in ('prereg', 'prereg_and_balance') then now() else prereg_paid_at end,
      prereg_deposit_id = case
        when p_type in ('prereg', 'prereg_and_balance') then p_deposit_id else prereg_deposit_id end,
      prereg_paid_amount = case p_type
        when 'prereg' then p_amount
        when 'prereg_and_balance' then v_prereg_amount
        else prereg_paid_amount end,
      is_paid = p_type <> 'prereg',
      confirmed_deposit_id = case when p_type <> 'prereg' then p_deposit_id else confirmed_deposit_id end,
      paid_amount = case p_type
        when 'prereg' then paid_amount
        when 'balance' then prereg_paid_amount + p_amount
        else p_amount end,
      paid_whole_total = p_type = 'prereg_and_balance'
  where id = p_payment_id
    and payment_state = case when p_type = 'balance' then 'prereg_paid' else 'none' end;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.' using errcode = 'P0009';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- 트리거: 기록 시각/확인자, 해제 시 남는 값 정리, 입금 상태 동기화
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
    new.prereg_confirmed_by := case when new.prereg_paid_at is not null then auth.uid() end;
  else
    new.prereg_confirmed_by := old.prereg_confirmed_by;
  end if;
  return new;
end;
$$;

-- 완납/가등록 입금이 해제되면 그에 딸린 입금 연결과 금액 기록을 함께 비운다.
create or replace function private.clear_event_payment_deposit_on_unpay()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if not new.is_paid then
    new.confirmed_deposit_id := null;
    new.paid_amount := null;
  end if;
  if new.prereg_paid_at is null then
    new.prereg_deposit_id := null;
    new.prereg_paid_amount := null;
  end if;
  if not new.is_paid or new.prereg_paid_at is null then
    new.paid_whole_total := false;
  end if;
  return new;
end;
$$;

drop trigger event_payments_clear_deposit_on_unpay on public.event_payments;
create trigger event_payments_clear_deposit_on_unpay
  before update of is_paid, prereg_paid_at on public.event_payments
  for each row execute function private.clear_event_payment_deposit_on_unpay();

-- 연결이 모두 해제된 입금을 undone 처리한다.
--   textbook_orders / event_payments UPDATE: 바뀐(해제된) 입금 연결만 검사한다. (기존 동작)
--   event_payments DELETE: 가등록 이벤트의 송금 행(가등록 입금 기록이 있거나 가등록 이벤트)만 검사한다.
--     그 외 행(기존 이벤트)은 기존처럼 삭제해도 입금 상태를 유지한다.
create or replace function private.sync_deposit_after_unlink()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
  v_id uuid;
  v_status text;
begin
  if tg_op = 'DELETE' then
    if old.prereg_paid_at is null
       and not exists (
         select 1 from public.events where id = old.event_id and prereg_amount is not null
       ) then
      return null;
    end if;
    v_ids := array[old.confirmed_deposit_id, old.prereg_deposit_id];
  elsif tg_table_name = 'event_payments' then
    v_ids := array[
      case when new.confirmed_deposit_id is distinct from old.confirmed_deposit_id
           then old.confirmed_deposit_id end,
      case when new.prereg_deposit_id is distinct from old.prereg_deposit_id
           then old.prereg_deposit_id end
    ];
  else
    v_ids := array[
      case when new.confirmed_deposit_id is distinct from old.confirmed_deposit_id
           then old.confirmed_deposit_id end
    ];
  end if;

  foreach v_id in array v_ids loop
    if v_id is null then
      continue;
    end if;

    select status into v_status
    from public.bank_deposits
    where id = v_id
    for update;

    if found
       and v_status in ('auto_matched', 'manual_matched')
       and not exists (select 1 from public.textbook_orders where confirmed_deposit_id = v_id)
       and not exists (
         select 1 from public.event_payments
         where confirmed_deposit_id = v_id or prereg_deposit_id = v_id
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
  return null;
end;
$$;

create trigger event_payments_sync_deposit_unlink_delete
  after delete on public.event_payments
  for each row execute function private.sync_deposit_after_unlink();

-- -----------------------------------------------------------------------------
-- 관리자 RPC (현금 확인 / 되돌리기 / 개인 금액)
-- -----------------------------------------------------------------------------
create function public.admin_set_event_payment_paid(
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
    v_balance := v_discounted - v_event.prereg_amount;
    if p_payment_type <> 'full' and v_balance <= 0 then
      raise exception '회원 금액이 가등록 설정보다 낮아 가등록/잔금으로 확인할 수 없습니다.';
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

-- 되돌리기. expected_state 는 되돌릴 대상의 현재 상태.
--   full_paid: 완납 해제(잔금 해제 -> prereg_paid). 합산(paid_whole_total 또는 두 슬롯이 같은 입금)이면 두 슬롯 모두 해제.
--   prereg_paid: 가등록 입금 해제 -> none. (완납 상태에서는 잔금을 먼저 해제해야 하므로 이 경로가 아니다.)
create function public.admin_undo_event_payment_paid(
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
  v_updated integer;
begin
  select * into v_payment from public.event_payments where id = p_payment_id for update;
  if not found
     or private.can_admin_campus(
       (select campus_id from public.events where id = v_payment.event_id)
     ) is not true then
    raise exception '이벤트 송금 대상을 찾을 수 없습니다.';
  end if;
  if v_payment.payment_state <> p_expected_state
     or p_expected_state not in ('prereg_paid', 'full_paid') then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.' using errcode = 'P0009';
  end if;

  -- 남은 입금 연결/금액 기록은 clear_event_payment_deposit_on_unpay, 입금 상태는 sync_deposit_after_unlink 가 정리한다.
  update public.event_payments
  set is_paid = false,
      prereg_paid_at = case
        when p_expected_state = 'prereg_paid'
          or paid_whole_total
          or (prereg_deposit_id is not null and prereg_deposit_id = confirmed_deposit_id)
        then null
        else prereg_paid_at
      end
  where id = p_payment_id
    and payment_state = p_expected_state;

  get diagnostics v_updated = row_count;
  if v_updated <> 1 then
    raise exception '송금 상태가 변경됨, 다시 확인해 주세요.' using errcode = 'P0009';
  end if;
  return v_updated;
end;
$$;

create function public.admin_set_event_payment_override(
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
  v_event_id uuid;
  v_updated integer;
begin
  select event_id into v_event_id from public.event_payments where id = p_payment_id for update;
  if not found
     or private.can_admin_campus((select campus_id from public.events where id = v_event_id)) is not true then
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
    raise exception '회원 금액이 변경됨, 다시 확인해 주세요.' using errcode = 'P0009';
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

-- 송금 상태 / 개인 금액은 위 RPC 로만 바꾼다. (events 의 가등록 컬럼은 위에서 따로 허용)
revoke update (is_paid, amount_override) on public.event_payments from authenticated;

-- -----------------------------------------------------------------------------
-- 수동 입금 연결: 지불 유형은 서버가 get_event_payment_amount 로 정한다.
--   금액이 기대 금액과 다르면 p_allow_amount_mismatch 가 있어야 하고, 그때도 서버가 정한 유형으로 기록한다.
--   기록 금액은 실제 입금액이다.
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
-- 입금 취소: 가등록 입금 / 잔금 입금 / 합산 입금을 각각 해제한다.
--   가등록 입금을 취소하려는데 별도 입금으로 잔금이 이미 완납 처리돼 있으면 거절한다.
-- -----------------------------------------------------------------------------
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
  select campus_id into v_campus_id from public.bank_deposits where id = p_deposit_id;
  if not found or private.can_admin_campus(v_campus_id) is not true then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;

  -- 잠금 순서 통일: 연결된 주문/송금 id 를 잠금 없이 읽고 id 순으로 먼저 잠근 뒤 bank_deposits 를 잠근다.
  select coalesce(array_agg(id order by id), '{}'::uuid[]) into v_order_ids
  from public.textbook_orders
  where confirmed_deposit_id = p_deposit_id;

  select coalesce(array_agg(id order by id), '{}'::uuid[]) into v_payment_ids
  from public.event_payments
  where confirmed_deposit_id = p_deposit_id or prereg_deposit_id = p_deposit_id;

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

  select * into v_deposit from public.bank_deposits where id = p_deposit_id for update;
  if not found or private.can_admin_campus(v_deposit.campus_id) is not true then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;
  if v_deposit.status not in ('auto_matched', 'manual_matched') then
    raise exception '확인 완료된 입금만 취소할 수 있습니다.';
  end if;

  if exists (
    select 1 from public.event_payments
    where id = any (v_payment_ids)
      and prereg_deposit_id = p_deposit_id
      and is_paid
      and confirmed_deposit_id is distinct from p_deposit_id
  ) then
    raise exception '잔금 먼저 취소해 주세요.';
  end if;

  -- 먼저 deposit 을 undone 으로 바꿔 후속 주문/송금 UPDATE 의 sync 트리거가 중복 갱신하지 않게 한다.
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

  -- 남은 연결/금액 기록은 clear_event_payment_deposit_on_unpay 가 정리한다.
  if cardinality(v_payment_ids) > 0 then
    update public.event_payments
    set is_paid = is_paid and confirmed_deposit_id is distinct from p_deposit_id,
        prereg_paid_at = case
          when prereg_deposit_id is not distinct from p_deposit_id then null
          else prereg_paid_at
        end
    where id = any (v_payment_ids);
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- 입금 시각 추정 표시: 알림에 입금 시각이 없으면 수집 시각(now)으로 대신하는데, 이 값은 입금일이 아니다.
--   deposited_at_inferred 로 구분하고, 가등록 이벤트 후보가 있으면 자동 확인하지 않는다(period_unknown).
--   아래 ingest_bank_deposit 는 20261022000000 의 본문과 같고 deposited_at_inferred 기록만 추가했다.
-- -----------------------------------------------------------------------------
alter table public.bank_deposits
  add column deposited_at_inferred boolean not null default false;

create or replace function public.ingest_bank_deposit(
  p_campus_id uuid,
  p_parse_kind text,
  p_bank_code text default 'toss',
  p_dedupe_key text default null,
  p_raw_hash text default null,
  p_deposited_at timestamptz default null,
  p_depositor_name text default null,
  p_amount integer default null,
  p_raw_title text default null,
  p_raw_text text default null,
  p_raw_package text default null,
  p_reason text default null
)
returns table (status text, deposit_id uuid)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_settings public.campus_deposit_settings;
  v_now timestamptz := now();
  v_deposited_at timestamptz := coalesce(p_deposited_at, v_now);
  v_inferred boolean := p_deposited_at is null;
  v_existing_id uuid;
  v_near_dup_id uuid;
  v_id uuid;
  v_final_status text;
begin
  if p_parse_kind not in ('ping', 'ignored', 'unparsed', 'masked_deposit', 'deposit') then
    raise exception '올바르지 않은 수집 상태입니다.';
  end if;

  select * into v_settings
  from public.campus_deposit_settings
  where campus_id = p_campus_id
  for update;

  if not found or not v_settings.enabled or char_length(btrim(v_settings.account_label)) = 0 then
    return query select 'disabled'::text, null::uuid;
    return;
  end if;

  if v_settings.rate_window_start is null
     or v_settings.rate_window_start <= v_now - interval '1 minute' then
    update public.campus_deposit_settings
    set rate_window_start = v_now,
        rate_window_count = 1,
        last_received_at = v_now
    where campus_id = p_campus_id;
  elsif v_settings.rate_window_count >= 60 then
    return query select 'rate_limited'::text, null::uuid;
    return;
  else
    update public.campus_deposit_settings
    set rate_window_count = v_settings.rate_window_count + 1,
        last_received_at = v_now
    where campus_id = p_campus_id;
  end if;

  perform private.purge_expired_raw_deposits(p_campus_id);

  if p_parse_kind = 'ping' then
    return query select 'pong'::text, null::uuid;
    return;
  end if;

  if p_parse_kind = 'ignored' then
    update public.campus_deposit_settings
    set last_deposit_notification_at = v_now,
        last_ignored_at = v_now,
        last_ignored_reason = left(coalesce(nullif(btrim(p_reason), ''), 'ignored'), 50),
        ignored_count = ignored_count + 1
    where campus_id = p_campus_id;
    return query select 'ignored'::text, null::uuid;
    return;
  end if;

  if p_dedupe_key is null or p_raw_hash is null then
    raise exception '중복 방지 키가 필요합니다.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('deposit_match:' || p_campus_id::text, 0));

  select id into v_existing_id
  from public.bank_deposits
  where campus_id = p_campus_id and dedupe_key = p_dedupe_key
  for update;
  if found then
    update public.bank_deposits
    set duplicate_count = duplicate_count + 1,
        last_duplicate_at = v_now
    where id = v_existing_id;
    return query select 'duplicate'::text, v_existing_id;
    return;
  end if;

  update public.campus_deposit_settings
  set last_deposit_notification_at = v_now
  where campus_id = p_campus_id;

  select id into v_near_dup_id
  from public.bank_deposits
  where campus_id = p_campus_id
    and raw_hash = p_raw_hash
    and abs(extract(epoch from deposited_at - v_deposited_at)) <= 60
  order by received_at desc
  limit 1;

  if p_parse_kind = 'unparsed' then
    insert into public.bank_deposits (
      campus_id, dedupe_key, raw_hash, bank_code, status,
      deposited_at, deposited_at_inferred, raw_title, raw_text, raw_package, raw_expires_at,
      match_reason, duplicate_of_id
    )
    values (
      p_campus_id, p_dedupe_key, p_raw_hash, p_bank_code, 'unparsed',
      v_deposited_at,
      v_inferred,
      left(coalesce(p_raw_title, ''), 300),
      left(coalesce(p_raw_text, ''), 1000),
      left(coalesce(p_raw_package, ''), 100),
      v_now + interval '14 days',
      case
        when v_near_dup_id is not null then 'possible_duplicate'
        else left(coalesce(nullif(btrim(p_reason), ''), 'parse_failed'), 100)
      end,
      v_near_dup_id
    )
    returning id into v_id;

    perform private.notify_deposit_push(v_id, true);
    return query select 'unparsed'::text, v_id;
    return;
  end if;

  if p_parse_kind = 'masked_deposit' then
    if p_amount is null then
      raise exception '금액이 필요합니다.';
    end if;

    insert into public.bank_deposits (
      campus_id, dedupe_key, raw_hash, bank_code, status,
      depositor_name, amount, deposited_at, deposited_at_inferred,
      raw_title, raw_text, raw_package, raw_expires_at,
      match_reason, duplicate_of_id
    )
    values (
      p_campus_id, p_dedupe_key, p_raw_hash, p_bank_code,
      case when v_near_dup_id is not null then 'ambiguous' else 'unmatched' end,
      null,
      p_amount,
      v_deposited_at,
      v_inferred,
      left(coalesce(p_raw_title, ''), 300),
      left(coalesce(p_raw_text, ''), 1000),
      left(coalesce(p_raw_package, ''), 100),
      v_now + interval '14 days',
      case
        when v_near_dup_id is not null then 'possible_duplicate'
        else left(coalesce(nullif(btrim(p_reason), ''), 'masked_depositor'), 100)
      end,
      v_near_dup_id
    )
    returning id into v_id;

    perform private.notify_deposit_push(v_id, true);
    return query select
      case when v_near_dup_id is not null then 'ambiguous'::text else 'unmatched'::text end,
      v_id;
    return;
  end if;

  if v_near_dup_id is not null then
    insert into public.bank_deposits (
      campus_id, dedupe_key, raw_hash, bank_code, status,
      depositor_name, amount, deposited_at, deposited_at_inferred, match_reason, duplicate_of_id
    )
    values (
      p_campus_id, p_dedupe_key, p_raw_hash, p_bank_code, 'ambiguous',
      left(btrim(coalesce(p_depositor_name, '')), 100),
      p_amount,
      v_deposited_at,
      v_inferred,
      'possible_duplicate',
      v_near_dup_id
    )
    returning id into v_id;

    perform private.notify_deposit_push(v_id, true);
    return query select 'ambiguous'::text, v_id;
    return;
  end if;

  insert into public.bank_deposits (
    campus_id, dedupe_key, raw_hash, bank_code, status,
    depositor_name, amount, deposited_at, deposited_at_inferred
  )
  values (
    p_campus_id, p_dedupe_key, p_raw_hash, p_bank_code, 'unmatched',
    left(btrim(coalesce(p_depositor_name, '')), 100),
    p_amount,
    v_deposited_at,
    v_inferred
  )
  returning id into v_id;

  begin
    v_final_status := private.match_and_confirm_deposit(v_id);
  exception when others then
    raise warning '입금 자동 매칭 오류(%): %', v_id, sqlerrm;
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'match_error',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_id;
    v_final_status := 'unmatched';
  end;

  perform private.notify_deposit_push(v_id, true);
  return query select v_final_status, v_id;
end;
$$;

-- -----------------------------------------------------------------------------
-- 자동 매칭 (20261022 의 match_and_confirm_deposit 를 가등록 규칙으로 확장)
--   * 이벤트 후보의 지불 유형/기간 판정은 event_auto_match_type (= get_event_payment_amount) 이 한다.
--   * 기간은 이벤트별로 입금 시각(deposited_at)과 수신 시각(received_at) 각각의 Asia/Seoul 날짜로 판정하고,
--     두 판정이 다르면(가등록 마감일 경계) 자동 확인하지 않고 period_boundary 로 수동 처리한다.
--   * 입금 시각이 추정값(deposited_at_inferred)이면 가등록 이벤트 후보는 가등록 기간/완등록 기간 어느 쪽으로도
--     볼 수 있으므로 같은 방식으로 막고 period_unknown 으로 수동 처리한다. 가등록 없는 이벤트와 교재는 기존과 같다.
--   * 후보가 2건 이상이면 종류(교재/이벤트/가등록 이벤트)와 상관없이 모호함으로 처리한다.
-- 잠금 순서: 캠퍼스 매칭 advisory lock -> textbook_orders(id순) -> event_payments(id순) -> deposit 행.
-- -----------------------------------------------------------------------------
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
  v_dep_date date;
  v_recv_date date;
  v_count int;
  v_boundary boolean;
  v_has_event boolean;
  v_has_textbook boolean;
  v_snapshot jsonb;
  v_cand record;
  v_event_template text;
  v_has_homonym boolean := false;
  v_updated int := 0;
begin
  select campus_id into v_campus_id from public.bank_deposits where id = p_deposit_id;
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
  where e.campus_id = v_campus_id and not ep.is_paid
  order by ep.id
  for update of ep;

  select * into v_deposit from public.bank_deposits where id = p_deposit_id for update;
  if not found then
    raise exception '입금 내역을 찾을 수 없습니다.';
  end if;
  if v_deposit.amount is null then
    raise exception '해석되지 않은 입금은 자동 매칭할 수 없습니다.';
  end if;
  if v_deposit.status not in ('unmatched', 'ambiguous', 'undone') then
    raise exception '다시 매칭할 수 없는 상태입니다.';
  end if;

  if v_deposit.duplicate_of_id is not null and v_deposit.duplicate_cleared_at is null then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = 'possible_duplicate',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  if v_deposit.depositor_name is null then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'masked_depositor',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;

  v_dep_norm := private.normalize_depositor_name(v_deposit.depositor_name);
  if v_dep_norm = '' then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'empty_depositor_name',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;

  v_dep_date := (v_deposit.deposited_at at time zone 'Asia/Seoul')::date;
  v_recv_date := (v_deposit.received_at at time zone 'Asia/Seoul')::date;

  with candidates as (
    select
      'event'::text as kind,
      ep.user_id,
      e.id as event_id,
      ep.id as event_payment_id,
      null::uuid[] as order_ids,
      case
        when v_dep_norm = private.normalize_depositor_name(
          private.render_event_deposit_name(e.deposit_name, p.name, p.student_id)
        ) then 'exact'
        else 'prefix'
      end as match_mode,
      e.title || ' (' || p.name || ')' as label,
      v_deposit.amount as amount,
      t.by_deposited as payment_type,
      e.prereg_amount is not null as is_prereg,
      t.by_deposited is distinct from t.by_received as is_boundary
    from public.event_payments ep
    join public.events e on e.id = ep.event_id
    join public.profiles p on p.id = ep.user_id
    cross join lateral (
      select
        private.event_auto_match_type(
          e.id, ep.id,
          case when v_deposit.deposited_at_inferred and e.prereg_amount is not null
               then e.prereg_end_date else v_dep_date end,
          v_deposit.amount
        ) as by_deposited,
        private.event_auto_match_type(
          e.id, ep.id,
          case when v_deposit.deposited_at_inferred and e.prereg_amount is not null
               then e.prereg_end_date + 1 else v_recv_date end,
          v_deposit.amount
        ) as by_received
    ) t
    where e.campus_id = v_deposit.campus_id
      and not ep.is_paid
      and p.is_approved
      and p.deactivated_at is null
      and (t.by_deposited is not null or t.by_received is not null)
      and private.depositor_name_matches(
        v_dep_norm,
        private.normalize_depositor_name(
          private.render_event_deposit_name(e.deposit_name, p.name, p.student_id)
        )
      )

    union all

    select
      'textbook_single'::text as kind,
      o.user_id,
      null::uuid as event_id,
      null::uuid as event_payment_id,
      array[o.id] as order_ids,
      case
        when v_dep_norm = private.normalize_depositor_name(p.name) then 'exact'
        else 'prefix'
      end as match_mode,
      p.name || ' 교재 신청' as label,
      o.total_price as amount,
      null::text as payment_type,
      false as is_prereg,
      false as is_boundary
    from public.textbook_orders o
    join public.profiles p on p.id = o.user_id
    where o.campus_id = v_deposit.campus_id
      and o.status = 'requested'
      and o.total_price = v_deposit.amount
      and p.is_approved
      and p.deactivated_at is null
      and private.depositor_name_matches(v_dep_norm, private.normalize_depositor_name(p.name))

    union all

    select
      'textbook_round_sum'::text as kind,
      o.user_id,
      null::uuid as event_id,
      null::uuid as event_payment_id,
      array_agg(o.id order by o.id) as order_ids,
      case
        when v_dep_norm = private.normalize_depositor_name(p.name) then 'exact'
        else 'prefix'
      end as match_mode,
      p.name || ' 교재 합산 (' || count(*) || '건)' as label,
      sum(o.total_price)::int as amount,
      null::text as payment_type,
      false as is_prereg,
      false as is_boundary
    from public.textbook_orders o
    join public.profiles p on p.id = o.user_id
    where o.campus_id = v_deposit.campus_id
      and o.status = 'requested'
      and o.total_price > 0
      and p.is_approved
      and p.deactivated_at is null
      and private.depositor_name_matches(v_dep_norm, private.normalize_depositor_name(p.name))
    group by o.user_id, o.round_id, p.name
    having count(*) >= 2 and sum(o.total_price) = v_deposit.amount
  )
  select
    coalesce(bool_or(is_boundary), false),
    (count(*) filter (where not is_boundary))::int,
    coalesce(bool_or(kind = 'event') filter (where not is_boundary), false),
    coalesce(bool_or(kind <> 'event') filter (where not is_boundary), false),
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'kind', kind,
          'user_id', user_id,
          'event_id', event_id,
          'event_payment_id', event_payment_id,
          'order_ids', order_ids,
          'match_mode', match_mode,
          'label', label,
          'amount', amount,
          'payment_type', payment_type,
          'is_prereg', is_prereg
        )
        order by kind, event_payment_id, order_ids
      ) filter (where not is_boundary),
      '[]'::jsonb
    )
  into v_boundary, v_count, v_has_event, v_has_textbook, v_snapshot
  from (select * from candidates limit 20) limited;

  if v_boundary then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = case when v_deposit.deposited_at_inferred then 'period_unknown' else 'period_boundary' end,
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;

  if v_count = 0 then
    update public.bank_deposits
    set status = 'unmatched',
        match_reason = 'no_candidate',
        candidate_snapshot = null,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'unmatched';
  end if;

  if v_count > 1 then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = case
          when v_has_event and v_has_textbook then 'cross_type_conflict'
          else 'multiple_candidates'
        end,
        candidate_snapshot = v_snapshot,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  select
    x ->> 'kind' as kind,
    (x ->> 'user_id')::uuid as user_id,
    (x ->> 'event_id')::uuid as event_id,
    (x ->> 'event_payment_id')::uuid as event_payment_id,
    case
      when x -> 'order_ids' is null or jsonb_typeof(x -> 'order_ids') = 'null' then null::uuid[]
      else array(select jsonb_array_elements_text(x -> 'order_ids')::uuid)
    end as order_ids,
    x ->> 'match_mode' as match_mode,
    x ->> 'payment_type' as payment_type,
    (x ->> 'is_prereg')::boolean as is_prereg
  into v_cand
  from jsonb_array_elements(v_snapshot) as x
  limit 1;

  -- 비활성화된 동명이인 회원이 입금했을 가능성까지 고려해 승인된 동명이인이 있으면 검토로 보낸다.
  if v_cand.kind = 'event' then
    select deposit_name into v_event_template from public.events where id = v_cand.event_id;
    select exists (
      select 1 from public.profiles p2
      where p2.campus_id = v_deposit.campus_id
        and p2.id <> v_cand.user_id
        and p2.is_approved
        and private.depositor_name_matches(
          v_dep_norm,
          private.normalize_depositor_name(
            private.render_event_deposit_name(v_event_template, p2.name, p2.student_id)
          )
        )
    ) into v_has_homonym;
  else
    select exists (
      select 1 from public.profiles p2
      where p2.campus_id = v_deposit.campus_id
        and p2.id <> v_cand.user_id
        and p2.is_approved
        and private.depositor_name_matches(v_dep_norm, private.normalize_depositor_name(p2.name))
    ) into v_has_homonym;
  end if;

  if v_has_homonym then
    update public.bank_deposits
    set status = 'ambiguous',
        match_reason = 'same_name_members',
        candidate_snapshot = v_snapshot,
        matched_at = null,
        matched_by = null
    where id = v_deposit.id;
    return 'ambiguous';
  end if;

  if v_cand.kind = 'event' then
    -- 가등록 이벤트의 payment_type 은 상태 조건(CAS)과 함께 apply_event_payment 가 검증한다.
    perform private.apply_event_payment(
      v_cand.event_payment_id, v_cand.payment_type, v_deposit.id, v_deposit.amount
    );
  else
    update public.textbook_orders
    set status = 'paid',
        confirmed_deposit_id = v_deposit.id
    where id = any (v_cand.order_ids)
      and status = 'requested';
    get diagnostics v_updated = row_count;
    if v_updated <> cardinality(v_cand.order_ids) then
      raise exception '교재 신청 상태를 업데이트하지 못했습니다 (expected=%, actual=%).',
        cardinality(v_cand.order_ids), v_updated;
    end if;
  end if;

  update public.bank_deposits
  set status = 'auto_matched',
      match_reason = v_cand.match_mode || '_' || v_cand.kind
        || case when v_cand.is_prereg then '_' || v_cand.payment_type else '' end,
      candidate_snapshot = null,
      matched_at = now(),
      matched_by = null
  where id = v_deposit.id;

  return 'auto_matched';
end;
$$;

-- -----------------------------------------------------------------------------
-- 요약 뷰: 기존 컬럼은 그대로 두고 끝에만 컬럼을 추가한다.
--   가등록이 없는 이벤트(가등록 입금 기록도 없음)의 collected_amount / expected_amount 는 기존 계산과 같다.
--   가등록 이벤트(또는 가등록 입금이 기록된 행)는 기록된 납부액(가등록 입금 + 완납 총액)과 할인 적용 후 기대액으로 계산한다.
--   prereg_count: 가등록 입금자(잔금 여부 무관) / prereg_collected: 가등록 입금 합계
--   balance_paid_count: 가등록 후 완납한 회원(잔금 또는 합산) / full_paid_count: 가등록 없이 완납한 회원
--   collected_amount_v2: 모든 이벤트에 대해 기록된 납부액 기준 수금액
-- -----------------------------------------------------------------------------
create or replace view public.event_payment_summaries
with (security_invoker = true)
as
select
  e.id as event_id,
  count(p.id)::int as target_count,
  (count(p.id) filter (where p.is_paid))::int as paid_count,
  coalesce(sum(
    case
      when e.prereg_amount is not null or p.prereg_paid_at is not null
        then coalesce(p.paid_amount, coalesce(p.amount_override, e.amount))
      else coalesce(p.amount_override, e.amount)
    end
  ) filter (where p.is_paid), 0)::bigint
  + coalesce(sum(p.prereg_paid_amount) filter (where not p.is_paid), 0)::bigint
    as collected_amount,
  coalesce(sum(
    case
      when e.prereg_amount is not null and p.prereg_paid_at is not null
        then greatest(coalesce(p.amount_override, e.amount) - e.prereg_discount, 0)
      else coalesce(p.amount_override, e.amount)
    end
  ), 0)::bigint as expected_amount,
  (count(p.id) filter (where p.prereg_paid_at is not null))::int as prereg_count,
  coalesce(sum(p.prereg_paid_amount), 0)::bigint as prereg_collected,
  (count(p.id) filter (where p.is_paid and p.prereg_paid_at is not null))::int as balance_paid_count,
  (count(p.id) filter (where p.is_paid and p.prereg_paid_at is null))::int as full_paid_count,
  coalesce(sum(coalesce(p.paid_amount, coalesce(p.amount_override, e.amount))) filter (where p.is_paid), 0)::bigint
  + coalesce(sum(p.prereg_paid_amount) filter (where not p.is_paid), 0)::bigint
    as collected_amount_v2
from public.events e
left join public.event_payments p on p.event_id = e.id
group by e.id;

-- 새 private 함수는 API 롤이 직접 실행하지 못하게 한다.
revoke execute on function
  private.event_auto_match_type(uuid, uuid, date, integer),
  private.apply_event_payment(uuid, text, uuid, integer)
from public, anon, authenticated;
