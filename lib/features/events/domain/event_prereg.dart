import '../../../core/utils/formatters.dart';
import 'event.dart';

/// 한국(Asia/Seoul, UTC+9) 달력 날짜. 서버가 입금일/오늘을 정하는 기준과 같다.
DateTime seoulDate(DateTime t) {
  final s = t.toUtc().add(const Duration(hours: 9));
  return DateTime(s.year, s.month, s.day);
}

/// 서버가 기록할 지불 유형(get_event_payment_amount 의 payable_type)의 한글 이름.
String payTypeLabel(String payableType) => switch (payableType) {
  'prereg' => '가등록',
  'balance' => '잔금',
  'prereg_and_balance' => '가등록+잔금',
  _ => '완납',
};

// ------------------------------------------------------------ 이벤트 폼 검증

/// 가등록 설정 폼의 항목별 오류 메시지. null 이면 통과. DB 제약과 같은 규칙이다.
class PreregFormErrors {
  const PreregFormErrors({
    this.preregAmount,
    this.discount,
    this.endDate,
    this.dueDate,
  });

  final String? preregAmount;
  final String? discount;
  final String? endDate;
  final String? dueDate;

  bool get hasAny =>
      preregAmount != null ||
      discount != null ||
      endDate != null ||
      dueDate != null;
}

/// 0 <= 할인 < 금액, 0 < 가등록금 < 금액 - 할인, 가등록 종료일 < 마감일(마감일 필수).
PreregFormErrors validatePreregForm({
  required int? amount,
  required int? preregAmount,
  required int? discount,
  required DateTime? endDate,
  required DateTime? dueDate,
}) {
  String? discountError;
  if (discount == null) {
    discountError = '가등록 할인액을 입력해 주세요. 할인이 없으면 0을 입력합니다.';
  } else if (amount != null && discount >= amount) {
    discountError = '할인액은 이벤트 금액(${_won(amount)})보다 작아야 합니다.';
  }

  String? preregError;
  if (preregAmount == null) {
    preregError = '가등록금을 입력해 주세요.';
  } else if (preregAmount <= 0) {
    preregError = '가등록금은 0원보다 커야 합니다.';
  } else if (amount != null && discount != null && discountError == null) {
    final discounted = amount - discount;
    if (preregAmount >= discounted) {
      preregError =
          '가등록금은 할인 적용 금액(${_won(discounted)})보다 작아야 합니다. 잔금이 남아야 합니다.';
    }
  }

  String? dueError;
  if (dueDate == null) dueError = '가등록을 받으려면 마감일이 필요합니다.';

  String? endError;
  if (endDate == null) {
    endError = '가등록 종료일을 선택해 주세요.';
  } else if (dueDate != null && !_dateOnly(endDate).isBefore(_dateOnly(dueDate))) {
    endError = '가등록 종료일은 마감일보다 앞이어야 합니다.';
  }

  return PreregFormErrors(
    preregAmount: preregError,
    discount: discountError,
    endDate: endError,
    dueDate: dueError,
  );
}

/// 폼 미리보기. 입력이 아직 유효하지 않으면 null.
class PreregPreview {
  const PreregPreview({
    required this.prereg,
    required this.balance,
    required this.total,
    required this.full,
  });

  final int prereg;
  final int balance;

  /// 가등록자 합계(전액 - 할인).
  final int total;

  /// 비가등록자 전액.
  final int full;

  String get preregLine => '가등록자: 가등록 ${_won(prereg)} + 잔금 ${_won(balance)} = 합계 ${_won(total)}';

  String get fullLine => '비가등록자: 전액 ${_won(full)}';
}

PreregPreview? previewPrereg({
  required int? amount,
  required int? preregAmount,
  required int? discount,
}) {
  if (amount == null || preregAmount == null || discount == null) return null;
  if (discount < 0 || discount >= amount) return null;
  final total = amount - discount;
  if (preregAmount <= 0 || preregAmount >= total) return null;
  return PreregPreview(
    prereg: preregAmount,
    balance: total - preregAmount,
    total: total,
    full: amount,
  );
}

// ------------------------------------------------------------ 상태 배지

/// 송금 상태 표시. 가등록 이벤트(또는 가등록 입금이 남은 행)는 미등록 / 가등록 / 완등록, 그 외는 미납 / 완납.
enum EventStatus {
  unregistered('미등록'),
  prereg('가등록'),
  registered('완등록'),
  unpaid('미납'),
  paid('완납');

  const EventStatus(this.label);

  final String label;

  /// 가등록 용어를 쓰는 상태인지(미등록 / 가등록 / 완등록).
  bool get isPreregTerm =>
      this == unregistered || this == prereg || this == registered;
}

bool usesPreregTerms(Event event, EventPayment payment) =>
    event.hasPrereg || payment.preregPaidAt != null;

EventStatus statusOf(Event event, EventPayment payment) {
  if (!usesPreregTerms(event, payment)) {
    return payment.isPaid ? EventStatus.paid : EventStatus.unpaid;
  }
  return switch (payment.paymentState) {
    EventPaymentState.none => EventStatus.unregistered,
    EventPaymentState.preregPaid => EventStatus.prereg,
    EventPaymentState.fullPaid => EventStatus.registered,
  };
}

// ------------------------------------------------------------ 기록액과 현재 기준 기대액의 차이

class PaymentDifference {
  const PaymentDifference({
    required this.label,
    required this.recorded,
    required this.expected,
  });

  /// 무엇의 차이인지(예: 가등록 입금, 납부).
  final String label;
  final int recorded;
  final int expected;

  /// 현재 기준 기대액 - 기록액. 양수면 더 받아야 하고 음수면 더 받았다.
  int get diff => expected - recorded;

  String get text =>
      '$label 기록 ${_won(recorded)} · 현재 기준 ${_won(expected)} '
      '(차액 ${diff > 0 ? '+' : '-'}${_won(diff.abs())})';
}

/// 기록된 납부액이 지금 설정 기준 기대액과 다르면 차이를 돌려준다. 기록은 바꾸지 않고 보여주기만 한다.
PaymentDifference? differenceOf(Event event, EventPayment payment) {
  switch (payment.paymentState) {
    case EventPaymentState.none:
      return null;
    case EventPaymentState.preregPaid:
      final recorded = payment.preregPaidAmount;
      final expected = event.preregAmount;
      if (recorded == null || expected == null || recorded == expected) {
        return null;
      }
      return PaymentDifference(
        label: '가등록 입금',
        recorded: recorded,
        expected: expected,
      );
    case EventPaymentState.fullPaid:
      final recorded = payment.paidAmount;
      if (recorded == null) return null;
      final expected = payment.amountAt(event, null).expectedAmount;
      if (recorded == expected) return null;
      return PaymentDifference(label: '납부', recorded: recorded, expected: expected);
  }
}

// ------------------------------------------------------------ 관리자 송금 확인/해제 동작

enum EventPayActionKind {
  confirmPrereg,
  confirmBalance,
  confirmFull,
  confirmWhole,
  undoBalance,
  undoPrereg,
}

class EventPayActionSpec {
  const EventPayActionSpec({
    required this.kind,
    required this.label,
    required this.expectedState,
    this.type,
    this.amount,
    this.disabledReason,
  });

  final EventPayActionKind kind;
  final String label;

  /// RPC 에 보낼 "화면이 본 상태".
  final EventPaymentState expectedState;

  /// 확인 동작이면 지불 유형, 해제 동작이면 null.
  final EventPayType? type;

  /// 확인 동작이면 기록될 금액.
  final int? amount;

  /// null 이면 실행할 수 있다. 값이 있으면 비활성화하고 이유를 보여준다.
  final String? disabledReason;

  bool get isUndo => type == null;
  bool get enabled => disabledReason == null;
}

const _lowAmountReason = '개인 금액이 가등록 설정보다 낮아 가등록 / 잔금으로 확인할 수 없습니다.';

/// 가등록 용어를 쓰는 행의 상태별 동작. 유효하지 않은 동작은 아예 넣지 않고,
/// 설정 때문에 막힌 동작은 이유와 함께 비활성화한다.
List<EventPayActionSpec> actionsFor(Event event, EventPayment payment) {
  final full = payment.amountFor(event);
  final prereg = event.preregAmount;
  final discount = event.preregDiscount;
  final discounted = discount == null ? null : full - discount;
  final balance = (discounted != null && prereg != null)
      ? discounted - prereg
      : null;
  final lowAmount = balance != null && balance <= 0;

  switch (payment.paymentState) {
    case EventPaymentState.none:
      if (!event.hasPrereg) {
        return [
          EventPayActionSpec(
            kind: EventPayActionKind.confirmFull,
            label: '완납 확인',
            expectedState: EventPaymentState.none,
            type: EventPayType.full,
            amount: full,
          ),
        ];
      }
      return [
        EventPayActionSpec(
          kind: EventPayActionKind.confirmPrereg,
          label: '가등록 확인',
          expectedState: EventPaymentState.none,
          type: EventPayType.prereg,
          amount: prereg,
          disabledReason: lowAmount ? _lowAmountReason : null,
        ),
        EventPayActionSpec(
          kind: EventPayActionKind.confirmWhole,
          label: '가등록+잔금 한 번에',
          expectedState: EventPaymentState.none,
          type: EventPayType.preregAndBalance,
          amount: discounted,
          disabledReason: lowAmount ? _lowAmountReason : null,
        ),
        EventPayActionSpec(
          kind: EventPayActionKind.confirmFull,
          label: '전액 완납 (할인 없음)',
          expectedState: EventPaymentState.none,
          type: EventPayType.full,
          amount: full,
        ),
      ];
    case EventPaymentState.preregPaid:
      return [
        if (event.hasPrereg)
          EventPayActionSpec(
            kind: EventPayActionKind.confirmBalance,
            label: '잔금 확인',
            expectedState: EventPaymentState.preregPaid,
            type: EventPayType.balance,
            amount: balance,
            disabledReason: lowAmount ? _lowAmountReason : null,
          ),
        const EventPayActionSpec(
          kind: EventPayActionKind.undoPrereg,
          label: '가등록 해제',
          expectedState: EventPaymentState.preregPaid,
        ),
      ];
    case EventPaymentState.fullPaid:
      return [
        EventPayActionSpec(
          kind: EventPayActionKind.undoBalance,
          label: isWholeTotal(payment) ? '해제 (가등록 포함)' : '완납 해제',
          expectedState: EventPaymentState.fullPaid,
        ),
      ];
  }
}

/// 가등록 + 잔금을 한 번에 받은 합산 건인지.
bool isWholeTotal(EventPayment p) =>
    p.paidWholeTotal ||
    (p.preregDepositId != null && p.preregDepositId == p.confirmedDepositId);

/// 확인 / 해제 전에 보여주는 설명. 서버가 실제로 하는 일과 같은 규칙을 말한다.
({String title, String message}) confirmTextFor(
  Event event,
  EventPayment payment,
  EventPayActionSpec action,
) {
  final name = payment.member?.name ?? '이 회원';
  switch (action.kind) {
    case EventPayActionKind.confirmPrereg:
      return (
        title: '가등록 확인',
        message: '$name의 가등록금 ${_won(action.amount!)} 입금을 확인합니다.',
      );
    case EventPayActionKind.confirmBalance:
      final paid = payment.preregPaidAmount;
      return (
        title: '잔금 확인',
        message:
            '$name의 잔금 ${_won(action.amount!)} 입금을 확인하고 완등록으로 바꿉니다.'
            '${paid == null ? '' : '\n이미 입금한 가등록금: ${_won(paid)}'}',
      );
    case EventPayActionKind.confirmWhole:
      return (
        title: '가등록과 잔금을 한 번에 확인',
        message:
            '$name이 할인 적용 합계 ${_won(action.amount!)}을 한 번에 입금한 것으로 확인합니다. '
            '가등록과 완등록이 함께 처리됩니다.',
      );
    case EventPayActionKind.confirmFull:
      return (
        title: '완납 확인',
        message: event.hasPrereg
            ? '$name의 전액 ${_won(action.amount!)} 입금을 확인합니다. 가등록 할인은 적용되지 않습니다.'
            : '$name의 ${_won(action.amount!)} 입금을 확인합니다.',
      );
    case EventPayActionKind.undoBalance:
      final linked = payment.confirmedDepositId != null
          ? '\n연결된 입금 내역은 확인 전 상태로 돌아갑니다.'
          : '';
      if (!usesPreregTerms(event, payment)) {
        return (
          title: '완납 해제',
          message: '$name의 완납 확인을 해제합니다.$linked',
        );
      }
      if (isWholeTotal(payment)) {
        return (
          title: '해제 (가등록 포함)',
          message:
              '$name은 가등록과 잔금을 한 번에 낸 건이라 해제하면 가등록과 완등록이 모두 풀리고 '
              '미등록으로 돌아갑니다.$linked',
        );
      }
      return (
        title: '잔금 해제',
        message:
            '$name의 잔금(완납) 확인만 해제하고 가등록 상태로 돌립니다. 가등록 입금은 그대로 둡니다.\n'
            '가등록 입금은 잔금을 먼저 취소해야 해제할 수 있습니다.$linked',
      );
    case EventPayActionKind.undoPrereg:
      final linked = payment.preregDepositId != null
          ? '\n연결된 입금 내역은 확인 전 상태로 돌아갑니다.'
          : '';
      return (
        title: '가등록 해제',
        message: '$name의 가등록 입금 확인을 해제하고 미등록으로 돌립니다.$linked',
      );
  }
}

// ------------------------------------------------------------ 회원 화면: 지금 낼 금액

class EventPayNow {
  const EventPayNow({
    required this.done,
    required this.needsCheck,
    required this.title,
    this.amount,
    this.notes = const [],
    this.paidLines = const [],
  });

  /// 완등록(완납)까지 끝났다.
  final bool done;

  /// 금액을 정할 수 없어 관리자 확인이 필요하다(개인 금액 설정 문제).
  final bool needsCheck;

  /// 낼 금액의 이름: 가등록금 / 잔금 / 전액.
  final String title;

  /// 지금 낼 금액. [done] 이거나 [needsCheck] 면 null.
  final int? amount;
  final List<String> notes;

  /// 이미 낸 금액 안내.
  final List<String> paidLines;
}

/// 가등록 이벤트에서 [today](Asia/Seoul 날짜) 기준 회원이 낼 금액과 이미 낸 금액.
EventPayNow payNowFor(Event event, EventPayment payment, DateTime today) {
  final r = payment.amountAt(event, today);
  final full = payment.amountFor(event);
  final preregPaid = payment.preregPaidAmount;
  final paidLines = <String>[
    if (preregPaid != null) '가등록금 ${_won(preregPaid)} 입금 확인됨',
  ];

  switch (payment.paymentState) {
    case EventPaymentState.fullPaid:
      final total = payment.paidAmount ?? r.expectedAmount;
      return EventPayNow(
        done: true,
        needsCheck: false,
        title: '완등록',
        paidLines: [
          ...paidLines,
          '납부 합계 ${_won(total)}',
        ],
      );
    case EventPaymentState.preregPaid:
      if (r.remaining <= 0) {
        return EventPayNow(
          done: false,
          needsCheck: true,
          title: '잔금',
          paidLines: paidLines,
        );
      }
      return EventPayNow(
        done: false,
        needsCheck: false,
        title: event.hasPrereg ? '잔금' : '남은 금액',
        amount: r.remaining,
        paidLines: paidLines,
        notes: [
          if (r.period == 'prereg')
            '가등록 기간 중 잔금 입금은 관리자가 확인한 뒤 반영됩니다.',
        ],
      );
    case EventPaymentState.none:
      if (r.expectedAmount <= 0) {
        return const EventPayNow(done: false, needsCheck: true, title: '금액');
      }
      if (r.period == 'prereg') {
        final discounted = full - event.preregDiscount!;
        return EventPayNow(
          done: false,
          needsCheck: false,
          title: '가등록금',
          amount: r.expectedAmount,
          notes: [
            '가등록과 잔금을 한 번에 내려면 ${_won(discounted)}을 입금하세요. 할인이 적용됩니다.',
            '가등록 종료일 다음 날부터는 전액 ${_won(full)}을 받습니다.',
          ],
        );
      }
      return EventPayNow(
        done: false,
        needsCheck: false,
        title: '전액',
        amount: r.expectedAmount,
        notes: const ['가등록 기간이 끝나 가등록 할인 없이 전액을 받습니다.'],
      );
  }
}

/// 가등록 종료일과 완등록 마감일 안내 문구.
List<String> preregDeadlineLines(Event event, DateTime today) {
  final end = event.preregEndDate;
  final due = event.dueDate;
  String d(DateTime date) {
    final left = _dateOnly(date).difference(_dateOnly(today)).inDays;
    final label = left > 0
        ? ' · D-$left'
        : left == 0
        ? ' · D-Day'
        : ' · 종료';
    return '${date.year}.${date.month.toString().padLeft(2, '0')}.${date.day.toString().padLeft(2, '0')}$label';
  }

  return [
    if (end != null) '가등록 종료 ${d(end)}',
    if (due != null) '완등록 마감 ${d(due)}',
  ];
}

String _won(int amount) => formatWon(amount);

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);
