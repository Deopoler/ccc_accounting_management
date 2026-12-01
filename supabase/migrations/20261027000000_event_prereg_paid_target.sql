-- 가등록 전환에서 이미 완납으로 남는 행은 낸 금액을 목표 금액으로 본다.
-- 20261026 의 admin_convert_event_to_prereg 를 그대로 두고 마지막에 개인 금액 맞춤 한 단계만 더한다.

create or replace function public.admin_convert_event_to_prereg(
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

  -- 완등록으로 남은 행(완등록으로 처리, 또는 가등록으로 골랐지만 낸 금액이 할인 적용 합계 이상인 행)은
  -- 낸 금액으로 끝난 것으로 본다: 목표 금액(개인 금액)을 낸 금액에 맞춰 차액과 미수가 생기지 않게 한다.
  -- 목표보다 많이 낸 행은 그대로 둔다(차액이 환불 기준으로 보인다).
  update public.event_payments ep
  set amount_override = ep.paid_amount
  where ep.event_id = p_event_id
    and ep.is_paid
    and ep.prereg_paid_at is null
    and ep.paid_amount is not null
    and ep.paid_amount < coalesce(ep.amount_override, p_amount);

  return v_converted;
end;
$$;
