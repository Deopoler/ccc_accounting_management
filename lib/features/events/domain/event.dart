import 'dart:math';

import '../../textbooks/domain/order_round.dart';

class Event {
  const Event({
    required this.id,
    this.campusId = '',
    required this.title,
    required this.amount,
    required this.dueDate,
    required this.description,
    required this.createdAt,
    this.depositName = '',
    this.autoEnrollNewMembers = false,
    this.preregAmount,
    this.preregDiscount,
    this.preregEndDate,
  });

  factory Event.fromJson(Map<String, dynamic> json) => Event(
    id: json['id'] as String,
    campusId: json['campus_id'] as String? ?? '',
    title: json['title'] as String,
    amount: json['amount'] as int,
    dueDate: switch (json['due_date']) {
      final String d => parseDateOnly(d),
      _ => null,
    },
    description: json['description'] as String? ?? '',
    createdAt: DateTime.parse(json['created_at'] as String),
    depositName: json['deposit_name'] as String? ?? '',
    autoEnrollNewMembers: json['auto_enroll_new_members'] as bool? ?? false,
    preregAmount: json['prereg_amount'] as int?,
    preregDiscount: json['prereg_discount'] as int?,
    preregEndDate: switch (json['prereg_end_date']) {
      final String d => parseDateOnly(d),
      _ => null,
    },
  );

  final String id;
  final String campusId;
  final String title;
  final int amount;
  final DateTime? dueDate;
  final String description;
  final DateTime createdAt;

  /// 입금자명 형식. `{이름}`, `{학번}` 자리표시자를 쓸 수 있고, 비어 있으면 회원 이름.
  final String depositName;

  /// 켜 두면 가입이 승인된 같은 캠퍼스 회원이 마감 전까지 송금 대상에 자동 추가된다.
  final bool autoEnrollNewMembers;
  final int? preregAmount;
  final int? preregDiscount;
  final DateTime? preregEndDate;

  bool get hasPrereg => preregAmount != null &&
      preregDiscount != null &&
      preregEndDate != null;

  /// 회원에게 안내할 입금자명.
  String depositNameFor({required String name, required String studentId}) =>
      renderDepositName(depositName, name: name, studentId: studentId);

  /// 마감일까지 남은 일수 (오늘 마감이면 0, 지났으면 음수). 마감일이 없으면 null.
  int? daysLeft(DateTime today) {
    final due = dueDate;
    if (due == null) return null;
    final t = DateTime(today.year, today.month, today.day);
    return DateTime(due.year, due.month, due.day).difference(t).inDays;
  }
}

/// 입금자명 자리표시자
const depositNamePlaceholders = ['{이름}', '{학번}'];

String renderDepositName(
  String template, {
  required String name,
  required String studentId,
}) {
  final t = template.trim();
  if (t.isEmpty) return name;
  return t.replaceAll('{이름}', name).replaceAll('{학번}', studentId);
}

/// 진행 중(마감 임박순) → 마감일 없음(최신순) → 지난 이벤트(최근 마감순).
List<Event> sortEventsForDisplay(Iterable<Event> events, DateTime today) {
  int group(Event e) {
    final d = e.daysLeft(today);
    if (d == null) return 1;
    return d >= 0 ? 0 : 2;
  }

  return events.toList()..sort((a, b) {
    final g = group(a).compareTo(group(b));
    if (g != 0) return g;
    return switch (group(a)) {
      0 => a.dueDate!.compareTo(b.dueDate!),
      2 => b.dueDate!.compareTo(a.dueDate!),
      _ => b.createdAt.compareTo(a.createdAt),
    };
  });
}

/// `D-3`, `D-Day`, `마감`
String? dDayLabel(int? daysLeft) {
  if (daysLeft == null) return null;
  if (daysLeft > 0) return 'D-$daysLeft';
  if (daysLeft == 0) return 'D-Day';
  return '마감';
}

/// 기존 이벤트를 가등록 이벤트로 바꿀 때 이미 낸 회원을 어떻게 볼지. 서버 admin_convert_event_to_prereg 의 p_paid_as.
enum EventConvertPaidAs {
  full('full', '완등록으로'),
  prereg('prereg', '가등록으로');

  const EventConvertPaidAs(this.wire, this.label);

  final String wire;
  final String label;
}

class EventInput {
  const EventInput({
    required this.title,
    required this.amount,
    required this.dueDate,
    required this.description,
    this.depositName = '',
    this.autoEnrollNewMembers = false,
    this.preregAmount,
    this.preregDiscount,
    this.preregEndDate,
    this.convertPaidAs,
  });

  final String title;
  final int amount;
  final DateTime? dueDate;
  final String description;
  final String depositName;
  final bool autoEnrollNewMembers;
  final int? preregAmount;
  final int? preregDiscount;
  final DateTime? preregEndDate;

  /// 가등록 없던 이벤트에 가등록을 켜는 수정일 때만 값이 있다. 있으면 일반 수정 대신 전환 RPC 로 저장한다.
  final EventConvertPaidAs? convertPaidAs;

  Map<String, dynamic> toJson() => {
    'title': title,
    'amount': amount,
    'due_date': dueDate == null ? null : toDateOnly(dueDate!),
    'description': description,
    'deposit_name': depositName.trim(),
    'auto_enroll_new_members': autoEnrollNewMembers,
    'prereg_amount': preregAmount,
    'prereg_discount': preregDiscount,
    'prereg_end_date':
        preregEndDate == null ? null : toDateOnly(preregEndDate!),
  };
}

class EventMember {
  const EventMember({required this.studentId, required this.name});

  final String studentId;
  final String name;
}

/// 송금 대상의 입금 상태. 서버 event_payments.payment_state 와 같다.
enum EventPaymentState {
  none('none'),
  preregPaid('prereg_paid'),
  fullPaid('full_paid');

  const EventPaymentState(this.wire);

  final String wire;

  static EventPaymentState? parse(Object? value) {
    for (final state in values) {
      if (state.wire == value) return state;
    }
    return null;
  }
}

/// 관리자가 확인하는 지불 유형. 서버 admin_set_event_payment_paid 의 p_payment_type.
enum EventPayType {
  prereg('prereg'),
  balance('balance'),
  full('full'),
  preregAndBalance('prereg_and_balance');

  const EventPayType(this.wire);

  final String wire;
}

/// 서버 get_event_payment_amount 의 결과(기간 / 지불 유형 / 기대 금액 / 남은 금액).
class EventAmountResult {
  const EventAmountResult({
    required this.period,
    required this.payableType,
    required this.expectedAmount,
    required this.remaining,
  });

  /// 'prereg' | 'full' | 'none'(입금일을 모름)
  final String period;

  /// 'prereg' | 'balance' | 'full' | 'prereg_and_balance'
  final String payableType;
  final int expectedAmount;
  final int remaining;
}

class EventPayment {
  const EventPayment({
    required this.id,
    required this.eventId,
    required this.userId,
    required this.isPaid,
    required this.paidAt,
    this.confirmedBy,
    this.confirmedDepositId,
    this.amountOverride,
    EventPaymentState? paymentState,
    this.preregPaidAt,
    this.preregPaidAmount,
    this.paidAmount,
    this.preregDepositId,
    this.paidWholeTotal = false,
    this.member,
  }) : paymentState =
           paymentState ??
           (isPaid
               ? EventPaymentState.fullPaid
               : preregPaidAt != null
               ? EventPaymentState.preregPaid
               : EventPaymentState.none);

  factory EventPayment.fromJson(Map<String, dynamic> json) {
    final profile = json['member'] as Map<String, dynamic>?;
    return EventPayment(
      id: json['id'] as String,
      eventId: json['event_id'] as String,
      userId: json['user_id'] as String,
      isPaid: json['is_paid'] as bool,
      paidAt: switch (json['paid_at']) {
        final String t => DateTime.parse(t),
        _ => null,
      },
      confirmedBy: json['confirmed_by'] as String?,
      confirmedDepositId: json['confirmed_deposit_id'] as String?,
      amountOverride: json['amount_override'] as int?,
      paymentState: EventPaymentState.parse(json['payment_state']),
      preregPaidAt: switch (json['prereg_paid_at']) {
        final String t => DateTime.parse(t),
        _ => null,
      },
      preregPaidAmount: json['prereg_paid_amount'] as int?,
      paidAmount: json['paid_amount'] as int?,
      preregDepositId: json['prereg_deposit_id'] as String?,
      paidWholeTotal: json['paid_whole_total'] as bool? ?? false,
      member: profile == null
          ? null
          : EventMember(
              studentId: profile['student_id'] as String,
              name: profile['name'] as String,
            ),
    );
  }

  final String id;
  final String eventId;
  final String userId;
  final bool isPaid;
  final DateTime? paidAt;
  final String? confirmedBy;
  final String? confirmedDepositId;

  /// 이 회원에게만 적용되는 금액. null 이면 이벤트 기본 금액.
  final int? amountOverride;

  /// 서버 값. 옛 응답(payment_state 없음)이면 is_paid / prereg_paid_at 으로 정한다.
  final EventPaymentState paymentState;
  final DateTime? preregPaidAt;

  /// 가등록 입금으로 기록된 금액(가등록 입금 전이면 null).
  final int? preregPaidAmount;

  /// 완납으로 기록된 총 납부액. 옛 행은 null (이때는 [amountFor] 로 대신한다).
  final int? paidAmount;
  final String? preregDepositId;

  /// 가등록 + 완등록금을 한 번에 받은 합산 건.
  final bool paidWholeTotal;
  final EventMember? member;

  bool get hasCustomAmount => amountOverride != null;

  /// 입금 알림으로 자동 확인된 송금인지.
  bool get isAutoConfirmed =>
      isPaid && confirmedDepositId != null && confirmedBy == null;

  /// 실제로 내야 하는 금액.
  int amountFor(Event event) => amountOverride ?? event.amount;

  /// 서버 get_event_payment_amount 와 같은 규칙. [depositDate] 는 Asia/Seoul 달력 날짜(시각은 무시).
  /// [depositAmount] 가 가등록 기간의 할인 총액과 같으면 합산(prereg_and_balance)으로 본다.
  EventAmountResult amountAt(
    Event event,
    DateTime? depositDate, {
    int? depositAmount,
  }) {
    final full = amountFor(event);
    final isFullPaid = paymentState == EventPaymentState.fullPaid;
    if (!event.hasPrereg) {
      return EventAmountResult(
        period: depositDate == null ? 'none' : 'full',
        payableType: 'full',
        expectedAmount: full,
        // 가등록 설정이 꺼진 뒤에도 남아 있는 가등록 입금은 남은 금액에서 뺀다(0 미만 없음).
        remaining: isFullPaid ? 0 : max(full - (preregPaidAmount ?? 0), 0),
      );
    }

    final prereg = event.preregAmount!;
    final discounted = full - event.preregDiscount!;
    // 설정 기준 잔금(가등록/합산을 받을 수 있는지)과 기록 기준 잔금(가등록 입금 후 남은 금액).
    final balance = discounted - prereg;
    final recordedBalance = discounted - (preregPaidAmount ?? prereg);
    final period = depositDate == null
        ? 'none'
        : _dateOnly(depositDate).isAfter(_dateOnly(event.preregEndDate!))
        ? 'full'
        : 'prereg';

    String payableType;
    int expected;
    int remaining;
    if (isFullPaid) {
      payableType = 'full';
      expected = preregPaidAt != null ? discounted : full;
      remaining = 0;
    } else if (paymentState == EventPaymentState.preregPaid) {
      payableType = 'balance';
      expected = remaining = max(recordedBalance, 0);
    } else if (period == 'prereg' && balance > 0 && depositAmount == discounted) {
      payableType = 'prereg_and_balance';
      expected = remaining = discounted;
    } else if (period == 'prereg') {
      payableType = 'prereg';
      expected = remaining = prereg;
    } else {
      payableType = 'full';
      expected = remaining = full;
    }
    if (balance <= 0 && paymentState == EventPaymentState.none) {
      expected = remaining = 0;
    }
    return EventAmountResult(
      period: period,
      payableType: payableType,
      expectedAmount: expected,
      remaining: remaining,
    );
  }

  static DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

  EventPayment copyWith({
    bool? isPaid,
    int? Function()? amountOverride,
    EventPaymentState? paymentState,
  }) {
    final paid = isPaid ?? this.isPaid;
    return EventPayment(
      id: id,
      eventId: eventId,
      userId: userId,
      isPaid: paid,
      paidAt: paid ? (paidAt ?? DateTime.now()) : null,
      confirmedBy: paid ? confirmedBy : null,
      confirmedDepositId: paid ? confirmedDepositId : null,
      amountOverride: amountOverride == null
          ? this.amountOverride
          : amountOverride(),
      paymentState: paymentState ?? (isPaid == null ? this.paymentState : null),
      preregPaidAt: preregPaidAt,
      preregPaidAmount: preregPaidAmount,
      paidAmount: paid ? paidAmount : null,
      preregDepositId: preregDepositId,
      paidWholeTotal: paid ? paidWholeTotal : false,
      member: member,
    );
  }
}

/// 이벤트별 송금 요약 (event_payment_summaries 뷰 또는 목록에서 계산).
class EventSummary {
  const EventSummary({
    required this.targetCount,
    required this.paidCount,
    required this.collectedAmount,
    required this.expectedAmount,
    this.preregCount = 0,
    this.preregCollected = 0,
    this.balancePaidCount = 0,
    this.fullPaidCount = 0,
    this.balanceCollected,
    this.fullCollected,
  });

  factory EventSummary.fromJson(Map<String, dynamic> json) => EventSummary(
    targetCount: json['target_count'] as int,
    paidCount: json['paid_count'] as int,
    collectedAmount: (json['collected_amount'] as num).toInt(),
    expectedAmount: (json['expected_amount'] as num? ?? 0).toInt(),
    preregCount: (json['prereg_count'] as num? ?? 0).toInt(),
    preregCollected: (json['prereg_collected'] as num? ?? 0).toInt(),
    balancePaidCount: (json['balance_paid_count'] as num? ?? 0).toInt(),
    fullPaidCount: (json['full_paid_count'] as num? ?? 0).toInt(),
  );

  /// 개인별 금액을 반영해 계산한다.
  factory EventSummary.fromPayments(
    Iterable<EventPayment> payments,
    Event event,
  ) {
    var paid = 0;
    var collected = 0;
    var expected = 0;
    var count = 0;
    var preregCount = 0;
    var preregCollected = 0;
    var balancePaid = 0;
    var fullPaid = 0;
    var balanceCollected = 0;
    var fullCollected = 0;
    for (final p in payments) {
      final full = p.amountFor(event);
      count++;
      // 서버 event_payment_summaries 와 같다: 가등록 이벤트는 기록된 납부액과 할인 적용 후 기대액.
      expected += event.hasPrereg && p.preregPaidAt != null
          ? max(full - event.preregDiscount!, 0)
          : full;
      final preregAmount = p.preregPaidAmount ?? 0;
      if (p.preregPaidAt != null) {
        preregCount++;
        preregCollected += preregAmount;
      }
      if (p.isPaid) {
        paid++;
        final total = event.hasPrereg || p.preregPaidAt != null
            ? (p.paidAmount ?? full)
            : full;
        collected += total;
        if (p.preregPaidAt != null) {
          balancePaid++;
          balanceCollected += total - preregAmount;
        } else {
          fullPaid++;
          fullCollected += total;
        }
      } else {
        collected += preregAmount;
      }
    }
    return EventSummary(
      targetCount: count,
      paidCount: paid,
      collectedAmount: collected,
      expectedAmount: expected,
      preregCount: preregCount,
      preregCollected: preregCollected,
      balancePaidCount: balancePaid,
      fullPaidCount: fullPaid,
      balanceCollected: balanceCollected,
      fullCollected: fullCollected,
    );
  }

  static const empty = EventSummary(
    targetCount: 0,
    paidCount: 0,
    collectedAmount: 0,
    expectedAmount: 0,
  );

  final int targetCount;
  final int paidCount;
  final int collectedAmount;

  /// 대상 전원의 금액 합계 (개인별 금액 반영).
  final int expectedAmount;

  /// 가등록 입금을 한 회원 수(완등록금까지 낸 회원 포함)와 그 입금 합계.
  final int preregCount;
  final int preregCollected;

  /// 가등록 후 완납한 회원 수(완등록금 또는 합산) / 가등록 없이 완납한 회원 수.
  final int balancePaidCount;
  final int fullPaidCount;

  /// 완등록금으로 받은 금액 / 가등록 없이 전액으로 받은 금액. 서버 요약 뷰에는 없어 행 목록에서 계산했을 때만 있다.
  final int? balanceCollected;
  final int? fullCollected;

  /// 가등록 입금 후 아직 완등록금을 내지 않은 회원 수.
  int get preregPendingCount => preregCount - balancePaidCount;

  /// 가등록 관련 기록이 있어 가등록 단계별 숫자를 보여줄 가치가 있다.
  bool get hasPreregActivity => preregCount > 0;

  int get unpaidCount => targetCount - paidCount;

  int get outstandingAmount => expectedAmount - collectedAmount;

  /// 0.0 ~ 1.0
  double get rate => targetCount == 0 ? 0 : paidCount / targetCount;

  String get rateLabel => '${(rate * 100).round()}%';
}

/// 관리자 송금 현황 목록의 정렬 기준.
enum EventPaymentSort {
  studentId('학번순'),
  name('이름순'),
  paidAt('확인일순');

  const EventPaymentSort(this.label);
  final String label;
}

/// [sort] 기준으로 정렬한 새 목록. 같은 값이면 학번순.
/// 확인일순은 최근 확인이 위, 미납은 맨 아래.
List<EventPayment> sortEventPayments(
  Iterable<EventPayment> payments,
  EventPaymentSort sort,
) {
  int byStudentId(EventPayment a, EventPayment b) =>
      (a.member?.studentId ?? '').compareTo(b.member?.studentId ?? '');

  int compare(EventPayment a, EventPayment b) {
    switch (sort) {
      case EventPaymentSort.studentId:
        return byStudentId(a, b);
      case EventPaymentSort.name:
        final c = (a.member?.name ?? '').compareTo(b.member?.name ?? '');
        return c != 0 ? c : byStudentId(a, b);
      case EventPaymentSort.paidAt:
        final pa = a.paidAt, pb = b.paidAt;
        if (pa == null && pb == null) return byStudentId(a, b);
        if (pa == null) return 1;
        if (pb == null) return -1;
        final c = pb.compareTo(pa);
        return c != 0 ? c : byStudentId(a, b);
    }
  }

  return payments.toList()..sort(compare);
}
