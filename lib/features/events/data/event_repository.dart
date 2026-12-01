import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/supabase/postgrest_ext.dart';
import '../../../core/utils/app_exception.dart';
import '../domain/event.dart';

const _paymentColumns =
    'id, event_id, user_id, is_paid, paid_at, confirmed_by, confirmed_deposit_id, '
    'amount_override, payment_state, prereg_deposit_id, prereg_paid_at, '
    'prereg_confirmed_by, prereg_paid_amount, paid_amount, paid_whole_total, '
    'member:profiles!event_payments_user_id_fkey(student_id, name)';

class EventRepository {
  EventRepository(this._client);

  final SupabaseClient _client;

  // ---------------------------------------------------------------- 이벤트

  /// 화면 표시 순서는 [sortEventsForDisplay] 참고.
  Future<List<Event>> fetchEvents(String campusId) async {
    final rows = await _client
        .from('events')
        .select()
        .eq('campus_id', campusId)
        .order('created_at', ascending: false);
    return sortEventsForDisplay(rows.map(Event.fromJson), DateTime.now());
  }

  Future<Event?> fetchEvent(String id) async {
    final row = await _client
        .from('events')
        .select()
        .eq('id', id)
        .maybeSingle();
    return row == null ? null : Event.fromJson(row);
  }

  /// 이벤트를 만들고 id 를 돌려준다. 송금 대상은 관리자가 따로 추가한다.
  Future<String> createEvent(String campusId, EventInput input) async {
    final row = await _client
        .from('events')
        .insert({...input.toJson(), 'campus_id': campusId})
        .select('id')
        .single();
    return row['id'] as String;
  }

  Future<void> updateEvent(String id, EventInput input) => _client
      .from('events')
      .update(input.toJson())
      .eq('id', id)
      .expectAffected();

  /// 가등록 없던 이벤트를 가등록 이벤트로 바꾼다. 이미 낸 회원 처리와 이벤트 수정이 한 번에 저장된다.
  /// 이미 가등록 이벤트이면(다른 관리자가 먼저 바꿈) 실패한다.
  Future<void> convertEventToPrereg(String id, EventInput input) {
    final paidAs = input.convertPaidAs;
    if (paidAs == null) {
      throw ArgumentError('convertPaidAs 가 필요합니다.');
    }
    final json = input.toJson();
    return _rpc('admin_convert_event_to_prereg', {
      'p_event_id': id,
      'p_title': json['title'],
      'p_amount': json['amount'],
      'p_due_date': json['due_date'],
      'p_description': json['description'],
      'p_deposit_name': json['deposit_name'],
      'p_auto_enroll_new_members': json['auto_enroll_new_members'],
      'p_prereg_amount': json['prereg_amount'],
      'p_prereg_discount': json['prereg_discount'],
      'p_prereg_end_date': json['prereg_end_date'],
      'p_paid_as': paidAs.wire,
    }, staleMessage: '이미 가등록 이벤트입니다. 새로고침 후 다시 시도해 주세요.');
  }

  Future<void> deleteEvent(String id) =>
      _client.from('events').delete().eq('id', id).expectAffected();

  /// 이벤트 id → 송금 요약. 관리자는 전체, 회원은 본인 행만 집계된다(RLS).
  Future<Map<String, EventSummary>> fetchSummaries() async {
    final rows = await _client.from('event_payment_summaries').select();
    return {
      for (final r in rows) r['event_id'] as String: EventSummary.fromJson(r),
    };
  }

  // ---------------------------------------------------------------- 송금

  /// 본인 송금 현황: 이벤트 id → 송금 행. 행이 없으면 대상이 아니다.
  Future<Map<String, EventPayment>> fetchMyPayments(String userId) async {
    final rows = await _client
        .from('event_payments')
        .select(
          'id, event_id, user_id, is_paid, paid_at, confirmed_by, '
          'confirmed_deposit_id, amount_override, payment_state, '
          'prereg_paid_at, prereg_paid_amount, paid_amount, paid_whole_total',
        )
        .eq('user_id', userId);
    return {
      for (final r in rows) r['event_id'] as String: EventPayment.fromJson(r),
    };
  }

  Future<List<EventPayment>> fetchPayments(String eventId) async {
    final rows = await _client
        .from('event_payments')
        .select(_paymentColumns)
        .eq('event_id', eventId);
    final list = rows.map(EventPayment.fromJson).toList()
      ..sort(
        (a, b) =>
            (a.member?.studentId ?? '').compareTo(b.member?.studentId ?? ''),
      );
    return list;
  }

  /// 한 행의 현재 값. 돈 동작 직전에 화면 캐시 대신 서버 값을 다시 받을 때 쓴다.
  Future<EventPayment?> fetchPayment(String paymentId) async {
    final row = await _client
        .from('event_payments')
        .select(_paymentColumns)
        .eq('id', paymentId)
        .maybeSingle();
    return row == null ? null : EventPayment.fromJson(row);
  }

  /// 송금 여부 변경(가등록이 없는 이벤트의 전액 확인/해제). 확인 시각/확인자는 DB 트리거가 기록한다.
  Future<void> setPaid(String paymentId, {required bool isPaid}) => isPaid
      ? confirmPayment(paymentId, expectedState: EventPaymentState.none)
      : undoPayment(paymentId, expectedState: EventPaymentState.fullPaid);

  /// 현금 등으로 직접 확인한다. [expectedState] 는 화면이 본 현재 상태이고, 다르면(다른 관리자가 먼저 바꿈) 실패한다.
  Future<void> confirmPayment(
    String paymentId, {
    required EventPaymentState expectedState,
    EventPayType type = EventPayType.full,
  }) => _rpc('admin_set_event_payment_paid', {
    'p_payment_id': paymentId,
    'p_expected_state': expectedState.wire,
    'p_payment_type': type.wire,
  }, staleMessage: '송금 상태가 변경되었습니다. 새로고침 후 다시 시도해 주세요.');

  /// 확인을 되돌린다. 완납은 완등록금(합산이면 가등록까지), 가등록 입금 상태는 가등록을 해제한다.
  Future<void> undoPayment(
    String paymentId, {
    required EventPaymentState expectedState,
  }) => _rpc('admin_undo_event_payment_paid', {
    'p_payment_id': paymentId,
    'p_expected_state': expectedState.wire,
  }, staleMessage: '송금 상태가 변경되었습니다. 새로고침 후 다시 시도해 주세요.');

  /// 이 회원에게만 적용할 금액. null 이면 이벤트 기본 금액으로 되돌린다.
  Future<void> setAmountOverride(
    String paymentId,
    int? oldAmount,
    int? amount,
  ) => _rpc('admin_set_event_payment_override', {
    'p_payment_id': paymentId,
    'p_old_amount': oldAmount,
    'p_amount': amount,
  }, staleMessage: '회원 금액이 변경되었습니다. 새로고침 후 다시 시도해 주세요.');

  /// 서버 RPC 호출. 비교-후-쓰기(CAS) 실패(P0009)는 사용자 메시지로 바꾼다.
  Future<void> _rpc(
    String name,
    Map<String, dynamic> params, {
    required String staleMessage,
  }) async {
    try {
      await _client.rpc<void>(name, params: params);
    } on PostgrestException catch (e) {
      if (e.code == 'P0009') throw AppException(staleMessage);
      rethrow;
    }
  }

  Future<void> addTargets(String eventId, Iterable<String> userIds) => _client
      .from('event_payments')
      .upsert(
        [
          for (final id in userIds) {'event_id': eventId, 'user_id': id},
        ],
        onConflict: 'event_id,user_id',
        ignoreDuplicates: true,
      );

  Future<void> removeTarget(String paymentId) => _client
      .from('event_payments')
      .delete()
      .eq('id', paymentId)
      .expectAffected();
}
