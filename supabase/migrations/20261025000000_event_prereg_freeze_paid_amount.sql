-- 기존 이벤트를 가등록 이벤트로 바꾸거나, 가등록 이벤트의 전체 금액을 바꿀 때
-- 이미 완납한 행 중 낸 금액(paid_amount)이 비어 있는 옛 행에 바꾸기 직전 금액을 고정한다.
-- 그래야 전환 뒤에도 회원이 실제로 낸 금액으로 판단되고, 이후 금액 수정에 따라 바뀌지 않는다.
-- 이미 낸 금액이 기록된 행(가등록 입금, 새 방식 완납)은 건드리지 않는다.

create or replace function private.freeze_paid_amounts_on_event_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.event_payments
  set paid_amount = coalesce(amount_override, old.amount)
  where event_id = old.id
    and is_paid
    and paid_amount is null;
  return new;
end;
$$;

revoke execute on function private.freeze_paid_amounts_on_event_change()
from public, anon, authenticated;

drop trigger if exists events_freeze_paid_amounts on public.events;
create trigger events_freeze_paid_amounts
  after update of amount, prereg_amount, prereg_discount, prereg_end_date on public.events
  for each row
  when (
    new.prereg_amount is not null
    and (old.prereg_amount is null or new.amount is distinct from old.amount)
  )
  execute function private.freeze_paid_amounts_on_event_change();
