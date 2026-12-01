import 'package:material_ui/material_ui.dart';

import '../../../../core/theme/app_theme.dart';
import '../../../../core/utils/formatters.dart';
import '../../../../core/widgets/app_widgets.dart';
import '../../../../core/widgets/skeleton.dart';
import '../../domain/event.dart';
import '../../domain/event_prereg.dart';

/// 납부 상태 배지: 미납(파랑, 해야 할 일) / 완납(회색) / 대상 아님(흐림).
/// 가등록 이벤트(또는 가등록 입금이 남은 행)는 [event] 를 주면 미등록 / 가등록 / 완등록으로 보여준다.
/// [payment] 가 null 이면 대상이 아니다.
class PaymentBadge extends StatelessWidget {
  const PaymentBadge({super.key, required this.payment, this.event});

  final EventPayment? payment;
  final Event? event;

  @override
  Widget build(BuildContext context) {
    final p = payment;
    if (p == null) return const AppBadge('대상 아님', tone: BadgeTone.muted);
    final status = event == null ? null : statusOf(event!, p);
    if (status != null && status.isPreregTerm) {
      return AppBadge(
        status.label,
        tone: status == EventStatus.unregistered
            ? BadgeTone.accent
            : BadgeTone.neutral,
      );
    }
    return p.isPaid
        ? const AppBadge('완납', tone: BadgeTone.neutral)
        : const AppBadge('미납', tone: BadgeTone.accent);
  }
}

/// 금액(크게) + 마감일(D-day).
class EventMetaLine extends StatelessWidget {
  const EventMetaLine({super.key, required this.event, this.payment});

  final Event event;

  /// 회원 화면: 본인 송금 행. 개인 금액이 있으면 그 금액을 보여준다.
  final EventPayment? payment;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final due = event.dueDate;
    final dDay = dDayLabel(event.daysLeft(DateTime.now()));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            AmountText(payment?.amountFor(event) ?? event.amount),
            if (payment?.hasCustomAmount ?? false)
              Text(
                '기본 ${formatWon(event.amount)}',
                style: TextStyle(
                  fontSize: 13,
                  color: c.textTertiary,
                  decoration: TextDecoration.lineThrough,
                  decorationColor: c.textTertiary,
                ),
              ),
          ],
        ),
        if (due != null) ...[
          const SizedBox(height: 2),
          Text(
            dDay == '마감'
                ? '${formatDate(due)} 마감'
                : '마감 ${formatDate(due)}${dDay == null ? '' : ' · $dDay'}',
            style: TextStyle(fontSize: 14, color: c.textSecondary),
          ),
        ],
        if (event.hasPrereg && payment == null) ...[
          const SizedBox(height: 6),
          EventPreregTerms(event: event),
        ],
      ],
    );
  }
}

/// 가등록 조건 요약: 가등록금, 할인, 가등록자 합계, 가등록 종료일.
class EventPreregTerms extends StatelessWidget {
  const EventPreregTerms({super.key, required this.event});

  final Event event;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final preview = previewPrereg(
      amount: event.amount,
      preregAmount: event.preregAmount,
      discount: event.preregDiscount,
    );
    final style = TextStyle(fontSize: 13, color: c.textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '가등록 ${formatWon(event.preregAmount!)} · 가등록 할인 ${formatWon(event.preregDiscount!)}',
          style: style,
        ),
        if (preview != null) Text(preview.preregLine, style: style),
        Text('가등록 종료 ${formatDate(event.preregEndDate!)}', style: style),
      ],
    );
  }
}

/// 송금률 막대 + 숫자.
class PaymentProgress extends StatelessWidget {
  const PaymentProgress({super.key, required this.summary});

  final EventSummary summary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              '완납 ${summary.paidCount}/${summary.targetCount}명',
              style: TextStyle(fontSize: 14, color: c.textSecondary),
            ),
            const Spacer(),
            Text(
              summary.rateLabel,
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ExcludeSemantics(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: summary.rate,
              minHeight: 6,
              backgroundColor: c.surfaceStrong,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '수금 ${formatWon(summary.collectedAmount)} / '
          '${formatWon(summary.expectedAmount)}',
          style: TextStyle(fontSize: 13, color: c.textSecondary),
        ),
        if (summary.hasPreregActivity) ...[
          const SizedBox(height: 4),
          Text(
            '가등록 ${summary.preregCount}명 · 잔금까지 완료 ${summary.balancePaidCount}명 · '
            '잔금 대기 ${summary.preregPendingCount}명',
            style: TextStyle(fontSize: 13, color: c.textSecondary),
          ),
        ],
      ],
    );
  }
}

/// [PaymentProgress] 의 로딩 플레이스홀더.
class PaymentProgressPlaceholder extends StatelessWidget {
  const PaymentProgressPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    return const SkeletonRegion(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              SkeletonText(width: 90, fontSize: 14, announce: false),
              Spacer(),
              SkeletonText(width: 44, fontSize: 17, announce: false),
            ],
          ),
          SizedBox(height: 8),
          SkeletonBox(height: 6, radius: 4, announce: false),
          SizedBox(height: 8),
          SkeletonText(maxWidth: 140, fontSize: 13, announce: false),
        ],
      ),
    );
  }
}

/// 관리자 이벤트 화면: 가등록 / 잔금 / 완납을 나눈 인원과 수금액. 행 목록에서 계산한 [summary] 를 받는다.
class PreregBreakdown extends StatelessWidget {
  const PreregBreakdown({super.key, required this.summary});

  final EventSummary summary;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = TextStyle(fontSize: 13, color: c.textSecondary);
    String won(int? v) => v == null ? '' : ' · ${formatWon(v)}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '가등록 입금 ${summary.preregCount}명${won(summary.preregCollected)}',
          style: style,
        ),
        Text(
          '잔금까지 완료 ${summary.balancePaidCount}명${won(summary.balanceCollected)} (잔금분)',
          style: style,
        ),
        Text(
          '할인 없이 완납 ${summary.fullPaidCount}명${won(summary.fullCollected)}',
          style: style,
        ),
        Text('가등록 후 잔금 대기 ${summary.preregPendingCount}명', style: style),
      ],
    );
  }
}

/// 관리자 행: 입금 상태 설명과 기록액 차이.
class PaymentStatusDetail extends StatelessWidget {
  const PaymentStatusDetail({
    super.key,
    required this.event,
    required this.payment,
  });

  final Event event;
  final EventPayment payment;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final p = payment;
    final r = p.amountAt(event, null);
    final diff = differenceOf(event, p);
    final line = switch (p.paymentState) {
      EventPaymentState.none => null,
      EventPaymentState.preregPaid =>
        '가등록 ${formatWon(p.preregPaidAmount ?? 0)} 입금'
            '${r.remaining > 0 ? ' · 잔금 ${formatWon(r.remaining)} 남음' : ''}',
      EventPaymentState.fullPaid =>
        '납부 ${formatWon(p.paidAmount ?? r.expectedAmount)}'
            '${isWholeTotal(p) ? ' (가등록+잔금 한 번에)' : ''}',
    };
    if (line == null && diff == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (line != null)
          Text(line, style: TextStyle(fontSize: 13, color: c.textSecondary)),
        if (diff != null)
          Text(
            diff.text,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.primary,
            ),
          ),
      ],
    );
  }
}

/// 회원 화면: 가등록 이벤트에서 지금 낼 금액, 이미 낸 금액, 날짜.
class MemberPayNow extends StatelessWidget {
  const MemberPayNow({
    super.key,
    required this.event,
    required this.payment,
    required this.today,
  });

  final Event event;
  final EventPayment payment;

  /// Asia/Seoul 기준 오늘.
  final DateTime today;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final now = payNowFor(event, payment, today);
    final small = TextStyle(fontSize: 13, color: c.textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (now.done)
          Text(
            '완등록이 끝났습니다. 더 내실 금액은 없습니다.',
            style: TextStyle(fontSize: 14, color: c.textSecondary),
          )
        else if (now.needsCheck)
          Text(
            '낼 금액을 정할 수 없습니다. 관리자에게 문의해 주세요.',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: c.textPrimary,
            ),
          )
        else ...[
          Text('지금 낼 금액 · ${now.title}', style: small),
          AmountText(now.amount!, highlight: true),
        ],
        for (final line in now.paidLines) Text(line, style: small),
        for (final note in now.notes) Text(note, style: small),
        const SizedBox(height: 4),
        for (final line in preregDeadlineLines(event, today))
          Text(line, style: small),
      ],
    );
  }
}
