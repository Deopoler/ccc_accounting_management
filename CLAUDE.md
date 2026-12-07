# CCC 회계 관리 (Flutter Web + Supabase)

여러 캠퍼스의 교재 신청과 이벤트 회비를 관리하는 웹앱. 개요와 폴더 구조는 `README.md`.

## 위험 (먼저 읽기)
- **`main` 에 merge / push 하면 운영 DB 와 운영 사이트가 바로 바뀐다.** 사용자가 분명히 요청할 때만 한다.
- 배포된 마이그레이션(`supabase/migrations/`)은 수정하지 말고 새 파일을 추가한다.
- 별도 테스트 서버는 없다. 로컬 Supabase 로 확인하고, 운영 데이터는 로컬로 덤프하지 않는다.
- secret / service_role 키는 앱, env 파일, 커밋에 넣지 않는다.

## 돈 처리 규칙 (작업자 지시문에 그대로 복사)
"로딩 중·부분 로딩·오류 상태에서는 그 데이터에 의존하는 모든 돈 작업 버튼을 비활성화하고, 자리 표시를 실제 값(0원·0건)처럼 보이게 하지 말 것. 돈 작업을 판단하는 데이터는 캐시하지 말고 작업 직전에 새로 받을 것."

- 돈 화면의 로딩·캐시·상태 표시를 바꾸는 일은 계획을 먼저 확인받고, 작성자와 다른 세션의 리뷰를 거친다.
- 이벤트 금액 규칙은 서버 `get_event_payment_amount` 와 Dart `amountAt`(`lib/features/events/domain/event.dart`)을 같게 유지한다.

## 명령
```sh
flutter pub get
flutter analyze && flutter test
cd supabase/tests && npm install && npm test        # 마이그레이션을 바꾸면 필수
deno test supabase/functions/_shared/deposit-parsers
npx supabase start && npx supabase db reset          # 로컬 DB (Docker), 시드 계정은 supabase/seed.sql
flutter run -d chrome --dart-define-from-file=env.local.json
```

## DB 를 바꿀 때
- SQL 함수는 여러 마이그레이션에서 재정의된다. 고치거나 읽기 전에 이름으로 검색해 **가장 최신 정의**를 본다.
- 새 테이블은 RLS 를 켜고 `anon` / `authenticated` 권한을 회수한 뒤 필요한 것만 GRANT 한다.
- 서버 함수의 권한 검사는 `... is not true` 로 한다. (`null` 통과 방지)
- `authenticated` 가 실행하는 새 함수는 `supabase/tests/security.test.mjs` 허용 목록에 넣는다.
- 새 Edge Function 은 `.github/workflows/deploy-pages.yml` 의 배포 목록에 넣는다.

## 화면 문구와 UI
- 용어는 `완등록금` (`잔금` 금지). 설명 줄글(부제, 도움말, 안내 문단)을 넣지 않는다.
- 팝업 입력창에 autofocus 금지. 팝업은 뒤로가기로 먼저 닫혀야 한다.
- 색 · 둥글기는 `lib/core/theme/app_theme.dart` 의 `context.colors` / `AppRadius` 만 쓴다.

## 문서
- 동작이 바뀌면 해당 문서도 같이 고친다.
- `docs/개발/`: `업무규칙.md`(돈 · 회차 · 입금 매칭), `권한과보안.md`, `테스트.md`, `테스트서버와배포.md`, `설치.md`, `디자인.md`, `인수인계.md`(계정 · 비밀값 · 남은 일)
- 프로젝트 전용 스킬은 `.claude/skills/`(Supabase, Flutter, Dart)에 있다.
