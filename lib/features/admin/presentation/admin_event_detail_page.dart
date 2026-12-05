import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/router/routes.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/download/download.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/utils/josa.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/feedback.dart';
import '../../../core/widgets/responsive.dart';
import '../../../core/widgets/skeleton.dart';
import '../../../core/widgets/state_views.dart';
import '../../auth/domain/profile.dart';
import '../../campus/presentation/campus_providers.dart';
import '../../deposits/presentation/deposit_providers.dart';
import '../../../core/utils/korean_search.dart';
import '../../events/domain/event.dart';
import '../../events/domain/event_prereg.dart';
import '../../events/presentation/event_providers.dart';
import '../../events/presentation/widgets/event_widgets.dart';
import '../domain/csv_exports.dart';
import 'admin_events_page.dart';
import 'member_providers.dart';

/// 가등록 이벤트에서 unpaid = 미등록, prereg = 가등록, paid = 완등록.
enum _PaidFilter { all, unpaid, prereg, paid }

class AdminEventDetailPage extends ConsumerStatefulWidget {
  const AdminEventDetailPage({super.key, required this.eventId});

  final String eventId;

  @override
  ConsumerState<AdminEventDetailPage> createState() =>
      _AdminEventDetailPageState();
}

class _AdminEventDetailPageState extends ConsumerState<AdminEventDetailPage> {
  _PaidFilter _filter = _PaidFilter.all;
  EventPaymentSort _sort = EventPaymentSort.studentId;
  final _search = TextEditingController();
  final Set<String> _busy = {};
  String? _lastCampusId;

  String get _id => widget.eventId;

  @override
  void initState() {
    super.initState();
    _lastCampusId = ref.read(adminCampusIdProvider);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _refreshLists() {
    ref
      ..invalidate(eventsProvider)
      ..invalidate(myEventPaymentsProvider)
      ..invalidate(eventSummariesProvider)
      ..invalidate(eventProvider(_id))
      ..invalidate(eventPaymentsProvider(_id))
      ..invalidate(unpaidLinkTargetsProvider);
  }

  Future<void> _toggle(EventPayment p, bool isPaid) async {
    setState(() => _busy.add(p.id));
    try {
      await ref
          .read(eventPaymentsProvider(_id).notifier)
          .setPaid(p.id, isPaid: isPaid);
      ref
        ..invalidate(eventSummariesProvider)
        ..invalidate(myEventPaymentsProvider);
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
      // 다른 관리자가 먼저 바꿨을 수 있다. 화면 값을 믿지 않고 서버 값을 다시 받는다.
      _refreshLists();
    } finally {
      if (mounted) setState(() => _busy.remove(p.id));
    }
  }

  /// 가등록 이벤트의 확인 / 해제. 돈이 걸린 동작이므로 직전에 서버 값을 다시 받아
  /// 화면이 본 상태와 다르면 멈추고, 확인 문구는 새로 받은 값으로 만든다.
  Future<void> _runAction(EventPayment p, EventPayActionSpec action) async {
    if (_busy.contains(p.id)) return;
    setState(() => _busy.add(p.id));
    try {
      final repo = ref.read(eventRepositoryProvider);
      final (freshEvent, fresh) = await (
        repo.fetchEvent(_id),
        repo.fetchPayment(p.id),
      ).wait;
      if (!mounted) return;
      if (freshEvent == null || fresh == null) {
        showSnack(context, '대상을 찾을 수 없습니다.');
        _refreshLists();
        return;
      }
      if (fresh.paymentState != action.expectedState) {
        showSnack(context, '송금 상태가 바뀌었습니다. 다시 확인해 주세요.');
        _refreshLists();
        return;
      }
      final current = actionsFor(freshEvent, fresh)
          .where((a) => a.kind == action.kind)
          .firstOrNull;
      if (current == null || !current.enabled) {
        showSnack(context, current?.disabledReason ?? '지금은 할 수 없는 동작입니다.');
        _refreshLists();
        return;
      }
      final text = confirmTextFor(freshEvent, fresh, current);
      final ok = await showConfirmDialog(
        context,
        title: text.title,
        message: text.message,
        confirmLabel: current.label,
        destructive: current.isUndo,
      );
      if (!ok || !mounted) return;
      final notifier = ref.read(eventPaymentsProvider(_id).notifier);
      if (current.isUndo) {
        await notifier.undo(fresh.id, expectedState: current.expectedState);
      } else {
        await notifier.confirm(
          fresh.id,
          expectedState: current.expectedState,
          type: current.type!,
        );
      }
      ref
        ..invalidate(eventSummariesProvider)
        ..invalidate(myEventPaymentsProvider)
        ..invalidate(eventsProvider);
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
      _refreshLists();
    } finally {
      if (mounted) setState(() => _busy.remove(p.id));
    }
  }

  Future<void> _editAmount(Event event, EventPayment p) async {
    final result = await showDialog<_AmountResult>(
      context: context,
      builder: (_) => _AmountDialog(event: event, payment: p),
    );
    if (result == null || !mounted) return;
    setState(() => _busy.add(p.id));
    try {
      await ref
          .read(eventPaymentsProvider(_id).notifier)
          .setAmountOverride(p.id, result.amount);
      ref
        ..invalidate(eventSummariesProvider)
        ..invalidate(myEventPaymentsProvider);
      if (mounted) {
        showSnack(
          context,
          result.amount == null
              ? '기본 금액으로 되돌렸습니다.'
              : '${p.member?.name ?? '회원'}의 금액을 ${formatWon(result.amount!)}으로 바꿨습니다.',
        );
      }
    } catch (err) {
      if (mounted) showErrorSnack(context, err);
    } finally {
      if (mounted) setState(() => _busy.remove(p.id));
    }
  }

  Future<void> _removeTarget(EventPayment p) async {
    final ok = await showConfirmDialog(
      context,
      title: '대상에서 제외',
      message:
          '${withObject(p.member?.name ?? '이 회원')} 이 이벤트의 송금 대상에서 제외하시겠습니까?',
      confirmLabel: '제외',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await ref.read(eventRepositoryProvider).removeTarget(p.id);
      _refreshLists();
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    }
  }

  Future<void> _addTargets(List<EventPayment> current) async {
    final existing = current.map((p) => p.userId).toSet();
    final selected = await showDialog<Set<String>>(
      context: context,
      builder: (_) => _AddTargetsDialog(excluded: existing),
    );
    if (selected == null || selected.isEmpty || !mounted) return;
    try {
      await ref.read(eventRepositoryProvider).addTargets(_id, selected);
      _refreshLists();
      if (mounted) showSnack(context, '${selected.length}명을 대상에 추가했습니다.');
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    }
  }

  Future<void> _edit(Event event) async {
    final input = await showEventFormDialog(context, initial: event);
    if (input == null || !mounted) return;
    try {
      final repo = ref.read(eventRepositoryProvider);
      await (input.convertPaidAs == null
          ? repo.updateEvent(event.id, input)
          : repo.convertEventToPrereg(event.id, input));
      _refreshLists();
      if (mounted) showSnack(context, '이벤트를 수정했습니다.');
    } catch (e) {
      // 다른 관리자가 먼저 바꿨을 수 있으니 서버 값을 다시 받는다.
      _refreshLists();
      if (mounted) showErrorSnack(context, e);
    }
  }

  Future<void> _delete(Event event) async {
    final ok = await showConfirmDialog(
      context,
      title: '이벤트 삭제',
      message: '${withAnd('"${event.title}"')} 모든 송금 기록을 삭제합니다. 되돌릴 수 없습니다.',
      confirmLabel: '삭제',
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await ref.read(eventRepositoryProvider).deleteEvent(event.id);
      ref
        ..invalidate(eventsProvider)
        ..invalidate(myEventPaymentsProvider)
        ..invalidate(eventSummariesProvider)
        ..invalidate(unpaidLinkTargetsProvider);
      if (mounted) {
        showSnack(context, '이벤트를 삭제했습니다.');
        context.go(AppRoutes.adminEvents);
      }
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    }
  }

  Future<void> _copyUnpaid(List<EventPayment> payments) async {
    final unpaid = payments.where((p) => !p.isPaid).toList();
    final text = unpaid
        .map((p) => '${p.member?.name ?? '-'}(${p.member?.studentId ?? '-'})')
        .join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) showSnack(context, '미납자 ${unpaid.length}명을 복사했습니다.');
  }

  void _exportUnpaid(Event event, List<EventPayment> payments) {
    try {
      downloadTextFile(
        safeFileName('미납자_${event.title}_${todayStamp()}.csv'),
        encodeCsv(unpaidCsvRows(event, payments)),
      );
    } catch (e) {
      showErrorSnack(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(adminCampusIdProvider, (_, next) {
      if (next == null) return;
      final prev = _lastCampusId;
      _lastCampusId = next;
      if (prev != null && prev != next) {
        final router = GoRouter.maybeOf(context);
        if (router != null &&
            router.routerDelegate.currentConfiguration.uri.path ==
                AppRoutes.adminEventDetail(_id)) {
          router.go(AppRoutes.adminEvents);
        }
      }
    });

    final activeCampusId = ref.watch(adminCampusIdProvider);
    final campusFallback = missingCampusFallback(ref, activeCampusId);
    if (campusFallback != null) return campusFallback;

    final event = ref.watch(eventProvider(_id));
    final payments = ref.watch(eventPaymentsProvider(_id));
    final refreshing =
        event.isBackgroundRefreshing || payments.isBackgroundRefreshing;

    if (event.hasError && !event.isLoading) {
      return RefreshOverlay(
        refreshing: refreshing,
        child: ErrorView(error: event.error!, onRetry: _refreshLists),
      );
    }

    final eventReady = activeCampusId != null && event.hasUsableValue;
    final e = eventReady ? event.requireValue : null;
    if (eventReady && e == null) {
      return RefreshOverlay(
        refreshing: refreshing,
        child: const EmptyView(message: '이벤트를 찾을 수 없습니다.'),
      );
    }

    final paymentsError = payments.hasError && !payments.isLoading;
    final paymentsReady = activeCampusId != null && payments.hasUsableValue;
    final all = paymentsReady ? payments.requireValue : const <EventPayment>[];
    final summary = (e != null && paymentsReady)
        ? EventSummary.fromPayments(all, e)
        : null;
    final q = _search.text.trim().toLowerCase();
    final preregEvent = e?.hasPrereg ?? false;
    final filtered = all.where((p) {
      if (preregEvent) {
        final wanted = switch (_filter) {
          _PaidFilter.all => null,
          _PaidFilter.unpaid => EventPaymentState.none,
          _PaidFilter.prereg => EventPaymentState.preregPaid,
          _PaidFilter.paid => EventPaymentState.fullPaid,
        };
        if (wanted != null && p.paymentState != wanted) return false;
      } else {
        if (_filter == _PaidFilter.paid && !p.isPaid) return false;
        if (_filter == _PaidFilter.unpaid && p.isPaid) return false;
      }
      if (q.isEmpty) return true;
      final m = p.member;
      return m != null &&
          (matchesKoreanQuery(m.name, q) ||
              m.studentId.toLowerCase().contains(q));
    });
    final visible = sortEventPayments(filtered, _sort);
    // 돈 동작은 이벤트와 송금 목록이 모두 온전히 있고 다시 받는 중이 아닐 때만 연다.
    final actionsEnabled =
        e != null &&
        payments.hasUsableValue &&
        !payments.isLoading &&
        !payments.isRefreshing &&
        !event.isRefreshing;
    int countState(EventPaymentState st) =>
        all.where((p) => p.paymentState == st).length;

    final theme = Theme.of(context);
    return RefreshOverlay(
      refreshing: refreshing,
      child: ScrollPageBody(
        maxWidth: 900,
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: e == null
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            const Expanded(
                              child: SkeletonText(maxWidth: 200, fontSize: 22),
                            ),
                            IconButton(
                              tooltip: '수정',
                              onPressed: null,
                              icon: const Icon(Icons.edit_outlined),
                            ),
                            IconButton(
                              tooltip: '삭제',
                              onPressed: null,
                              icon: const Icon(Icons.delete_outline),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const SkeletonRegion(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              SkeletonText(
                                maxWidth: 96,
                                fontSize: 22,
                                announce: false,
                              ),
                              SizedBox(height: 4),
                              SkeletonText(
                                maxWidth: 150,
                                fontSize: 14,
                                announce: false,
                              ),
                              SizedBox(height: 4),
                              SkeletonText(
                                maxWidth: 130,
                                fontSize: 12,
                                announce: false,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                        const PaymentProgressPlaceholder(),
                        const SizedBox(height: 12),
                        const LabeledValue(
                          label: '미수금',
                          value: SkeletonText(maxWidth: 100, fontSize: 22),
                        ),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                e.title,
                                style: theme.textTheme.titleLarge?.copyWith(
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            IconButton(
                              tooltip: '수정',
                              onPressed: () => _edit(e),
                              icon: const Icon(Icons.edit_outlined),
                            ),
                            IconButton(
                              tooltip: '삭제',
                              onPressed: () => _delete(e),
                              icon: const Icon(Icons.delete_outline),
                            ),
                          ],
                        ),
                        EventMetaLine(event: e),
                        const SizedBox(height: 4),
                        Text(
                          e.depositName.isEmpty
                              ? '입금자명: 회원 이름'
                              : '입금자명 형식: ${e.depositName}',
                          style: theme.textTheme.bodySmall,
                        ),
                        if (e.autoEnrollNewMembers) ...[
                          const SizedBox(height: 8),
                          const Align(
                            alignment: Alignment.centerLeft,
                            child: AppBadge('신규 가입자 자동 추가'),
                          ),
                        ],
                        if (e.description.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Text(e.description),
                        ],
                        const SizedBox(height: 16),
                        if (summary != null) ...[
                          PaymentProgress(summary: summary),
                          if (e.hasPrereg || summary.hasPreregActivity) ...[
                            const SizedBox(height: 8),
                            PreregBreakdown(summary: summary),
                          ],
                          const SizedBox(height: 12),
                          LabeledValue(
                            label: '미납 ${summary.unpaidCount}명 · 미수금',
                            value: AmountText(
                              summary.outstandingAmount,
                              highlight: summary.unpaidCount > 0,
                            ),
                          ),
                        ] else if (paymentsError) ...[
                          Text(
                            '송금 현황을 불러오지 못했습니다.',
                            style: TextStyle(
                              fontSize: 13,
                              color: context.colors.error,
                            ),
                          ),
                          const SizedBox(height: 12),
                          const LabeledValue(
                            label: '미수금',
                            value: FigureText('-'),
                          ),
                        ] else ...[
                          const PaymentProgressPlaceholder(),
                          const SizedBox(height: 12),
                          const LabeledValue(
                            label: '미수금',
                            value: SkeletonText(maxWidth: 100, fontSize: 22),
                          ),
                        ],
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final (f, label) in [
                (
                  _PaidFilter.all,
                  summary == null ? '전체' : '전체 ${summary.targetCount}',
                ),
                if (preregEvent) ...[
                  (
                    _PaidFilter.unpaid,
                    summary == null
                        ? '미등록'
                        : '미등록 ${countState(EventPaymentState.none)}',
                  ),
                  (
                    _PaidFilter.prereg,
                    summary == null
                        ? '가등록'
                        : '가등록 ${countState(EventPaymentState.preregPaid)}',
                  ),
                  (
                    _PaidFilter.paid,
                    summary == null
                        ? '완등록'
                        : '완등록 ${countState(EventPaymentState.fullPaid)}',
                  ),
                ] else ...[
                  (
                    _PaidFilter.unpaid,
                    summary == null ? '미납' : '미납 ${summary.unpaidCount}',
                  ),
                  (
                    _PaidFilter.paid,
                    summary == null ? '완납' : '완납 ${summary.paidCount}',
                  ),
                ],
              ])
                ChoiceChip(
                  label: Text(label),
                  selected: _filter == f,
                  onSelected: (_) => setState(() => _filter = f),
                ),
              SizedBox(
                width: 220,
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    labelText: '학번 / 이름 검색',
                    prefixIcon: Icon(Icons.search),
                  ),
                ),
              ),
              SizedBox(
                width: 140,
                child: DropdownButtonFormField<EventPaymentSort>(
                  initialValue: _sort,
                  decoration: const InputDecoration(labelText: '정렬'),
                  items: [
                    for (final s in EventPaymentSort.values)
                      DropdownMenuItem(value: s, child: Text(s.label)),
                  ],
                  onChanged: (s) {
                    if (s != null) setState(() => _sort = s);
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: e == null || !paymentsReady
                    ? null
                    : () => _addTargets(all),
                icon: const Icon(Icons.person_add_alt),
                label: const Text('대상 추가'),
              ),
              OutlinedButton.icon(
                onPressed: summary == null || summary.unpaidCount == 0
                    ? null
                    : () => _copyUnpaid(all),
                icon: const Icon(Icons.copy),
                label: const Text('미납자 복사'),
              ),
              OutlinedButton.icon(
                onPressed:
                    e == null || summary == null || summary.unpaidCount == 0
                    ? null
                    : () => _exportUnpaid(e, all),
                icon: const Icon(Icons.download),
                label: const Text('미납자 CSV'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (payments.hasError && !payments.isLoading)
            ErrorView(
              error: payments.error!,
              onRetry: () => ref.invalidate(eventPaymentsProvider(_id)),
            )
          else if (e == null || !paymentsReady)
            const SkeletonList.tiles(count: 4, hasTrailing: true)
          else if (all.isEmpty)
            EmptyView(
              icon: Icons.group_add_outlined,
              message: '송금 대상이 없습니다.',
              action: FilledButton.icon(
                onPressed: () => _addTargets(all),
                icon: const Icon(Icons.person_add_alt),
                label: const Text('대상 추가'),
              ),
            )
          else if (visible.isEmpty)
            const EmptyView(message: '해당하는 회원이 없습니다.')
          else
            Card(
              clipBehavior: Clip.antiAlias,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compact = constraints.maxWidth < 600;
                  return Column(
                    children: [
                      for (final (i, p) in visible.indexed) ...[
                        if (i > 0) const Divider(height: 1),
                        _PaymentTargetRow(
                          event: e,
                          payment: p,
                          compact: compact,
                          busy: _busy.contains(p.id),
                          actionsEnabled: actionsEnabled,
                          onToggle: (v) => _toggle(p, v),
                          onAction: (a) => _runAction(p, a),
                          onEditAmount: () => _editAmount(e, p),
                          onRemove: () => _removeTarget(p),
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _PaymentTargetRow extends StatelessWidget {
  const _PaymentTargetRow({
    required this.event,
    required this.payment,
    required this.compact,
    required this.busy,
    required this.actionsEnabled,
    required this.onToggle,
    required this.onAction,
    required this.onEditAmount,
    required this.onRemove,
  });

  final Event event;
  final EventPayment payment;
  final bool compact;
  final bool busy;

  /// 이벤트와 송금 목록이 온전히 불러와져 있고 다시 받는 중이 아니다.
  final bool actionsEnabled;
  final ValueChanged<bool> onToggle;
  final ValueChanged<EventPayActionSpec> onAction;
  final VoidCallback onEditAmount;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final p = payment;
    final e = event;
    final name = p.member?.name ?? '-';
    final preregTerms = usesPreregTerms(e, p);
    final amountText = preregTerms
        ? '전액 ${formatWon(p.amountFor(e))}'
        : formatWon(p.amountFor(e));
    final subtitle = Text.rich(
      TextSpan(
        children: [
          TextSpan(text: '${p.member?.studentId ?? '-'} · '),
          TextSpan(
            text: p.hasCustomAmount ? '$amountText (조정됨)' : amountText,
            style: p.hasCustomAmount
                ? TextStyle(
                    color: context.colors.textPrimary,
                    fontWeight: FontWeight.w700,
                  )
                : null,
          ),
          if (e.depositName.isNotEmpty && p.member != null)
            TextSpan(
              text:
                  ' · 입금자명 ${e.depositNameFor(name: p.member!.name, studentId: p.member!.studentId)}',
            ),
          if (p.paidAt != null)
            TextSpan(text: ' · 확인 ${formatDateTime(p.paidAt!)}'),
          if (p.isAutoConfirmed) const TextSpan(text: ' · 자동 확인'),
        ],
      ),
      style: compact || preregTerms
          ? theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            )
          : null,
    );
    final moreMenu = PopupMenuButton<String>(
      tooltip: '더보기',
      enabled: !busy && actionsEnabled,
      onSelected: (v) => v == 'amount' ? onEditAmount() : onRemove(),
      itemBuilder: (_) => const [
        PopupMenuItem(value: 'amount', child: Text('금액 변경')),
        PopupMenuItem(value: 'remove', child: Text('대상에서 제외')),
      ],
    );

    if (preregTerms) {
      final actions = actionsFor(e, p);
      final blocked = actions
          .map((a) => a.disabledReason)
          .whereType<String>()
          .toSet();
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(name, style: theme.textTheme.bodyLarge)),
                PaymentBadge(payment: p, event: e),
                moreMenu,
              ],
            ),
            const SizedBox(height: 2),
            subtitle,
            const SizedBox(height: 4),
            PaymentStatusDetail(event: e, payment: p),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final a in actions)
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: a.isUndo
                        ? OutlinedButton(
                            onPressed: busy || !actionsEnabled || !a.enabled
                                ? null
                                : () => onAction(a),
                            child: Text(a.label),
                          )
                        : FilledButton.tonal(
                            onPressed: busy || !actionsEnabled || !a.enabled
                                ? null
                                : () => onAction(a),
                            child: Text(a.label),
                          ),
                  ),
              ],
            ),
            for (final reason in blocked)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  reason,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final paidSwitch = MergeSemantics(
      child: Semantics(
        label: '$name 납부 완료',
        child: Switch(
          value: p.isPaid,
          onChanged: busy || !actionsEnabled ? null : onToggle,
        ),
      ),
    );

    if (compact) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(name, style: theme.textTheme.bodyLarge),
            const SizedBox(height: 2),
            subtitle,
            const SizedBox(height: 6),
            Row(
              children: [
                PaymentBadge(payment: p),
                const Spacer(),
                paidSwitch,
                moreMenu,
              ],
            ),
          ],
        ),
      );
    }

    return ListTile(
      title: Text(name),
      subtitle: subtitle,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PaymentBadge(payment: p),
          const SizedBox(width: 4),
          paidSwitch,
          moreMenu,
        ],
      ),
    );
  }
}

/// 송금 대상에 추가할 회원 선택.
class _AddTargetsDialog extends ConsumerStatefulWidget {
  const _AddTargetsDialog({required this.excluded});

  final Set<String> excluded;

  @override
  ConsumerState<_AddTargetsDialog> createState() => _AddTargetsDialogState();
}

class _AddTargetsDialogState extends ConsumerState<_AddTargetsDialog> {
  final Set<String> _selected = {};
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final members = ref.watch(membersProvider);
    final availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    return AlertDialog(
      title: const Text('송금 대상 추가'),
      content: SizedBox(
        width: 420,
        height: (availableHeight * 0.55).clamp(160.0, 420.0),
        child: AsyncValueView<List<Profile>>(
          value: members,
          loading: const SkeletonList.tiles(
            count: 4,
            hasLeading: true,
          ),
          onRetry: () => ref.invalidate(membersProvider),
          data: (list) {
            final q = _query.trim().toLowerCase();
            final candidates = list
                .where(
                  (m) =>
                      m.isApproved &&
                      !m.isDeactivated &&
                      !widget.excluded.contains(m.id),
                )
                .where(
                  (m) =>
                      q.isEmpty ||
                      matchesKoreanQuery(m.name, q) ||
                      m.studentId.toLowerCase().contains(q),
                )
                .toList();
            final ids = candidates.map((m) => m.id).toSet();
            final selectedCount = ids.where(_selected.contains).length;
            final allSelected = ids.isNotEmpty && selectedCount == ids.length;
            return Column(
              children: [
                TextField(
                  decoration: const InputDecoration(
                    labelText: '학번 / 이름 검색',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
                const SizedBox(height: 8),
                if (candidates.isNotEmpty) ...[
                  CheckboxListTile(
                    tristate: true,
                    value: allSelected
                        ? true
                        : (selectedCount == 0 ? false : null),
                    onChanged: (_) => setState(
                      () => allSelected
                          ? _selected.removeAll(ids)
                          : _selected.addAll(ids),
                    ),
                    title: Text(
                      q.isEmpty
                          ? '회원 전체 선택 (${ids.length}명)'
                          : '검색 결과 전체 선택 (${ids.length}명)',
                    ),
                  ),
                  const Divider(height: 1),
                ],
                Expanded(
                  child: candidates.isEmpty
                      ? const EmptyView(message: '추가할 수 있는 회원이 없습니다.')
                      : ListView(
                          children: [
                            for (final m in candidates)
                              CheckboxListTile(
                                value: _selected.contains(m.id),
                                onChanged: (v) => setState(
                                  () => v == true
                                      ? _selected.add(m.id)
                                      : _selected.remove(m.id),
                                ),
                                title: Text(m.name),
                                subtitle: Text(
                                  '${m.studentId} · ${m.role.label}',
                                ),
                              ),
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, _selected),
          child: Text('${_selected.length}명 추가'),
        ),
      ],
    );
  }
}

/// 금액 변경 결과. [amount] 가 null 이면 기본 금액으로 되돌린다.
class _AmountResult {
  const _AmountResult(this.amount);

  final int? amount;
}

class _AmountDialog extends StatefulWidget {
  const _AmountDialog({required this.event, required this.payment});

  final Event event;
  final EventPayment payment;

  @override
  State<_AmountDialog> createState() => _AmountDialogState();
}

class _AmountDialogState extends State<_AmountDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _amount = TextEditingController(
    text: widget.payment.amountFor(widget.event).toString(),
  );

  @override
  void dispose() {
    _amount.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    final value = int.parse(_amount.text);
    // 기본 금액과 같으면 조정하지 않은 것으로 저장한다.
    Navigator.pop(
      context,
      _AmountResult(value == widget.event.amount ? null : value),
    );
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.payment.member;
    final availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    return AlertDialog(
      title: const Text('금액 변경'),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 360,
          maxHeight: (availableHeight * 0.7).clamp(140.0, 400.0),
        ),
        child: SizedBox(
          width: 360,
          child: Form(
            key: _formKey,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '${m?.name ?? '-'}(${m?.studentId ?? '-'}) · '
                    '기본 금액 ${formatWon(widget.event.amount)}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _amount,
                    decoration: const InputDecoration(
                      labelText: '금액',
                      suffixText: '원',
                    ),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    validator: (v) {
                      final n = int.tryParse(v ?? '');
                      if (n == null) return '금액을 입력해 주세요.';
                      if (n > 100000000) return '금액이 너무 큽니다.';
                      return null;
                    },
                    onFieldSubmitted: (_) => _submit(),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      actions: [
        if (widget.payment.hasCustomAmount)
          TextButton(
            onPressed: () => Navigator.pop(context, const _AmountResult(null)),
            child: const Text('기본 금액으로'),
          ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(onPressed: _submit, child: const Text('저장')),
      ],
    );
  }
}
