import 'dart:convert';
import 'dart:io';

import 'package:ccc_accounting_management/core/utils/app_exception.dart';
import 'package:ccc_accounting_management/features/events/data/event_repository.dart';
import 'package:ccc_accounting_management/features/events/domain/event.dart';
import 'package:ccc_accounting_management/features/textbooks/domain/order_round.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Map<String, dynamic> _eventJson(Map<String, dynamic> spec, {int? amount}) => {
  'id': 'e',
  'title': 'e',
  'amount': amount ?? spec['amount'],
  'due_date': spec['dueDate'],
  'prereg_amount': spec['preregAmount'],
  'prereg_discount': spec['preregDiscount'],
  'prereg_end_date': spec['preregEndDate'],
  'description': '',
  'created_at': '2026-09-01T00:00:00Z',
};

Map<String, dynamic> _paymentJson(Map<String, dynamic> extra) => {
  'id': 'p',
  'event_id': 'e',
  'user_id': 'u',
  'is_paid': false,
  ...extra,
};

void main() {
  group('가등록 금액 규칙 (supabase/tests/event_prereg.test.mjs 와 같은 표)', () {
    final table =
        jsonDecode(
              File('test/fixtures/event_amount_cases.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final events = table['events'] as Map<String, dynamic>;

    for (final raw in table['cases'] as List<dynamic>) {
      final c = raw as Map<String, dynamic>;
      test(c['name'] as String, () {
        final spec = events[c['event']] as Map<String, dynamic>;
        final state = c['state'] as String;
        final slot = c['preregSlot'] as bool;
        final payment = EventPayment.fromJson(
          _paymentJson({
            'is_paid': state == 'full_paid',
            'amount_override': c['override'],
            'payment_state': state,
            'prereg_paid_at': slot ? '2026-10-01T01:00:00Z' : null,
            'prereg_paid_amount': slot
                ? (c['preregPaidAmount'] ?? spec['preregAmount'])
                : null,
          }),
        );
        final date = c['date'] == null
            ? null
            : parseDateOnly(c['date'] as String);

        final result = payment.amountAt(
          Event.fromJson(_eventJson(spec)),
          date,
          depositAmount: c['depositAmount'] as int?,
        );

        final expected = c['expect'] as Map<String, dynamic>;
        expect(result.period, expected['period']);
        expect(result.payableType, expected['payableType']);
        expect(result.expectedAmount, expected['expectedAmount']);
        expect(result.remaining, expected['remaining']);
      });
    }
  });

  group('이벤트 가등록 설정 입출력', () {
    test('fromJson 은 가등록 설정을 읽고 없으면 가등록 없음', () {
      final event = Event.fromJson({
        'id': 'e',
        'title': 'e',
        'amount': 100000,
        'due_date': '2026-10-31',
        'prereg_amount': 30000,
        'prereg_discount': 10000,
        'prereg_end_date': '2026-10-02',
        'description': '',
        'created_at': '2026-09-01T00:00:00Z',
      });
      expect(event.hasPrereg, isTrue);
      expect(event.preregEndDate, DateTime(2026, 10, 2));
      expect(
        Event.fromJson({
          'id': 'e',
          'title': 'e',
          'amount': 1,
          'description': '',
          'created_at': '2026-09-01T00:00:00Z',
        }).hasPrereg,
        isFalse,
      );
    });

    test('EventInput.toJson 은 가등록 설정을 날짜 문자열로 보낸다', () {
      final json = EventInput(
        title: 'MT',
        amount: 100000,
        dueDate: DateTime(2026, 10, 31),
        description: '',
        preregAmount: 30000,
        preregDiscount: 10000,
        preregEndDate: DateTime(2026, 10, 2),
      ).toJson();
      expect(json['prereg_amount'], 30000);
      expect(json['prereg_discount'], 10000);
      expect(json['prereg_end_date'], '2026-10-02');
      final plain = EventInput(
        title: 'MT',
        amount: 1,
        dueDate: null,
        description: '',
      ).toJson();
      expect(plain['prereg_amount'], isNull);
      expect(plain['prereg_end_date'], isNull);
    });
  });

  group('송금 상태 파싱', () {
    test('서버 payment_state 를 그대로 읽는다', () {
      expect(
        EventPayment.fromJson(
          _paymentJson({'payment_state': 'prereg_paid'}),
        ).paymentState,
        EventPaymentState.preregPaid,
      );
      expect(
        EventPayment.fromJson(
          _paymentJson({'payment_state': 'full_paid', 'is_paid': true}),
        ).paymentState,
        EventPaymentState.fullPaid,
      );
    });

    test('옛 응답(payment_state 없음)은 is_paid / prereg_paid_at 으로 정한다', () {
      expect(
        EventPayment.fromJson(_paymentJson({})).paymentState,
        EventPaymentState.none,
      );
      expect(
        EventPayment.fromJson(_paymentJson({'is_paid': true})).paymentState,
        EventPaymentState.fullPaid,
      );
      expect(
        EventPayment.fromJson(
          _paymentJson({
            'prereg_paid_at': '2026-10-01T01:00:00Z',
            'prereg_paid_amount': 30000,
          }),
        ).paymentState,
        EventPaymentState.preregPaid,
      );
    });

    test('알 수 없는 값은 파싱되지 않고 is_paid 로 대체된다', () {
      expect(EventPaymentState.parse('weird'), isNull);
      expect(
        EventPayment.fromJson(
          _paymentJson({'payment_state': 'weird'}),
        ).paymentState,
        EventPaymentState.none,
      );
    });

    test('copyWith 로 완납을 바꾸면 상태도 다시 정한다', () {
      final p = EventPayment.fromJson(_paymentJson({}));
      final paid = p.copyWith(isPaid: true);
      expect(paid.paymentState, EventPaymentState.fullPaid);
      expect(paid.copyWith(isPaid: false).paymentState, EventPaymentState.none);
    });
  });

  group('EventSummary.fromPayments 는 서버 요약 뷰와 같은 계산', () {
    final fixture =
        jsonDecode(
              File('test/fixtures/event_amount_cases.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final spec =
        (fixture['events'] as Map<String, dynamic>)['prereg']
            as Map<String, dynamic>;
    const preregSlot = {
      'prereg_paid_at': '2026-10-01T01:00:00Z',
      'prereg_paid_amount': 30000,
    };

    test('가등록 이벤트: 기록된 납부액과 할인 적용 후 기대액', () {
      final summary = EventSummary.fromPayments([
        EventPayment.fromJson(_paymentJson(preregSlot)),
        EventPayment.fromJson(
          _paymentJson({...preregSlot, 'is_paid': true, 'paid_amount': 90000}),
        ),
        EventPayment.fromJson(
          _paymentJson({'is_paid': true, 'paid_amount': 100000}),
        ),
        EventPayment.fromJson(_paymentJson({})),
      ], Event.fromJson(_eventJson(spec)));
      expect(summary.targetCount, 4);
      expect(summary.paidCount, 2);
      expect(summary.collectedAmount, 30000 + 90000 + 100000);
      expect(summary.expectedAmount, 90000 + 90000 + 100000 + 100000);
    });

    test('입금 후 이벤트 금액이 바뀌어도 수금액은 기록 기준이다', () {
      final changed = Event.fromJson({
        ..._eventJson(spec, amount: 120000),
        'prereg_discount': 20000,
      });
      final summary = EventSummary.fromPayments([
        EventPayment.fromJson(
          _paymentJson({...preregSlot, 'is_paid': true, 'paid_amount': 90000}),
        ),
      ], changed);
      expect(summary.collectedAmount, 90000);
      expect(summary.expectedAmount, 100000);
      expect(summary.outstandingAmount, 10000);
    });

    test('가등록 설정이 꺼진 뒤에도 남은 가등록 입금은 수금액에 합산된다', () {
      final off = Event.fromJson({
        ..._eventJson(spec),
        'prereg_amount': null,
        'prereg_discount': null,
        'prereg_end_date': null,
      });
      final summary = EventSummary.fromPayments([
        EventPayment.fromJson(_paymentJson(preregSlot)),
        EventPayment.fromJson(
          _paymentJson({...preregSlot, 'is_paid': true, 'paid_amount': 90000}),
        ),
      ], off);
      expect(summary.collectedAmount, 30000 + 90000);
      expect(summary.expectedAmount, 200000);
      expect(summary.paidCount, 1);
    });

    test('가등록이 없는 이벤트는 기존 계산(개인 금액 반영)', () {
      final summary = EventSummary.fromPayments(
        [
          EventPayment.fromJson(_paymentJson({'is_paid': true})),
          EventPayment.fromJson(
            _paymentJson({'is_paid': true, 'amount_override': 20000}),
          ),
          EventPayment.fromJson(_paymentJson({})),
        ],
        Event.fromJson({
          ..._eventJson(spec),
          'prereg_amount': null,
          'prereg_discount': null,
          'prereg_end_date': null,
        }),
      );
      expect(summary.collectedAmount, 120000);
      expect(summary.expectedAmount, 220000);
    });
  });

  group('EventRepository 는 송금 변경을 RPC 로만 호출한다', () {
    late HttpServer server;
    late SupabaseClient client;
    late EventRepository repo;
    final calls = <({String path, Map<String, dynamic> body})>[];
    var failWith = '';

    setUp(() async {
      calls.clear();
      failWith = '';
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        calls.add((
          path: '${request.method} ${request.uri.path}',
          body: body.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(body) as Map<String, dynamic>,
        ));
        request.response.headers.contentType = ContentType.json;
        if (failWith.isNotEmpty) {
          request.response.statusCode = 400;
          request.response.write(
            jsonEncode({'code': failWith, 'message': 'stale', 'details': null}),
          );
        } else {
          request.response.write('null');
        }
        await request.response.close();
      });
      client = SupabaseClient(
        'http://127.0.0.1:${server.port}',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );
      repo = EventRepository(client);
    });

    tearDown(() async {
      await client.dispose();
      await server.close(force: true);
    });

    test('confirmPayment: 현재 상태와 지불 유형을 함께 보낸다', () async {
      await repo.confirmPayment(
        'pay-1',
        expectedState: EventPaymentState.preregPaid,
        type: EventPayType.balance,
      );
      expect(calls.single.path, 'POST /rest/v1/rpc/admin_set_event_payment_paid');
      expect(calls.single.body, {
        'p_payment_id': 'pay-1',
        'p_expected_state': 'prereg_paid',
        'p_payment_type': 'balance',
      });
    });

    test('undoPayment: 되돌릴 상태를 보낸다', () async {
      await repo.undoPayment(
        'pay-1',
        expectedState: EventPaymentState.fullPaid,
      );
      expect(
        calls.single.path,
        'POST /rest/v1/rpc/admin_undo_event_payment_paid',
      );
      expect(calls.single.body, {
        'p_payment_id': 'pay-1',
        'p_expected_state': 'full_paid',
      });
    });

    test('setPaid(가등록 없는 이벤트): 전액 확인은 none -> full, 해제는 full_paid', () async {
      await repo.setPaid('pay-1', isPaid: true);
      await repo.setPaid('pay-1', isPaid: false);
      expect(calls.map((c) => c.path), [
        'POST /rest/v1/rpc/admin_set_event_payment_paid',
        'POST /rest/v1/rpc/admin_undo_event_payment_paid',
      ]);
      expect(calls[0].body['p_expected_state'], 'none');
      expect(calls[0].body['p_payment_type'], 'full');
      expect(calls[1].body['p_expected_state'], 'full_paid');
    });

    test('setAmountOverride: 이전 값과 함께 보낸다', () async {
      await repo.setAmountOverride('pay-1', 10000, null);
      expect(
        calls.single.path,
        'POST /rest/v1/rpc/admin_set_event_payment_override',
      );
      expect(calls.single.body, {
        'p_payment_id': 'pay-1',
        'p_old_amount': 10000,
        'p_amount': null,
      });
    });

    test('상태가 이미 바뀌었으면(P0009) 새로고침 안내 메시지로 바꾼다', () async {
      failWith = 'P0009';
      await expectLater(
        repo.confirmPayment('pay-1', expectedState: EventPaymentState.none),
        throwsA(
          isA<AppException>().having(
            (e) => e.message,
            'message',
            contains('새로고침'),
          ),
        ),
      );
      await expectLater(
        repo.setAmountOverride('pay-1', null, 5000),
        throwsA(isA<AppException>()),
      );
    });

    test('다른 오류는 그대로 전달한다', () async {
      failWith = 'P0001';
      await expectLater(
        repo.undoPayment('pay-1', expectedState: EventPaymentState.fullPaid),
        throwsA(isA<PostgrestException>()),
      );
    });
  });

  group('전환 저장소 호출', () {
    late HttpServer server;
    late SupabaseClient client;
    late EventRepository repo;
    final requests = <({String path, Map<String, dynamic> body})>[];
    var status = 200;
    var responseBody = 'null';

    setUp(() async {
      requests.clear();
      status = 200;
      responseBody = 'null';
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        requests.add((
          path: req.uri.path,
          body: body.isEmpty
              ? <String, dynamic>{}
              : jsonDecode(body) as Map<String, dynamic>,
        ));
        req.response
          ..statusCode = status
          ..headers.contentType = ContentType.json
          ..write(responseBody);
        await req.response.close();
      });
      client = SupabaseClient(
        'http://127.0.0.1:${server.port}',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );
      repo = EventRepository(client);
    });

    tearDown(() async {
      await client.dispose();
      await server.close(force: true);
    });

    EventInput input(EventConvertPaidAs? paidAs) => EventInput(
      title: '수련회',
      amount: 150000,
      dueDate: DateTime(2026, 10, 31),
      description: '설명',
      depositName: ' {이름} ',
      autoEnrollNewMembers: true,
      preregAmount: 30000,
      preregDiscount: 10000,
      preregEndDate: DateTime(2026, 10, 2),
      convertPaidAs: paidAs,
    );

    test('이벤트 id 와 모든 수정 값과 이미 낸 금액 처리 방식을 한 번의 RPC 로 보낸다', () async {
      await repo.convertEventToPrereg('e1', input(EventConvertPaidAs.prereg));
      expect(requests, hasLength(1));
      expect(requests.single.path, '/rest/v1/rpc/admin_convert_event_to_prereg');
      expect(requests.single.body, {
        'p_event_id': 'e1',
        'p_title': '수련회',
        'p_amount': 150000,
        'p_due_date': '2026-10-31',
        'p_description': '설명',
        'p_deposit_name': '{이름}',
        'p_auto_enroll_new_members': true,
        'p_prereg_amount': 30000,
        'p_prereg_discount': 10000,
        'p_prereg_end_date': '2026-10-02',
        'p_paid_as': 'prereg',
      });
      await repo.convertEventToPrereg('e1', input(EventConvertPaidAs.full));
      expect(requests.last.body['p_paid_as'], 'full');
    });

    test('이미 가등록 이벤트이면(P0009) 새로고침 안내 메시지로 바뀐다', () async {
      status = 400;
      responseBody = jsonEncode({
        'code': 'P0009',
        'message': '이미 가등록 이벤트입니다. 새로고침 후 다시 시도해 주세요.',
      });
      await expectLater(
        repo.convertEventToPrereg('e1', input(EventConvertPaidAs.full)),
        throwsA(
          isA<AppException>().having(
            (e) => e.message,
            'message',
            contains('새로고침 후 다시 시도'),
          ),
        ),
      );
    });

    test('이미 낸 금액 처리 방식이 없으면 보내지 않는다', () {
      expect(
        () => repo.convertEventToPrereg('e1', input(null)),
        throwsArgumentError,
      );
      expect(requests, isEmpty);
    });
  });
}
