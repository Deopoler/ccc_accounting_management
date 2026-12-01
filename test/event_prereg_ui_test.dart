import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ccc_accounting_management/core/theme/app_theme.dart';
import 'package:ccc_accounting_management/features/admin/presentation/admin_event_detail_page.dart';
import 'package:ccc_accounting_management/features/admin/presentation/admin_events_page.dart';
import 'package:ccc_accounting_management/features/auth/presentation/auth_providers.dart';
import 'package:ccc_accounting_management/features/campus/presentation/campus_providers.dart';
import 'package:ccc_accounting_management/features/deposits/domain/bank_deposit.dart';
import 'package:ccc_accounting_management/features/events/data/event_repository.dart';
import 'package:ccc_accounting_management/features/events/domain/event.dart';
import 'package:ccc_accounting_management/features/events/domain/event_prereg.dart';
import 'package:ccc_accounting_management/features/events/presentation/event_providers.dart';
import 'package:ccc_accounting_management/features/events/presentation/widgets/event_widgets.dart';
import 'package:ccc_accounting_management/features/textbooks/domain/order_round.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

// 기본 이벤트: 전체 100000, 가등록 30000, 할인 10000, 가등록 종료 10/2, 마감 10/31.
Event _event({
  int amount = 100000,
  int? prereg = 30000,
  int? discount = 10000,
  DateTime? end,
}) => Event(
  id: 'e1',
  campusId: 'k',
  title: '겨울 수련회',
  amount: amount,
  dueDate: DateTime(2026, 10, 31),
  description: '',
  createdAt: DateTime(2026, 9, 1),
  preregAmount: prereg,
  preregDiscount: discount,
  preregEndDate: prereg == null ? null : (end ?? DateTime(2026, 10, 2)),
);

EventPayment _payment(
  String id,
  EventPaymentState state, {
  String name = '홍길동',
  int? override,
  int? preregPaid,
  int? paid,
  bool whole = false,
}) => EventPayment(
  id: id,
  eventId: 'e1',
  userId: 'u$id',
  isPaid: state == EventPaymentState.fullPaid,
  paidAt: null,
  amountOverride: override,
  paymentState: state,
  preregPaidAt: state == EventPaymentState.none
      ? null
      : DateTime(2026, 10, 1, 10),
  preregPaidAmount: state == EventPaymentState.none ? null : (preregPaid ?? 30000),
  paidAmount: paid,
  paidWholeTotal: whole,
  member: EventMember(studentId: '2024000$id', name: name),
);

void main() {
  setUpAll(() async {
    Intl.defaultLocale = 'ko_KR';
    await initializeDateFormatting('ko_KR');
  });

  group('가등록 폼 검증 (DB 제약과 같은 규칙)', () {
    PreregFormErrors check({
      int? amount = 100000,
      int? prereg = 30000,
      int? discount = 10000,
      DateTime? end,
      DateTime? due,
    }) => validatePreregForm(
      amount: amount,
      preregAmount: prereg,
      discount: discount,
      endDate: end ?? DateTime(2026, 10, 2),
      dueDate: due ?? DateTime(2026, 10, 31),
    );

    test('유효한 값은 오류가 없다', () {
      expect(check().hasAny, isFalse);
      expect(check(discount: 0).hasAny, isFalse);
      expect(check(prereg: 89999).hasAny, isFalse); // 완등록금 1원
    });

    test('할인은 0 이상 금액 미만', () {
      expect(check(discount: 100000).discount, contains('작아야'));
      expect(check(discount: null).discount, contains('할인액'));
    });

    test('가등록금은 0보다 크고 할인 적용 금액보다 작아야 한다 (잔여 완등록금이 있어야 한다)', () {
      expect(check(prereg: 0).preregAmount, contains('0원보다'));
      expect(check(prereg: null).preregAmount, contains('입력'));
      expect(check(prereg: 90000).preregAmount, contains('할인 적용 금액(90,000원)보다 작아야'));
      expect(check(prereg: 95000).preregAmount, contains('90,000원'));
    });

    test('가등록 종료일은 마감일보다 앞이어야 하고 마감일이 필요하다', () {
      expect(
        check(end: DateTime(2026, 10, 31)).endDate,
        contains('마감일보다 앞'),
      );
      expect(
        check(end: DateTime(2026, 11, 2)).endDate,
        contains('마감일보다 앞'),
      );
      expect(
        validatePreregForm(
          amount: 100000,
          preregAmount: 30000,
          discount: 10000,
          endDate: DateTime(2026, 10, 2),
          dueDate: null,
        ).dueDate,
        contains('마감일이 필요'),
      );
      expect(
        validatePreregForm(
          amount: 100000,
          preregAmount: 30000,
          discount: 10000,
          endDate: null,
          dueDate: DateTime(2026, 10, 31),
        ).endDate,
        contains('선택'),
      );
    });

    test('미리보기: 가등록자 합계와 비가등록자 전액, 잘못된 입력은 null', () {
      final p = previewPrereg(amount: 100000, preregAmount: 30000, discount: 10000)!;
      expect(p.preregLine, '가등록자: 가등록 30,000원 + 완등록금 60,000원 = 합계 90,000원');
      expect(p.fullLine, '비가등록자: 전액 100,000원');
      expect(previewPrereg(amount: 100000, preregAmount: 90000, discount: 10000), isNull);
      expect(previewPrereg(amount: 100000, preregAmount: null, discount: 0), isNull);
    });
  });

  group('상태 배지', () {
    test('가등록 이벤트: 미등록 / 가등록 / 완등록', () {
      final e = _event();
      expect(statusOf(e, _payment('1', EventPaymentState.none)).label, '미등록');
      expect(statusOf(e, _payment('1', EventPaymentState.preregPaid)).label, '가등록');
      expect(statusOf(e, _payment('1', EventPaymentState.fullPaid)).label, '완등록');
    });

    test('가등록 없는 이벤트는 미납 / 완납 그대로, 가등록 입금이 남은 행만 가등록', () {
      final plain = _event(prereg: null, discount: null);
      expect(
        statusOf(plain, EventPayment(id: 'p', eventId: 'e', userId: 'u', isPaid: false, paidAt: null)).label,
        '미납',
      );
      expect(
        statusOf(plain, EventPayment(id: 'p', eventId: 'e', userId: 'u', isPaid: true, paidAt: null)).label,
        '완납',
      );
      expect(statusOf(plain, _payment('1', EventPaymentState.preregPaid)).label, '가등록');
    });
  });

  group('기록액과 현재 기준 기대액의 차이', () {
    test('같으면 없다', () {
      expect(
        differenceOf(_event(), _payment('1', EventPaymentState.fullPaid, paid: 90000)),
        isNull,
      );
      expect(differenceOf(_event(), _payment('1', EventPaymentState.none)), isNull);
    });

    test('입금 후 설정이 바뀌면 차이가 드러난다', () {
      final changed = _event(amount: 120000, discount: 20000);
      final d = differenceOf(
        changed,
        _payment('1', EventPaymentState.fullPaid, paid: 90000),
      )!;
      expect(d.diff, 10000);
      expect(d.text, contains('기록 90,000원'));
      expect(d.text, contains('현재 기준 100,000원'));
      expect(d.text, contains('+10,000원'));

      final preregChanged = _event(prereg: 40000);
      // 가등록 입금 상태는 완등록금이 기록액 기준이라 설정과 달라도 차액을 보여주지 않는다.
      expect(
        differenceOf(preregChanged, _payment('1', EventPaymentState.preregPaid)),
        isNull,
      );
    });

    test('전환 때 낸 금액으로 개인 금액을 맞춘 행은 차이가 없다', () {
      // 개인 금액 20000이 가등록 설정보다 낮아 금액 규칙은 0원을 돌려주지만, 낸 금액이 곧 목표다.
      expect(
        differenceOf(
          _event(),
          EventPayment(
            id: 'p1',
            eventId: 'e1',
            userId: 'u1',
            isPaid: true,
            paidAt: null,
            amountOverride: 20000,
            paymentState: EventPaymentState.fullPaid,
            paidAmount: 20000,
          ),
        ),
        isNull,
      );
      // 가등록 입금 기록이 있는 완납은 개인 금액이 낸 금액과 같아도 할인 적용 합계와 다르면 차이를 보여준다.
      expect(
        differenceOf(
          _event(),
          _payment('1', EventPaymentState.fullPaid, override: 100000, paid: 100000, preregPaid: 30000),
        ),
        isNotNull,
      );
      // 개인 금액과 낸 금액이 다르면 기존처럼 차이를 보여준다.
      expect(
        differenceOf(
          _event(),
          _payment('1', EventPaymentState.fullPaid, override: 120000, paid: 100000),
        ),
        isNotNull,
      );
    });

    test('옛 행(기록 금액 없음)은 차이를 만들지 않는다', () {
      expect(
        differenceOf(_event(), _payment('1', EventPaymentState.fullPaid)),
        isNull,
      );
    });
  });

  group('관리자 동작 목록', () {
    List<String> labels(EventPayment p, {Event? e}) =>
        actionsFor(e ?? _event(), p).map((a) => a.label).toList();

    test('미등록: 가등록 확인, 한 번에, 전액', () {
      expect(labels(_payment('1', EventPaymentState.none)), [
        '가등록 확인',
        '가등록+완등록금 한 번에',
        '전액 완납 (할인 없음)',
      ]);
    });

    test('가등록: 완등록금 확인, 가등록 해제', () {
      expect(labels(_payment('1', EventPaymentState.preregPaid)), [
        '완등록금 확인',
        '가등록 해제',
      ]);
    });

    test('완등록: 해제만, 합산 건은 문구가 다르다', () {
      expect(labels(_payment('1', EventPaymentState.fullPaid)), ['완납 해제']);
      expect(
        labels(_payment('1', EventPaymentState.fullPaid, whole: true)),
        ['해제 (가등록 포함)'],
      );
    });

    test('개인 금액이 낮으면 가등록 계열은 이유와 함께 비활성화되고 전액은 가능하다', () {
      final low = _payment('1', EventPaymentState.none, override: 40000);
      final specs = actionsFor(_event(), low);
      expect(specs.where((a) => !a.enabled).map((a) => a.label), [
        '가등록 확인',
        '가등록+완등록금 한 번에',
      ]);
      expect(specs.first.disabledReason, contains('개인 금액'));
      expect(specs.last.enabled, isTrue);
    });

    test('가등록 설정이 꺼진 이벤트의 가등록 건은 해제만 남는다', () {
      final off = _event(prereg: null, discount: null);
      expect(labels(_payment('1', EventPaymentState.preregPaid), e: off), [
        '가등록 해제',
      ]);
    });

    test('확인 문구: 기록될 금액, 완등록금 먼저 취소 규칙, 합산 해제 범위', () {
      final e = _event();
      final balance = _payment('1', EventPaymentState.fullPaid, paid: 90000);
      final undo = actionsFor(e, balance).single;
      final text = confirmTextFor(e, balance, undo);
      expect(text.message, contains('완등록금'));
      expect(text.message, contains('완등록금을 먼저 취소'));

      final whole = _payment('2', EventPaymentState.fullPaid, whole: true, paid: 90000);
      final wholeText = confirmTextFor(e, whole, actionsFor(e, whole).single);
      expect(wholeText.message, contains('가등록과 완등록이 모두 해제'));

      final none = _payment('3', EventPaymentState.none);
      final confirmWhole = actionsFor(e, none).firstWhere(
        (a) => a.kind == EventPayActionKind.confirmWhole,
      );
      expect(confirmTextFor(e, none, confirmWhole).message, contains('90,000원'));
    });
  });

  group('회원: 지금 낼 금액 (공유 금액표와 같은 규칙)', () {
    final table =
        jsonDecode(File('test/fixtures/event_amount_cases.json').readAsStringSync())
            as Map<String, dynamic>;
    final spec = (table['events'] as Map<String, dynamic>)['prereg'] as Map<String, dynamic>;

    for (final raw in table['cases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      if (c['event'] != 'prereg' ||
          c['date'] == null ||
          c['depositAmount'] != null ||
          c['state'] == 'full_paid') {
        continue;
      }
      test(c['name'] as String, () {
        final state = c['state'] == 'prereg_paid'
            ? EventPaymentState.preregPaid
            : EventPaymentState.none;
        final e = _event(
          amount: spec['amount'] as int,
          prereg: spec['preregAmount'] as int,
          discount: spec['preregDiscount'] as int,
        );
        final p = _payment(
          '1',
          state,
          override: c['override'] as int?,
          preregPaid: c['preregPaidAmount'] as int?,
        );
        final now = payNowFor(e, p, parseDateOnly(c['date'] as String));
        final expected = (c['expect'] as Map<String, dynamic>)['expectedAmount'] as int;
        if (expected <= 0) {
          expect(now.needsCheck, isTrue);
          expect(now.amount, isNull);
        } else {
          expect(now.needsCheck, isFalse);
          expect(now.amount, expected);
        }
      });
    }

    test('가등록 기간 미등록: 가등록금만 보여준다', () {
      final now = payNowFor(
        _event(),
        _payment('1', EventPaymentState.none),
        DateTime(2026, 10, 2),
      );
      expect(now.title, '가등록금');
      expect(now.amount, 30000);
    });

    test('종료일 다음 날 미등록은 전액, 가등록자는 완등록금과 이미 낸 금액', () {
      final e = _event();
      final none = payNowFor(e, _payment('1', EventPaymentState.none), DateTime(2026, 10, 3));
      expect((none.title, none.amount), ('전액', 100000));
      final prereg = payNowFor(e, _payment('1', EventPaymentState.preregPaid), DateTime(2026, 10, 3));
      expect((prereg.title, prereg.amount), ('완등록금', 60000));
      expect(prereg.paidLines, ['가등록금 30,000원 입금 확인됨']);
    });

    test('완등록은 낼 금액이 없고 납부 합계를 보여준다', () {
      final now = payNowFor(
        _event(),
        _payment('1', EventPaymentState.fullPaid, paid: 90000),
        DateTime(2026, 10, 3),
      );
      expect(now.done, isTrue);
      expect(now.amount, isNull);
      expect(now.paidLines.last, '납부 합계 90,000원');
    });

    test('날짜 안내: 가등록 종료일과 완등록 마감', () {
      expect(preregDeadlineLines(_event(), DateTime(2026, 10, 1)), [
        '가등록 종료 2026.10.02 · D-1',
        '완등록 마감 2026.10.31 · D-30',
      ]);
      expect(preregDeadlineLines(_event(), DateTime(2026, 10, 3)).first, '가등록 종료 2026.10.02 · 종료');
    });

    testWidgets('MemberPayNow 위젯이 상태별 문구를 보여준다', (tester) async {
      Future<void> pump(EventPayment p, DateTime today) => tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: MemberPayNow(event: _event(), payment: p, today: today),
          ),
        ),
      );

      await pump(_payment('1', EventPaymentState.none), DateTime(2026, 10, 2));
      expect(find.text('지금 낼 금액 · 가등록금'), findsOneWidget);
      expect(find.text('30,000원'), findsOneWidget);
      expect(find.textContaining('가등록 종료 2026.10.02'), findsOneWidget);

      await pump(_payment('1', EventPaymentState.preregPaid), DateTime(2026, 10, 3));
      expect(find.text('지금 낼 금액 · 완등록금'), findsOneWidget);
      expect(find.text('60,000원'), findsOneWidget);
      expect(find.text('가등록금 30,000원 입금 확인됨'), findsOneWidget);

      await pump(_payment('1', EventPaymentState.none, override: 5000), DateTime(2026, 10, 2));
      expect(find.textContaining('관리자에게 문의'), findsOneWidget);
      expect(find.textContaining('0원'), findsNothing);
    });
  });

  group('입금 연결: 서버 기준 유형과 금액의 로컬 미리보기', () {
    UnpaidEventTarget target(EventPayment p, {Event? e}) => UnpaidEventTarget(
      paymentId: p.id,
      eventId: 'e1',
      eventTitle: '겨울 수련회',
      memberName: '홍길동',
      studentId: '20240001',
      amount: 0,
      expectedDepositName: '홍길동',
      event: e ?? _event(),
      payment: p,
    );
    // 2026-10-02 23:30 KST = 14:30 UTC (가등록 마감일 당일), 2026-10-03 00:10 KST = 10-02 15:10 UTC
    final lastDay = DateTime.utc(2026, 10, 2, 14, 30);
    final nextDay = DateTime.utc(2026, 10, 2, 15, 10);

    test('한국 날짜 기준으로 가등록 기간을 정한다', () {
      final t = target(_payment('1', EventPaymentState.none));
      final a = t.quoteFor(lastDay, 30000)!;
      expect((a.payableType, a.expectedAmount), ('prereg', 30000));
      final b = t.quoteFor(nextDay, 100000)!;
      expect((b.payableType, b.expectedAmount), ('full', 100000));
      final whole = t.quoteFor(lastDay, 90000)!;
      expect((whole.payableType, whole.expectedAmount), ('prereg_and_balance', 90000));
    });

    test('가등록 규칙이 없는 대상(옛 데이터)은 미리보기를 만들지 않는다', () {
      const t = UnpaidEventTarget(
        paymentId: 'p',
        eventId: 'e',
        eventTitle: 't',
        memberName: 'm',
        studentId: 's',
        amount: 1000,
        expectedDepositName: 'm',
      );
      expect(t.quoteFor(DateTime.now(), 1000), isNull);
    });

    test('유형 이름과 새 사유 라벨', () {
      expect(payTypeLabel('prereg'), '가등록');
      expect(payTypeLabel('balance'), '완등록금');
      expect(payTypeLabel('full'), '완납');
      expect(payTypeLabel('prereg_and_balance'), '가등록+완등록금');
      expect(depositReasonLabel('period_unknown'), contains('입금 시각이 없어'));
      expect(depositReasonLabel('period_boundary'), contains('가등록 종료일'));
      expect(depositReasonLabel('exact_event_prereg_and_balance'), contains('합계 일치'));
    });
  });

  group('이벤트 폼 위젯', () {
    Future<EventInput?> open(
      WidgetTester tester, {
      Event? initial,
    }) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      EventInput? result;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    result = await showEventFormDialog(context, initial: initial),
                child: const Text('열기'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      return result;
    }

    testWidgets('열릴 때 입력창에 포커스가 없고, 가등록을 켜면 항목과 미리보기가 나온다', (tester) async {
      await open(tester);
      expect(
        tester.binding.focusManager.primaryFocus?.context?.widget is EditableText,
        isFalse,
      );
      expect(find.text('가등록금'), findsNothing);

      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      expect(find.text('가등록금'), findsOneWidget);
      expect(find.text('가등록 할인액'), findsOneWidget);
      expect(find.text('가등록 종료일'), findsOneWidget);

      await tester.enterText(find.widgetWithText(TextFormField, '금액 (1인)'), '100000');
      await tester.enterText(find.widgetWithText(TextFormField, '가등록금'), '30000');
      await tester.enterText(find.widgetWithText(TextFormField, '가등록 할인액'), '10000');
      await tester.pump();
      expect(find.text('가등록자: 가등록 30,000원 + 완등록금 60,000원 = 합계 90,000원'), findsOneWidget);
      expect(find.text('비가등록자: 전액 100,000원'), findsOneWidget);
    });

    testWidgets('저장하면 가등록 설정의 오류를 항목별로 보여주고 닫히지 않는다', (tester) async {
      await open(tester);
      await tester.enterText(find.widgetWithText(TextFormField, '이벤트명'), 'MT');
      await tester.enterText(find.widgetWithText(TextFormField, '금액 (1인)'), '100000');
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, '가등록금'), '95000');
      await tester.enterText(find.widgetWithText(TextFormField, '가등록 할인액'), '10000');
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();

      expect(find.textContaining('보다 작아야 합니다'), findsOneWidget);
      expect(find.text('가등록을 받으려면 마감일이 필요합니다.'), findsOneWidget);
      expect(find.text('가등록 종료일을 선택해 주세요.'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
    });

    testWidgets('가등록 설정이 있는 이벤트를 수정하면 값이 채워져 있고 그대로 저장된다', (tester) async {
      EventInput? saved;
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    saved = await showEventFormDialog(context, initial: _event()),
                child: const Text('열기'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      expect(find.text('30000'), findsOneWidget);
      expect(find.text('10000'), findsOneWidget);
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved?.preregAmount, 30000);
      expect(saved?.preregDiscount, 10000);
      expect(saved?.preregEndDate, DateTime(2026, 10, 2));
    });

    testWidgets('가등록을 끄면 설정 값은 저장하지 않는다', (tester) async {
      EventInput? saved;
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    saved = await showEventFormDialog(context, initial: _event()),
                child: const Text('열기'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved, isNotNull);
      expect(saved!.preregAmount, isNull);
      expect(saved!.preregDiscount, isNull);
      expect(saved!.preregEndDate, isNull);
    });

    // 가등록 없는 이벤트를 수정하는 폼을 열고 [saved] 에 저장 결과를 담는다.
    Future<void> openPlain(
      WidgetTester tester,
      void Function(EventInput?) onSaved, {
      Event? initial,
    }) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async => onSaved(
                  await showEventFormDialog(
                    context,
                    initial: initial ?? _event(prereg: null, discount: null),
                  ),
                ),
                child: const Text('열기'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('열기'));
      await tester.pumpAndSettle();
    }

    testWidgets('이미 낸 금액 선택은 가등록 없던 이벤트에 가등록을 켜는 동안에만 나온다', (tester) async {
      await openPlain(tester, (_) {});
      expect(find.text('이미 낸 금액'), findsNothing);
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      expect(find.text('이미 낸 금액'), findsOneWidget);
      expect(find.text('완등록으로'), findsOneWidget);
      expect(find.text('가등록으로'), findsOneWidget);
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      expect(find.text('이미 낸 금액'), findsNothing);
    });

    testWidgets('새 이벤트와 이미 가등록인 이벤트에서는 선택이 없다', (tester) async {
      await open(tester);
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      expect(find.text('이미 낸 금액'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await openPlain(tester, (_) {}, initial: _event());
      expect(find.text('이미 낸 금액'), findsNothing);
    });

    testWidgets('전환 저장: 기본은 완등록으로, 가등록으로를 고르면 그 값이 전달된다', (tester) async {
      EventInput? saved;
      await openPlain(tester, (v) => saved = v);
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, '가등록금'), '30000');
      await tester.enterText(find.widgetWithText(TextFormField, '가등록 할인액'), '10000');
      await tester.tap(find.widgetWithText(TextButton, '선택').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('2'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('가등록으로'));
      await tester.tap(find.text('가등록으로'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved, isNotNull);
      expect(saved!.convertPaidAs, EventConvertPaidAs.prereg);
      expect(saved!.preregAmount, 30000);
    });

    testWidgets('전환 저장: 고르지 않으면 완등록으로, 가등록을 켜지 않으면 일반 수정이다', (tester) async {
      EventInput? saved;
      await openPlain(tester, (v) => saved = v);
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved, isNotNull);
      expect(saved!.convertPaidAs, isNull);

      await tester.pumpWidget(const SizedBox());
      saved = null;
      await openPlain(tester, (v) => saved = v);
      await tester.tap(find.text('가등록 받기'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, '가등록금'), '30000');
      await tester.enterText(find.widgetWithText(TextFormField, '가등록 할인액'), '10000');
      await tester.tap(find.widgetWithText(TextButton, '선택').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('2'));
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved!.convertPaidAs, EventConvertPaidAs.full);
    });
  });

  group('관리자 이벤트 상세: 돈 동작', () {
    Future<_Repo> pump(
      WidgetTester tester,
      _Repo repo,
    ) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          retry: (_, _) => null,
          overrides: [
            currentUserIdProvider.overrideWith((ref) => 'admin'),
            adminCampusIdProvider.overrideWith((ref) => 'k'),
            eventRepositoryProvider.overrideWithValue(repo),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const Scaffold(body: AdminEventDetailPage(eventId: 'e1')),
          ),
        ),
      );
      return repo;
    }

    tearDown(() {});

    testWidgets('상태별 배지와 동작 버튼, 단계별 숫자, 기록 차이를 보여준다', (tester) async {
      final repo = _Repo(
        _event(),
        [
          _payment('1', EventPaymentState.none, name: '가나다'),
          _payment('2', EventPaymentState.preregPaid, name: '라마바'),
          _payment('3', EventPaymentState.fullPaid, name: '사아자', paid: 80000),
        ],
      );
      await pump(tester, repo);
      await tester.pumpAndSettle();

      expect(find.text('미등록'), findsWidgets);
      expect(find.text('가등록'), findsWidgets);
      expect(find.text('완등록'), findsWidgets);
      expect(find.widgetWithText(FilledButton, '가등록 확인'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '가등록+완등록금 한 번에'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '완등록금 확인'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '가등록 해제'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '완납 해제'), findsOneWidget);
      expect(find.textContaining('가등록 입금 2명'), findsOneWidget);
      // 완납 기록 80,000원, 현재 기준 90,000원
      expect(find.textContaining('차액 +10,000원'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('송금 목록을 받는 동안에는 돈 동작 버튼이 없다 (0원 / 0명 자리표시 없음)', (tester) async {
      final pending = Completer<List<EventPayment>>();
      final repo = _Repo(_event(), const [])..pendingPayments = pending;
      await pump(tester, repo);
      await tester.pump();
      expect(find.widgetWithText(FilledButton, '가등록 확인'), findsNothing);
      expect(find.textContaining('가등록 입금 0명'), findsNothing);
      expect(find.textContaining('수금 0원'), findsNothing);

      pending.complete([_payment('1', EventPaymentState.none)]);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, '가등록 확인'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('송금 목록을 불러오지 못하면 돈 동작이 없다', (tester) async {
      final repo = _Repo(_event(), const [])..failPayments = true;
      await pump(tester, repo);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, '가등록 확인'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('동작 중에는 같은 행의 모든 돈 버튼이 비활성화된다 (한 번에 하나)', (tester) async {
      final fresh = Completer<EventPayment?>();
      final repo = _Repo(_event(), [_payment('1', EventPaymentState.none)])
        ..onFetchPayment = (_) => fresh.future;
      await pump(tester, repo);
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, '가등록 확인'));
      await tester.pump();

      for (final label in ['가등록 확인', '가등록+완등록금 한 번에', '전액 완납 (할인 없음)']) {
        expect(
          tester.widget<FilledButton>(find.widgetWithText(FilledButton, label)).onPressed,
          isNull,
          reason: label,
        );
      }
      fresh.complete(null);
      await tester.pumpAndSettle();
      expect(repo.calls, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('직전에 받은 상태가 화면과 다르면 서버에 보내지 않고 안내한다', (tester) async {
      final repo = _Repo(_event(), [_payment('1', EventPaymentState.none)])
        ..onFetchPayment = (_) async => _payment('1', EventPaymentState.preregPaid);
      await pump(tester, repo);
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, '가등록 확인'));
      await tester.pumpAndSettle();

      expect(find.textContaining('송금 상태가 바뀌었습니다'), findsOneWidget);
      expect(repo.calls, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('확인 문구에 기록될 금액이 나오고 승인하면 상태와 유형이 함께 전달된다', (tester) async {
      final repo = _Repo(_event(), [_payment('1', EventPaymentState.none)]);
      await pump(tester, repo);
      await tester.pumpAndSettle();

      final whole = find.widgetWithText(FilledButton, '가등록+완등록금 한 번에');
      await tester.ensureVisible(whole);
      await tester.pumpAndSettle();
      await tester.tap(whole);
      await tester.pumpAndSettle();
      expect(find.textContaining('90,000원'), findsWidgets);
      await tester.tap(find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, '가등록+완등록금 한 번에'),
      ));
      await tester.pumpAndSettle();
      expect(repo.calls, ['confirm 1 none prereg_and_balance']);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('해제 확인 문구에 완등록금 먼저 취소 규칙이 나온다', (tester) async {
      final repo = _Repo(_event(), [
        _payment('1', EventPaymentState.fullPaid, paid: 90000),
      ]);
      await pump(tester, repo);
      await tester.pumpAndSettle();

      final undo = find.widgetWithText(OutlinedButton, '완납 해제');
      await tester.ensureVisible(undo);
      await tester.pumpAndSettle();
      await tester.tap(undo);
      await tester.pumpAndSettle();
      expect(find.textContaining('완등록금을 먼저 취소'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '취소'));
      await tester.pumpAndSettle();
      expect(repo.calls, isEmpty);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('서버가 상태 변경(P0009)을 알리면 안내 메시지가 나오고 목록을 다시 받는다', (tester) async {
      final repo = _Repo(_event(), [_payment('1', EventPaymentState.none)])
        ..confirmError = const AppExceptionLike('송금 상태가 변경되었습니다. 새로고침 후 다시 시도해 주세요.');
      await pump(tester, repo);
      await tester.pumpAndSettle();
      final before = repo.fetchPaymentsCalls;

      final confirm = find.widgetWithText(FilledButton, '가등록 확인');
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(FilledButton, '가등록 확인'),
      ));
      await tester.pumpAndSettle();

      expect(find.textContaining('새로고침 후 다시 시도'), findsOneWidget);
      expect(repo.fetchPaymentsCalls, greaterThan(before));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('가등록 없는 이벤트는 기존 스위치 화면 그대로다', (tester) async {
      final plain = Event(
        id: 'e1',
        campusId: 'k',
        title: '일반',
        amount: 10000,
        dueDate: null,
        description: '',
        createdAt: DateTime(2026, 9, 1),
      );
      final repo = _Repo(plain, [
        EventPayment(
          id: '1',
          eventId: 'e1',
          userId: 'u1',
          isPaid: false,
          paidAt: null,
          member: const EventMember(studentId: '20240001', name: '홍길동'),
        ),
      ]);
      await pump(tester, repo);
      await tester.pumpAndSettle();
      expect(find.byType(Switch), findsOneWidget);
      expect(find.text('미납'), findsWidgets);
      expect(find.text('가등록 확인'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}

class AppExceptionLike implements Exception {
  const AppExceptionLike(this.message);

  final String message;

  @override
  String toString() => message;
}

class _Repo implements EventRepository {
  _Repo(this.event, this.payments);

  final Event event;
  List<EventPayment> payments;
  Completer<List<EventPayment>>? pendingPayments;
  Future<EventPayment?> Function(String id)? onFetchPayment;
  bool failPayments = false;
  Object? confirmError;
  final List<String> calls = [];
  int fetchPaymentsCalls = 0;

  @override
  Future<Event?> fetchEvent(String id) async => event;

  @override
  Future<List<EventPayment>> fetchPayments(String eventId) {
    fetchPaymentsCalls++;
    if (failPayments) return Future.error(StateError('load failed'));
    final pending = pendingPayments;
    if (pending != null) {
      pendingPayments = null;
      return pending.future;
    }
    return Future.value(payments);
  }

  @override
  Future<EventPayment?> fetchPayment(String paymentId) =>
      onFetchPayment?.call(paymentId) ??
      Future.value(payments.where((p) => p.id == paymentId).firstOrNull);

  @override
  Future<Map<String, EventSummary>> fetchSummaries() async => const {};

  @override
  Future<void> confirmPayment(
    String paymentId, {
    required EventPaymentState expectedState,
    EventPayType type = EventPayType.full,
  }) async {
    final error = confirmError;
    if (error != null) throw error;
    calls.add('confirm $paymentId ${expectedState.wire} ${type.wire}');
  }

  @override
  Future<void> undoPayment(
    String paymentId, {
    required EventPaymentState expectedState,
  }) async => calls.add('undo $paymentId ${expectedState.wire}');

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
