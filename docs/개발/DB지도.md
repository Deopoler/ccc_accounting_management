# DB 지도

`supabase/migrations/` 기준 최신 스키마 · 함수 · 트리거 위치. SQL 함수는 여러 마이그레이션에서 재정의되므로 읽거나 수정할 때 아래 **최신 정의 파일**을 본다. 권한 표와 보안 원칙은 [권한과보안.md](권한과보안.md), 업무 로직은 [업무규칙.md](업무규칙.md) 참고.

## 스키마 · 롤 개요

- `public`: API 노출 스키마. 모든 테이블 RLS ON. `anon`은 테이블/뷰 권한 없음(`public.list_campuses`만 실행 가능).
- `private`: API 미노출. RLS 헬퍼, 트리거 함수, 내부 매칭/정리 함수 배치.
- `SECURITY DEFINER` 함수는 모두 `set search_path = ''` 고정, 뷰는 모두 `security_invoker = true` (`supabase/tests/security.test.mjs` 회귀 검사).

## 테이블 · 뷰

| 이름 | 생성/최신 정의 | 용도 · 핵심 메모 |
| --- | --- | --- |
| `public.campuses` | `20261009_campuses` | 캠퍼스 목록 · 로그인 도메인 · 송금 계좌(`bank_name`, `account_number`, `account_holder`) |
| `public.profiles` | `20260929_init` (확장: `1009`, `1018`) | 회원 프로필(`student_id`, `role`, `is_approved`, `must_change_password`, `campus_id`, `deactivated_at`) |
| `public.textbook_categories` | `20261004_textbook_categories` | 캠퍼스별 교재 카테고리 · 정렬 순서(`sort_order`) |
| `public.textbooks` | `20260929_init` (확장: `1004`, `1005`, `1009`) | 교재 목록(`price`, `is_active`, `category_id`, `sort_order`, `campus_id`) |
| `public.order_rounds` | `20261011_order_rounds` | 캠퍼스별 연속 신청 회차(`start_at`, `deadline_at`) |
| `public.textbook_orders` | `20260929_init` (확장: `1007`, `1009`, `1011`, `1021`) | 교재 신청(`status`, `total_price`, `round_id`, `round_start`, 배송/수령 컬럼, `confirmed_deposit_id`) |
| `public.textbook_order_items` | `20260929_init` | 신청 품목(`unit_price`, `quantity`). 클라이언트 직접 수정 불가(RPC 전용) |
| `public.events` | `20260929_init` (확장: `1003`, `1009`, `1020`, `1024`) | 이벤트(`amount`, `due_date`, `deposit_name`, `auto_enroll_new_members`, 가등록 3컬럼 `prereg_*`) |
| `public.event_payments` | `20260929_init` (확장: `1002`, `1021`, `1024`) | 송금 대상/기록(`is_paid`, `amount_override`, `payment_state` 생성 컬럼, `prereg_*`, `paid_amount`, `paid_whole_total`, `confirmed_deposit_id`) |
| `public.app_settings` | `20260929_init` | 이전 앱 호환용 설정 테이블 (계좌는 `campuses`로 이전) |
| `public.push_subscriptions` | `20261016_signup_push` | 사용자 기기별 웹 푸시 구독(`endpoint`, `p256dh`, `auth`) |
| `public.feedback` | `20261019_feedback` | 피드백함(`content`, `resolved_at`, `resolved_by`). 총괄 관리자만 조회 |
| `public.campus_deposit_settings` | `20261021_auto_deposit` | 캠퍼스별 자동 입금 설정(`enabled`, `bank_code`, `account_label`, `token_hash`는 클라이언트 SELECT 제외) |
| `public.bank_deposits` | `20261021_auto_deposit` | 수신 입금 내역(`status`, `depositor_name`, `amount`, `deposited_at`, `dedupe_key`, `raw_*`는 14일 보관·RPC 전용 노출) |
| 뷰 `public.event_payment_summaries` | `20261024_event_prereg` | 이벤트별 인원 · 수금액 · 기대액 · 가등록 집계 (`security_invoker = true`) |

## Enum · 주요 상태값

| 대상 | 값 | 정의 위치 |
| --- | --- | --- |
| `public.user_role` (enum) | `'member'`, `'campus_admin'`, `'central_admin'` | `20261009000000_campuses.sql` (`user_role_v2` → rename) |
| `public.order_status` (enum) | `'requested'`, `'paid'`, `'cancelled'` | `20260929000000_init.sql` |
| `event_payments.payment_state` (generated text) | `'none'`, `'prereg_paid'`, `'full_paid'` | `20261024000000_event_prereg.sql` |
| `bank_deposits.status` (check text) | `'unparsed'`, `'unmatched'`, `'ambiguous'`, `'auto_matched'`, `'manual_matched'`, `'ignored'`, `'undone'` | `20261021000000_auto_deposit.sql` |

## `public` RPC 함수 (최신 정의 기준)

`authenticated`가 실행할 수 있는 함수는 `supabase/tests/security.test.mjs` 허용 목록으로 고정된다.

| 함수 | 최신 정의 마이그레이션 | 호출 주체 · 용도 |
| --- | --- | --- |
| `list_campuses` | `20261009000000_campuses.sql` | `anon` / `authenticated` — 로그인 · 가입용 캠퍼스 목록 |
| `get_order_round` | `20261011000000_order_rounds.sql` | `authenticated` — 캠퍼스 현재 신청 회차 조회(없으면 생성) |
| `place_textbook_order` | `20261011000000_order_rounds.sql` | 회원 — 교재 신청 생성(가격 서버 계산) |
| `update_textbook_order` | `20260929000000_init.sql` | 회원 — 마감 전 본인 신청 수정 |
| `cancel_textbook_order` | `20260929000000_init.sql` | 회원 — 마감 전 본인 신청 취소 |
| `confirm_textbook_received` | `20261008000000_admin_order_received.sql` | 회원 — 배송된 본인 신청 수령 확인 |
| `save_push_subscription` | `20261018000000_member_deactivation.sql` | 승인된 활성 사용자 — 웹 푸시 구독 저장/갱신 |
| `submit_feedback` | `20261019000000_feedback.sql` | 승인된 활성 사용자 — 피드백 등록(10분 5건 제한) |
| `get_event_payment_amount` | `20261026000000_event_prereg_convert.sql` | `authenticated` — 입금 시각 기준 지불 유형/기대액/잔액 계산 (Dart `amountAt` 미러) |
| `admin_set_order_round_deadline` | `20261012000000_order_rounds_next.sql` | 관리자 — 이번 회차 마감 일시 변경(다음 회차 연동) |
| `admin_create_next_order_round` | `20261012000000_order_rounds_next.sql` | 관리자 — 다음 회차 미리 생성 |
| `admin_move_textbook_order` | `20261011000000_order_rounds.sql` | 관리자 — 단건 신청 회차 이동 |
| `admin_shift_textbook_orders` | `20261015000000_shift_orders.sql` | 관리자 — 다건 신청 이전/다음 회차 원자 이동 |
| `admin_update_order_status` | `20261023000000_admin_update_order_status.sql` | 관리자 — 신청 상태 일괄 원자 변경(CAS `P0009`) |
| `admin_set_textbook_received` | `20261009000000_campuses.sql` | 관리자 — 신청 수령 체크/해제 |
| `admin_set_event_payment_paid` | `20261026000000_event_prereg_convert.sql` | 관리자 — 이벤트 송금 확인(CAS `P0009`) |
| `admin_undo_event_payment_paid` | `20261024000000_event_prereg.sql` | 관리자 — 이벤트 송금 해제(CAS `P0009`) |
| `admin_set_event_payment_override` | `20261024000000_event_prereg.sql` | 관리자 — 회원별 개인 금액 설정/해제(CAS `P0009`) |
| `admin_convert_event_to_prereg` | `20261027000000_event_prereg_paid_target.sql` | 관리자 — 일반 이벤트 → 가등록 이벤트 원자 전환(CAS `P0009`) |
| `admin_update_deposit_settings` | `20261021000000_auto_deposit.sql` | 관리자 — 자동 입금 설정 저장 |
| `admin_rotate_deposit_token` | `20261021000000_auto_deposit.sql` | 관리자 — 수집 토큰 발급/재발급(원문 1회 반환) |
| `admin_list_bank_deposits` | `20261021000000_auto_deposit.sql` | 관리자 — 입금 목록 조회(만료 원문 자동 마스킹) |
| `admin_count_bank_deposits` | `20261021000000_auto_deposit.sql` | 관리자 — 입금 상태 그룹별 건수 조회 |
| `admin_link_deposit_to_event` | `20261026000000_event_prereg_convert.sql` | 관리자 — 입금 ↔ 이벤트 송금 수동 연결 |
| `admin_link_deposit_to_orders` | `20261022000000_auto_deposit_masked.sql` | 관리자 — 입금 ↔ 교재 신청 수동 연결 |
| `admin_undo_deposit` | `20261024000000_event_prereg.sql` | 관리자 — 입금 확인 취소 및 연결 해제 |
| `admin_clear_possible_duplicate` | `20261022000000_auto_deposit_masked.sql` | 관리자 — 중복 의심 플래그 해제 |
| `admin_ignore_deposit` | `20261022000000_auto_deposit_masked.sql` | 관리자 — 입금 무시/해제 |
| `admin_rematch_deposit` | `20261022000000_auto_deposit_masked.sql` | 관리자 — 단일 입금 재매칭 실행 |
| `ingest_bank_deposit` | `20261024000000_event_prereg.sql` | **`service_role` 전용** (`deposit-ingest`) — 입금 적재 · 중복 판정 · 자동 매칭 |
| `apply_deposit_reparse` | `20261022000000_auto_deposit_masked.sql` | **`service_role` 전용** (`deposit-reparse`) — 재해석 결과 반영 · 재매칭 |

## `private` 핵심 함수 (최신 정의 기준)

| 구분 | 함수 | 최신 정의 마이그레이션 |
| --- | --- | --- |
| 권한 · RLS 헬퍼 | `is_approved_user`, `my_campus_id`, `admin_campus_id`, `is_central_admin` (`authenticated` 실행 허용) | `20261018000000_member_deactivation.sql` |
| 권한 검사 (내부) | `can_admin_campus` | `20261011000000_order_rounds.sql` |
| 회차 · 보관 정리 | `ensure_order_round`, `backfill_order_rounds`, `purge_old_campus_data`, `purge_expired_raw_deposits` | `20261014` / `1013` / `1021` |
| 주문 보조 | `lock_own_editable_order`, `replace_order_items` | `20261012` / `1009` |
| 입금 매칭 · 적용 | `match_and_confirm_deposit`, `apply_event_payment`, `event_auto_match_type`, `depositor_name_matches`, `normalize_depositor_name`, `render_event_deposit_name`, `validate_deposit_account_label` | `20261024` / `1024` / `1026` / `1021` |
| 푸시 트리거 발신 | `notify_signup_push`, `notify_order_shipped_push`, `notify_feedback_push`, `notify_deposit_push` | `20261016` / `1017` / `1019` / `1021` |

## 활성 트리거 목록

| 테이블 | 트리거 | 핸들러 (최신 정의) | 역할 |
| --- | --- | --- | --- |
| `auth.users` | `on_auth_user_created` | `private.handle_new_auth_user` (`1009`) | 이메일에서 학번/캠퍼스 추출해 승인 대기 프로필 생성 |
| `auth.users` | `on_auth_user_password_changed` | `private.clear_must_change_password` (`0929`) | 비밀번호 변경 시 `must_change_password = false` |
| `auth.users` | `prevent_email_change` | `private.prevent_email_change` (`0930`) | 로그인 이메일(학번) 변경 차단 |
| `public.campuses` | `campuses_guard` | `private.guard_campus` (`1009`) | 캠퍼스 코드/삭제 규칙 보호 |
| `public.profiles` | `profiles_guard_update` | `private.guard_profile_update` (`1018`) | 총괄 지정 · 캠퍼스 이동 · 비활성화 권한 검사 |
| `public.profiles` | `profiles_keep_last_admin` | `private.keep_last_admin` (`1018`) | 마지막 활성 총괄/관리자 제거 방지 |
| `public.profiles` | `profiles_cleanup_deactivated` | `private.cleanup_deactivated_profile` (`1018`) | 비활성화 시 푸시 구독 등 정리 |
| `public.profiles` | `profiles_notify_signup` | `private.notify_signup_push` (`1016`) | 새 가입 승인 대기 시 관리자 푸시 발송 |
| `public.profiles` | `profiles_enroll_on_insert`, `profiles_enroll_on_approve` | `private.enroll_approved_member_in_events` (`1020`) | 승인 시 `auto_enroll_new_members` 이벤트 자동 추가 |
| `public.textbook_orders` | `textbook_orders_set_updated_at` | `private.set_updated_at` (`0929`) | `updated_at` 갱신 |
| `public.textbook_orders` | `textbook_orders_stamp_delivery` | `private.stamp_order_delivery` (`1008`) | 배송/수령 시각 및 확인자 기록 |
| `public.textbook_orders` | `textbook_orders_sync_round_start` | `private.sync_order_round_start` (`1011`) | `round_id` 기준 `round_start` 동기화 |
| `public.textbook_orders` | `textbook_orders_notify_shipped` | `private.notify_order_shipped_push` (`1017`) | 배송 처리(`false → true`) 시 회원 푸시 발송 |
| `public.textbook_orders` | `textbook_orders_clear_deposit_on_unpay`, `textbook_orders_sync_deposit_unlink` | `private.clear_order_deposit_on_unpay` (`1021`), `private.sync_deposit_after_unlink` (`1024`) | 미납 전환/삭제 시 입금 연결 해제 및 입금 상태 동기화 |
| `public.events` | `events_freeze_paid_amounts` | `private.freeze_paid_amounts_on_event_change` (`1025`) | 이벤트 금액/가등록 변경 시 기존 완납액 보존 |
| `public.event_payments` | `event_payments_check_campus` | `private.check_event_payment_campus` (`1018`) | 다른 캠퍼스/비활성 회원 대상 추가 차단 |
| `public.event_payments` | `event_payments_stamp` | `private.stamp_event_payment` (`1026`) | 확인 시각/확인자/상태 일관성 기록 |
| `public.event_payments` | `event_payments_clear_deposit_on_unpay`, `event_payments_sync_deposit_unlink`, `event_payments_sync_deposit_unlink_delete` | `private.clear_event_payment_deposit_on_unpay` (`1024`), `private.sync_deposit_after_unlink` (`1024`) | 송금 해제/삭제 시 입금 연결 해제 및 입금 상태 동기화 |
| `public.feedback` | `feedback_guard_update` | `private.guard_feedback_update` (`1019`) | `resolved_at`/`resolved_by` 외 수정 차단 |
| `public.feedback` | `feedback_notify_push` | `private.notify_feedback_push` (`1019`) | 새 피드백 시 총괄 관리자 푸시 발송 |
| `public.app_settings` / `campus_deposit_settings` / `bank_deposits` | `*_set_updated_at` | `private.set_updated_at` (`0929`) | `updated_at` 갱신 |
