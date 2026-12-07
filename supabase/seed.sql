-- =============================================================================
-- 로컬 개발용 시드 (`supabase db reset` 때만 적용된다. 운영 / 원격에는 절대 쓰지 않는다.)
--
-- 로그인 아이디 = 학번@캠퍼스 도메인 (KAIST 는 @ccc.local, 그 외는 @{코드}.ccc.local)
-- 모든 계정 비밀번호: password1234
--
--   20250133@ccc.local        총괄 관리자 (KAIST)
--   20240001@ccc.local        캠퍼스 관리자 (KAIST)
--   20240101~20240105@ccc.local  회원 (KAIST, 승인됨)
--   20240199@ccc.local        승인 대기 (KAIST)
--   20240201@postech.ccc.local  캠퍼스 관리자 (POSTECH)
--   20240202@postech.ccc.local  회원 (POSTECH)
--
-- 입금 알림 시험: campus_deposit_settings 는 켜져 있지만 토큰이 없다.
-- 앱에서 "토큰 재발급"을 눌러 만든다.
-- =============================================================================

-- 이 시드에서 만든 로그인 사용자 (프로필은 가입 트리거가 만든다)
create function pg_temp.seed_user(p_student_id text, p_domain text, p_name text, p_role text, p_approved boolean)
returns uuid
language plpgsql
as $$
declare
  v_id uuid := gen_random_uuid();
  v_email text := p_student_id || '@' || p_domain;
begin
  insert into auth.users (
    instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change
  ) values (
    '00000000-0000-0000-0000-000000000000', v_id, 'authenticated', 'authenticated',
    v_email, extensions.crypt('password1234', extensions.gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}', jsonb_build_object('name', p_name), now(), now(),
    '', '', '', ''
  );
  insert into auth.identities (id, user_id, provider_id, provider, identity_data, last_sign_in_at, created_at, updated_at)
  values (gen_random_uuid(), v_id, v_id::text, 'email',
          jsonb_build_object('sub', v_id::text, 'email', v_email, 'email_verified', true), now(), now(), now());

  update public.profiles
  set role = p_role::public.user_role, is_approved = p_approved, must_change_password = false
  where id = v_id;
  return v_id;
end;
$$;

-- RPC 가 auth.uid() 로 사용자를 판단하므로, 그 사용자로 로그인한 것처럼 만든다.
create function pg_temp.act_as(p_user uuid)
returns void
language sql
as $$
  select set_config('request.jwt.claim.sub', p_user::text, false),
         set_config('request.jwt.claims', jsonb_build_object('sub', p_user, 'role', 'authenticated')::text, false);
$$;

do $$
declare
  c_kaist uuid := (select id from public.campuses where code = 'kaist');
  c_postech uuid;
  central uuid; kadmin uuid; padmin uuid;
  m1 uuid; m2 uuid; m3 uuid; m4 uuid; m5 uuid; pm uuid;
  cat_ko uuid; cat_en uuid; cat_p uuid;
  tb_a uuid; tb_b uuid; tb_c uuid; tb_d uuid; tb_p uuid;
  o1 uuid; o2 uuid; o3 uuid; o_p uuid;
  ev_plain uuid; ev_prereg uuid; ev_auto uuid;
  pay uuid;
begin
  -- 캠퍼스 -------------------------------------------------------------------
  update public.campuses
  set bank_name = '토스뱅크', account_number = '1000-0000-0000', account_holder = 'CCC 회계'
  where id = c_kaist;
  insert into public.campuses (code, name, bank_name, account_number, account_holder)
  values ('postech', 'POSTECH', '토스뱅크', '1000-1111-1111', 'CCC 포항')
  returning id into c_postech;

  -- 사용자 -------------------------------------------------------------------
  -- 총괄 관리자가 첫 번째여야 "마지막 관리자" 규칙에 걸리지 않는다.
  central := pg_temp.seed_user('20250133', 'ccc.local', '김총괄', 'central_admin', true);
  kadmin  := pg_temp.seed_user('20240001', 'ccc.local', '이관리', 'campus_admin', true);
  m1 := pg_temp.seed_user('20240101', 'ccc.local', '박회원', 'member', true);
  m2 := pg_temp.seed_user('20240102', 'ccc.local', '최회원', 'member', true);
  m3 := pg_temp.seed_user('20240103', 'ccc.local', '정회원', 'member', true);
  m4 := pg_temp.seed_user('20240104', 'ccc.local', '강회원', 'member', true);
  m5 := pg_temp.seed_user('20240105', 'ccc.local', '조회원', 'member', true);
  perform pg_temp.seed_user('20240199', 'ccc.local', '신입대기', 'member', false);
  padmin := pg_temp.seed_user('20240201', 'postech.ccc.local', '한포항', 'campus_admin', true);
  pm     := pg_temp.seed_user('20240202', 'postech.ccc.local', '오포항', 'member', true);

  -- 교재 ---------------------------------------------------------------------
  insert into public.textbook_categories (name, sort_order, campus_id) values ('성경공부', 1, c_kaist) returning id into cat_ko;
  insert into public.textbook_categories (name, sort_order, campus_id) values ('영어 교재', 2, c_kaist) returning id into cat_en;
  insert into public.textbook_categories (name, sort_order, campus_id) values ('기본 교재', 1, c_postech) returning id into cat_p;

  insert into public.textbooks (title, price, sort_order, category_id, campus_id) values ('요한복음 길잡이', 8000, 1, cat_ko, c_kaist) returning id into tb_a;
  insert into public.textbooks (title, price, sort_order, category_id, campus_id) values ('로마서 강해', 12000, 2, cat_ko, c_kaist) returning id into tb_b;
  insert into public.textbooks (title, price, sort_order, category_id, campus_id) values ('Basic English Bible', 15000, 1, cat_en, c_kaist) returning id into tb_c;
  insert into public.textbooks (title, price, is_active, sort_order, category_id, campus_id) values ('절판 교재', 5000, false, 3, cat_ko, c_kaist) returning id into tb_d;
  insert into public.textbooks (title, price, sort_order, category_id, campus_id) values ('POSTECH 기본', 9000, 1, cat_p, c_postech) returning id into tb_p;

  -- 신청 (회원이 직접 신청한 것처럼 RPC 로) -----------------------------------
  perform pg_temp.act_as(m1);
  o1 := public.place_textbook_order(jsonb_build_array(
    jsonb_build_object('textbook_id', tb_a, 'quantity', 1),
    jsonb_build_object('textbook_id', tb_b, 'quantity', 2)));
  perform pg_temp.act_as(m2);
  o2 := public.place_textbook_order(jsonb_build_array(jsonb_build_object('textbook_id', tb_c, 'quantity', 1)));
  perform pg_temp.act_as(m3);
  o3 := public.place_textbook_order(jsonb_build_array(jsonb_build_object('textbook_id', tb_a, 'quantity', 3)));
  perform pg_temp.act_as(pm);
  o_p := public.place_textbook_order(jsonb_build_array(jsonb_build_object('textbook_id', tb_p, 'quantity', 1)));

  -- m2 의 신청만 입금 확인 (m1 = 입금 대기, m3 = 입금 대기)
  perform pg_temp.act_as(kadmin);
  perform public.admin_update_order_status(array[o2], array['requested'], 'paid');

  -- 이벤트 -------------------------------------------------------------------
  insert into public.events (title, amount, due_date, description, campus_id, deposit_name)
  values ('여름 수련회', 30000, current_date + 30, '일반 이벤트 (가등록 없음)', c_kaist, '수련회')
  returning id into ev_plain;

  insert into public.events (title, amount, due_date, description, campus_id, deposit_name,
                             prereg_amount, prereg_discount, prereg_end_date)
  values ('겨울 캠프', 80000, current_date + 60, '가등록 있음: 가등록 20,000원, 일찍 내면 5,000원 할인', c_kaist, '캠프',
          20000, 5000, current_date + 20)
  returning id into ev_prereg;

  insert into public.events (title, amount, due_date, description, campus_id, auto_enroll_new_members)
  values ('회비', 10000, current_date + 90, '새 회원 자동 추가', c_kaist, true)
  returning id into ev_auto;

  -- 송금 대상: 승인된 KAIST 회원 전원
  insert into public.event_payments (event_id, user_id)
  select e, p.id
  from unnest(array[ev_plain, ev_prereg, ev_auto]) as e
  cross join public.profiles p
  where p.campus_id = c_kaist and p.role = 'member' and p.is_approved;

  -- 여름 수련회: m1 완납. 겨울 캠프: m2 가등록만 입금.
  select id into pay from public.event_payments where event_id = ev_plain and user_id = m1;
  perform public.admin_set_event_payment_paid(pay, 'none', 'full');
  select id into pay from public.event_payments where event_id = ev_prereg and user_id = m2;
  perform public.admin_set_event_payment_paid(pay, 'none', 'prereg');

  -- 자동 입금 확인: 설정 + 매칭되지 않은 입금 몇 건 ------------------------------
  insert into public.campus_deposit_settings (campus_id, enabled, account_label)
  values (c_kaist, true, '모임통장');

  insert into public.bank_deposits (campus_id, dedupe_key, raw_hash, bank_code, status, depositor_name, amount, deposited_at)
  values
    (c_kaist, 'seed-1', md5('seed-1') || md5('seed-1'), 'toss', 'unmatched', '박회원', 20000, now() - interval '2 hours'),
    (c_kaist, 'seed-2', md5('seed-2') || md5('seed-2'), 'toss', 'unmatched', '모르는사람', 7777, now() - interval '1 day');
  insert into public.bank_deposits (campus_id, dedupe_key, raw_hash, bank_code, status, deposited_at,
                                    raw_title, raw_text, raw_package)
  values (c_kaist, 'seed-3', md5('seed-3') || md5('seed-3'), 'toss', 'unparsed', now() - interval '3 hours',
          '알 수 없는 알림', '형식을 읽지 못한 알림 본문', 'viva.republica.toss');

  perform set_config('request.jwt.claim.sub', '', false), set_config('request.jwt.claims', '', false);
end;
$$;
