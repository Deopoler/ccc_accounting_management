import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/utils/korean_search.dart';
import '../../../core/widgets/app_widgets.dart';
import '../../../core/widgets/feedback.dart';
import '../../../core/widgets/responsive.dart';
import '../../../core/widgets/skeleton.dart';
import '../../../core/widgets/state_views.dart';
import '../../admin/presentation/admin_order_providers.dart';
import '../../campus/presentation/campus_providers.dart';
import '../../events/domain/event.dart';
import '../../events/domain/event_prereg.dart';
import '../../events/presentation/event_providers.dart';
import '../domain/bank_deposit.dart';
import 'deposit_providers.dart';
import 'deposit_settings_card.dart';

class AdminDepositsPage extends ConsumerStatefulWidget {
  const AdminDepositsPage({super.key});

  @override
  ConsumerState<AdminDepositsPage> createState() => _AdminDepositsPageState();
}

class _AdminDepositsPageState extends ConsumerState<AdminDepositsPage> {
  DepositFilter _filter = DepositFilter.needsReview;
  final _search = TextEditingController();
  final Set<String> _busy = {};
  bool _bulkReparsing = false;
  List<BankDeposit> _extraItems = [];
  bool _loadingMore = false;
  bool _reachedEnd = false;
  int _loadGeneration = 0;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _resetPaging() {
    _extraItems = [];
    _reachedEnd = false;
    _loadingMore = false;
    _loadGeneration++;
  }

  void _selectFilter(DepositFilter next) {
    if (_filter == next) return;
    setState(() {
      _filter = next;
      _resetPaging();
    });
  }

  void _refreshAll() {
    setState(_resetPaging);
    ref
      ..invalidate(bankDepositsProvider)
      ..invalidate(depositCountsProvider)
      ..invalidate(unpaidLinkTargetsProvider)
      ..invalidate(adminOrdersProvider)
      ..invalidate(eventPaymentsProvider)
      ..invalidate(eventSummariesProvider)
      ..invalidate(myEventPaymentsProvider);
  }

  Future<void> _loadMore(List<BankDeposit> loaded) async {
    if (_loadingMore || _reachedEnd) return;
    final filter = _filter;
    final generation = _loadGeneration;
    setState(() => _loadingMore = true);
    try {
      final campusId = await ref.requireAdminCampusId();
      final next = await ref
          .read(depositRepositoryProvider)
          .fetchDeposits(
            campusId,
            filter: filter,
            limit: depositPageSize,
            offset: loaded.length,
          );
      if (!mounted || generation != _loadGeneration || _filter != filter) {
        return;
      }
      final seen = {for (final d in loaded) d.id};
      final added = next.where((d) => seen.add(d.id)).toList();
      setState(() {
        _extraItems = [..._extraItems, ...added];
        if (next.length < depositPageSize || added.isEmpty) {
          _reachedEnd = true;
        }
      });
    } catch (e) {
      if (mounted && generation == _loadGeneration) showErrorSnack(context, e);
    } finally {
      if (mounted && generation == _loadGeneration) {
        setState(() => _loadingMore = false);
      }
    }
  }

  Future<void> _runFor(
    String depositId,
    Future<void> Function() action, {
    String? successMessage,
  }) async {
    if (_bulkReparsing || _busy.contains(depositId)) return;
    setState(() => _busy.add(depositId));
    try {
      await action();
      _refreshAll();
      if (mounted && successMessage != null) {
        showSnack(context, successMessage);
      }
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    } finally {
      if (mounted) setState(() => _busy.remove(depositId));
    }
  }

  Future<void> _undo(BankDeposit deposit) async {
    final who = deposit.depositorName ?? '이 입금';
    final amountText = deposit.amount == null
        ? ''
        : ' (${formatWon(deposit.amount!)})';
    final ok = await showConfirmDialog(
      context,
      title: '입금 확인 취소',
      message:
          '$who$amountText의 입금 확인을 취소할까요?\n'
          '연결된 대상이 미납으로 돌아갑니다.',
      confirmLabel: '확인 취소',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await _runFor(
      deposit.id,
      () => ref.read(depositRepositoryProvider).undoDeposit(deposit.id),
      successMessage: '입금 확인을 취소했습니다.',
    );
  }

  Future<void> _clearDuplicate(BankDeposit deposit) async {
    final who = deposit.depositorName ?? '이 입금';
    final amountText = deposit.amount == null
        ? ''
        : ' (${formatWon(deposit.amount!)})';
    final ok = await showConfirmDialog(
      context,
      title: '중복 아님 확인',
      message:
          '$who$amountText 입금을 중복이 아닌 별도 입금으로 표시할까요?',
      confirmLabel: '중복 아님',
    );
    if (!ok || !mounted) return;
    await _runFor(
      deposit.id,
      () => ref
          .read(depositRepositoryProvider)
          .clearPossibleDuplicate(deposit.id),
      successMessage: '중복 의심 표시를 해제했습니다.',
    );
  }

  Future<void> _ignore(BankDeposit deposit, {required bool ignore}) async {
    await _runFor(
      deposit.id,
      () => ref
          .read(depositRepositoryProvider)
          .ignoreDeposit(deposit.id, ignore: ignore),
      successMessage: ignore ? '입금을 무시 처리했습니다.' : '무시를 해제했습니다.',
    );
  }

  Future<void> _rematch(BankDeposit deposit) async {
    if (_bulkReparsing || _busy.contains(deposit.id)) return;
    setState(() => _busy.add(deposit.id));
    try {
      final status = await ref
          .read(depositRepositoryProvider)
          .rematchDeposit(deposit.id);
      _refreshAll();
      if (!mounted) return;
      final message = switch (status) {
        DepositStatus.autoMatched => '자동 확인되었습니다.',
        DepositStatus.ambiguous => '일치하는 후보가 여러 건입니다. 직접 연결해 주세요.',
        _ => '일치하는 미납 대상을 찾지 못했습니다.',
      };
      showSnack(context, message);
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    } finally {
      if (mounted) setState(() => _busy.remove(deposit.id));
    }
  }

  Future<void> _reparseOne(BankDeposit deposit) async {
    if (_bulkReparsing || _busy.contains(deposit.id)) return;
    setState(() => _busy.add(deposit.id));
    try {
      final results = await ref
          .read(depositRepositoryProvider)
          .reparse(depositId: deposit.id);
      _refreshAll();
      if (!mounted) return;
      final next = results.isEmpty ? null : results.first.status;
      final message = switch (next) {
        DepositStatus.autoMatched => '다시 해석해 자동 확인했습니다.',
        DepositStatus.unmatched ||
        DepositStatus.ambiguous => '해석에 성공했습니다.',
        DepositStatus.ignored => '입금 알림이 아니어서 무시 처리했습니다.',
        _ => '여전히 해석하지 못했습니다.',
      };
      showSnack(context, message);
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    } finally {
      if (mounted) setState(() => _busy.remove(deposit.id));
    }
  }

  Future<void> _reparseAllUnparsed() async {
    if (_bulkReparsing || _busy.isNotEmpty) return;
    setState(() => _bulkReparsing = true);
    try {
      final campusId = await ref.requireAdminCampusId();
      final results = await ref
          .read(depositRepositoryProvider)
          .reparse(campusId: campusId);
      _refreshAll();
      if (!mounted) return;
      final matched = results
          .where((r) => r.status == DepositStatus.autoMatched)
          .length;
      final stillFailed = results
          .where((r) => r.status == DepositStatus.unparsed)
          .length;
      showSnack(
        context,
        '${results.length}건 재실행: 자동 확인 $matched건, 해석 실패 $stillFailed건',
      );
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    } finally {
      if (mounted) setState(() => _bulkReparsing = false);
    }
  }

  Future<void> _openLinkDialog(BankDeposit deposit) async {
    ref.invalidate(unpaidLinkTargetsProvider);
    final result = await showDialog<_LinkSelection>(
      context: context,
      builder: (_) => _LinkDepositDialog(deposit: deposit),
    );
    if (result == null || !mounted) return;
    var mismatch =
        deposit.amount != null && result.targetAmount != deposit.amount;
    if (result is _EventLinkSelection &&
        result.quotable &&
        deposit.amount != null) {
      // 연결 직전에 서버가 정한 유형과 기대 금액을 다시 받는다. 목록 값은 오래됐을 수 있다.
      final EventAmountResult quote;
      try {
        quote = await ref
            .read(depositRepositoryProvider)
            .fetchEventLinkQuote(
              eventId: result.eventId,
              eventPaymentId: result.eventPaymentId,
              depositedAt: deposit.depositedAt,
              depositAmount: deposit.amount!,
            );
      } catch (e) {
        if (mounted) showErrorSnack(context, e);
        return;
      }
      if (!mounted) return;
      mismatch = quote.expectedAmount != deposit.amount;
      final type = payTypeLabel(quote.payableType);
      if (mismatch) {
        final ok = await showConfirmDialog(
          context,
          title: '금액 불일치 확인',
          message:
              '입금 금액(${formatWon(deposit.amount!)})이 $type 기대 금액(${formatWon(quote.expectedAmount)})과 다릅니다.\n'
              '입금액 ${formatWon(deposit.amount!)}을 $type으로 기록합니다. 그래도 연결할까요?',
          confirmLabel: '금액 달라도 연결',
        );
        if (!ok || !mounted) return;
      } else if (quote.payableType != 'full') {
        final ok = await showConfirmDialog(
          context,
          title: '입금 연결 확인',
          message: '$type ${formatWon(deposit.amount!)}으로 기록합니다.',
          confirmLabel: '연결',
        );
        if (!ok || !mounted) return;
      }
    } else if (mismatch) {
      final ok = await showConfirmDialog(
        context,
        title: '금액 불일치 확인',
        message:
            '입금 금액(${formatWon(deposit.amount!)})과 선택한 대상 합계(${formatWon(result.targetAmount)})가 다릅니다.\n'
            '그래도 연결할까요?',
        confirmLabel: '금액 달라도 연결',
      );
      if (!ok || !mounted) return;
    }
    await _runFor(
      deposit.id,
      () => switch (result) {
        _EventLinkSelection(:final eventPaymentId) =>
          ref
              .read(depositRepositoryProvider)
              .linkToEvent(
                deposit.id,
                eventPaymentId,
                allowAmountMismatch: mismatch,
              ),
        _OrdersLinkSelection(:final orderIds) =>
          ref
              .read(depositRepositoryProvider)
              .linkToOrders(
                deposit.id,
                orderIds,
                allowAmountMismatch: mismatch,
              ),
      },
      successMessage: '입금 대상을 연결했습니다.',
    );
  }

  Future<void> _openDepositSettingsDialog() {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('자동 입금 설정'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: const SingleChildScrollView(child: DepositSettingsCard()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('닫기'),
          ),
        ],
      ),
    );
  }

  bool _matchesSearch(BankDeposit d, String query) {
    final q = query.trim();
    if (q.isEmpty) return true;
    final amountStr = d.amount == null
        ? ''
        : '${d.amount} ${formatWon(d.amount!)}';
    final haystack = [
      d.depositorName ?? '',
      amountStr,
      d.rawTitle ?? '',
      d.rawText ?? '',
      d.reasonLabel,
    ].join(' ');
    return matchesKoreanQuery(haystack, q);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    ref.listen<String?>(adminCampusIdProvider, (prev, next) {
      if (prev != next) {
        setState(_resetPaging);
      }
    });
    ref.listen<AsyncValue<List<BankDeposit>>>(bankDepositsProvider(_filter), (
      prev,
      next,
    ) {
      if (next.isLoading && prev?.isLoading != true) {
        _loadGeneration++;
        if (_loadingMore) setState(() => _loadingMore = false);
      } else if (!next.isLoading &&
          next.hasValue &&
          (prev == null ||
              prev.isLoading ||
              !identical(prev.value, next.value))) {
        if (_extraItems.isNotEmpty || _reachedEnd || _loadingMore) {
          setState(_resetPaging);
        }
      }
    });

    final activeCampusId = ref.watch(adminCampusIdProvider);
    final campusFallback = missingCampusFallback(ref, activeCampusId);
    if (campusFallback != null) return campusFallback;

    final depositsAsync = ref.watch(bankDepositsProvider(_filter));
    final countsAsync = ref.watch(depositCountsProvider);
    final depositsReady =
        activeCampusId != null && depositsAsync.hasUsableValue;
    final countsReady = activeCampusId != null && countsAsync.hasUsableValue;
    final countsError = countsAsync.hasError && !countsAsync.isLoading;
    final counts = countsReady ? countsAsync.requireValue : null;
    final refreshing =
        (activeCampusId != null && depositsAsync.isBackgroundRefreshing) ||
        (countsReady && countsAsync.isRefreshing);
    final unparsedWithRawCount = counts?.unparsedWithRaw ?? 0;

    final Widget listSection;
    if (depositsAsync.hasError && !depositsAsync.isLoading) {
      listSection = ErrorView(
        error: depositsAsync.error!,
        onRetry: _refreshAll,
      );
    } else if (!depositsReady) {
      listSection = SkeletonList.cards(
        count: 3,
        spacing: 10,
        itemBuilder: (_, _) => const _DepositCardPlaceholder(),
      );
    } else {
      final firstPage = depositsAsync.requireValue;
      final seen = {for (final d in firstPage) d.id};
      final loaded = [
        ...firstPage,
        for (final d in _extraItems)
          if (seen.add(d.id)) d,
      ];
      if (loaded.isEmpty && counts == null && !countsError) {
        listSection = SkeletonList.cards(
          count: 2,
          spacing: 10,
          itemBuilder: (_, _) => const _DepositCardPlaceholder(),
        );
      } else {
        final totalInFilter = counts?.countFor(_filter);
        final hasMore =
            !_reachedEnd &&
            firstPage.length >= depositPageSize &&
            (totalInFilter == null || loaded.length < totalInFilter);
        final visible = loaded
            .where((d) => _matchesSearch(d, _search.text))
            .toList();
        final isEmptyCampus =
            counts != null && counts.all == 0 && loaded.isEmpty;

        listSection = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isEmptyCampus)
              EmptyView(
                icon: Icons.account_balance_wallet_outlined,
                message: '수집된 입금 내역이 없습니다.',
                action: OutlinedButton(
                  onPressed: _openDepositSettingsDialog,
                  child: const Text('자동 입금 설정'),
                ),
              )
            else if (visible.isEmpty)
              EmptyView(
                icon: Icons.check_circle_outline,
                message:
                    _filter == DepositFilter.needsReview &&
                        _search.text.trim().isEmpty
                    ? '확인이 필요한 입금이 없습니다.'
                    : hasMore
                    ? '불러온 ${loaded.length}건 중 조건에 맞는 입금 내역이 없습니다.'
                    : '조건에 맞는 입금 내역이 없습니다.',
              )
            else
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SectionTitle(
                    _search.text.trim().isEmpty &&
                            totalInFilter != null &&
                            totalInFilter > loaded.length
                        ? '입금 ${visible.length} / $totalInFilter건'
                        : '입금 ${visible.length}건',
                  ),
                  for (final d in visible) ...[
                    _DepositCard(
                      deposit: d,
                      busy: _bulkReparsing || _busy.contains(d.id),
                      onLink: () => _openLinkDialog(d),
                      onUndo: () => _undo(d),
                      onClearDuplicate: () => _clearDuplicate(d),
                      onIgnore: () => _ignore(d, ignore: true),
                      onUnignore: () => _ignore(d, ignore: false),
                      onRematch: () => _rematch(d),
                      onReparse: () => _reparseOne(d),
                    ),
                    const SizedBox(height: 10),
                  ],
                ],
              ),
            if (hasMore) ...[
              const SizedBox(height: 4),
              Center(
                child: OutlinedButton(
                  onPressed: _loadingMore ? null : () => _loadMore(loaded),
                  child: Text(
                    _loadingMore
                        ? '불러오는 중...'
                        : totalInFilter != null
                        ? '더 보기 (${loaded.length} / $totalInFilter)'
                        : '더 보기',
                  ),
                ),
              ),
            ],
          ],
        );
      }
    }

    return RefreshOverlay(
      refreshing: refreshing,
      child: ListView(
        children: [
          PageBody(
            maxWidth: 960,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (countsAsync.hasError && !countsAsync.isLoading) ...[
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.error_outline, size: 18, color: c.error),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '상태별 건수를 불러오지 못했습니다.',
                              style: TextStyle(fontSize: 13, color: c.error),
                            ),
                          ),
                          TextButton(
                            onPressed: () =>
                                ref.invalidate(depositCountsProvider),
                            child: const Text('다시 시도'),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final f in DepositFilter.values)
                      ChoiceChip(
                        label: Text(
                          counts == null
                              ? f.label
                              : '${f.label} ${counts.countFor(f)}',
                        ),
                        selected: _filter == f,
                        onSelected: (_) => _selectFilter(f),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxWidth < 600;
                    return Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        SizedBox(
                          width: compact ? constraints.maxWidth : 280,
                          child: TextField(
                            controller: _search,
                            onChanged: (_) => setState(() {}),
                            decoration: InputDecoration(
                              labelText: '입금자명 / 금액 / 원문 검색',
                              prefixIcon: const Icon(Icons.search),
                              suffixIcon: _search.text.isEmpty
                                  ? null
                                  : IconButton(
                                      tooltip: '지우기',
                                      icon: const Icon(Icons.clear),
                                      onPressed: () {
                                        _search.clear();
                                        setState(() {});
                                      },
                                    ),
                            ),
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: _refreshAll,
                          icon: const Icon(Icons.refresh, size: 18),
                          label: const Text('새로고침'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _openDepositSettingsDialog,
                          icon: const Icon(Icons.tune, size: 18),
                          label: const Text('자동 입금 설정'),
                        ),
                        if (unparsedWithRawCount > 0)
                          OutlinedButton.icon(
                            onPressed:
                                _bulkReparsing ||
                                    _busy.isNotEmpty ||
                                    !depositsReady ||
                                    depositsAsync.isRefreshing
                                ? null
                                : _reparseAllUnparsed,
                            icon: const Icon(Icons.replay, size: 18),
                            label: Text(
                              _bulkReparsing
                                  ? '재해석 중...'
                                  : '해석 실패 일괄 재실행 ($unparsedWithRawCount)',
                            ),
                          ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 16),
                listSection,
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DepositCardPlaceholder extends StatelessWidget {
  const _DepositCardPlaceholder();

  @override
  Widget build(BuildContext context) {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          SkeletonText(
                            width: 84,
                            fontSize: 16,
                            announce: false,
                          ),
                          SizedBox(width: 8),
                          SkeletonBox(width: 56, height: 22, announce: false),
                        ],
                      ),
                      SizedBox(height: 4),
                      SkeletonText(
                        maxWidth: 180,
                        fontSize: 13,
                        announce: false,
                      ),
                    ],
                  ),
                ),
                SizedBox(width: 12),
                SkeletonText(width: 72, fontSize: 17, announce: false),
              ],
            ),
            SizedBox(height: 10),
            SkeletonText(maxWidth: 240, fontSize: 13, announce: false),
          ],
        ),
      ),
    );
  }
}

class _DepositCard extends StatelessWidget {
  const _DepositCard({
    required this.deposit,
    required this.busy,
    required this.onLink,
    required this.onUndo,
    required this.onClearDuplicate,
    required this.onIgnore,
    required this.onUnignore,
    required this.onRematch,
    required this.onReparse,
  });

  final BankDeposit deposit;
  final bool busy;
  final VoidCallback onLink;
  final VoidCallback onUndo;
  final VoidCallback onClearDuplicate;
  final VoidCallback onIgnore;
  final VoidCallback onUnignore;
  final VoidCallback onRematch;
  final VoidCallback onReparse;

  BadgeTone _tone(DepositStatus s) => switch (s) {
    DepositStatus.unparsed ||
    DepositStatus.unmatched ||
    DepositStatus.ambiguous => BadgeTone.accent,
    DepositStatus.autoMatched ||
    DepositStatus.manualMatched => BadgeTone.neutral,
    DepositStatus.ignored || DepositStatus.undone => BadgeTone.muted,
  };

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final theme = Theme.of(context);
    final d = deposit;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            d.displayDepositorName,
                            style: theme.textTheme.titleMedium,
                          ),
                          AppBadge(d.status.label, tone: _tone(d.status)),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${formatDateTime(d.depositedAt)} · ${bankDisplayName(d.bankCode)}'
                        '${d.duplicateCount > 0 ? ' · 중복 재전송 ${d.duplicateCount}회' : ''}',
                        style: theme.textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                if (d.amount != null)
                  AmountText(
                    d.amount!,
                    size: AmountSize.small,
                    highlight: d.status.needsReview,
                  )
                else
                  Text(
                    '금액 미확인',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: c.textSecondary,
                    ),
                  ),
              ],
            ),
            if (d.reasonLabel.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                d.reasonLabel,
                style: TextStyle(fontSize: 13, color: c.textSecondary),
              ),
            ],
            if (d.status == DepositStatus.unparsed || d.hasRawText) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.background,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: c.divider),
                ),
                child: d.hasRawText
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '원본 알림${d.rawPackage != null && d.rawPackage!.isNotEmpty ? ' (${d.rawPackage})' : ''}',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 6),
                          if (d.rawTitle != null && d.rawTitle!.isNotEmpty)
                            SelectableText(
                              '제목: ${d.rawTitle}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: c.textPrimary,
                              ),
                            ),
                          if (d.rawText != null && d.rawText!.isNotEmpty)
                            SelectableText(
                              '내용: ${d.rawText}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: c.textPrimary,
                              ),
                            ),
                          if (d.rawExpiresAt != null) ...[
                            const SizedBox(height: 6),
                            Text(
                              '원문 자동 삭제 예정: ${formatDate(d.rawExpiresAt!)}',
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ],
                      )
                    : Text(
                        '원문 삭제됨 (14일 경과)',
                        style: TextStyle(fontSize: 13, color: c.textTertiary),
                      ),
              ),
            ],
            if (d.candidates.isNotEmpty &&
                d.status == DepositStatus.ambiguous) ...[
              const SizedBox(height: 8),
              Text(
                '후보: ${d.candidates.take(3).map((x) => '${x.label} (${formatWon(x.amount)})').join(', ')}'
                '${d.candidates.length > 3 ? ' 외 ${d.candidates.length - 3}건' : ''}',
                style: TextStyle(fontSize: 13, color: c.textSecondary),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (d.status == DepositStatus.unparsed && d.hasRawText)
                  OutlinedButton(
                    onPressed: busy ? null : onReparse,
                    child: const Text('다시 해석'),
                  ),
                if (d.isPossibleDuplicate && d.status.canIgnore)
                  OutlinedButton(
                    onPressed: busy ? null : onClearDuplicate,
                    child: const Text('중복 아님'),
                  ),
                if (d.hasAmount && d.status.canLink)
                  OutlinedButton(
                    onPressed: busy ? null : onLink,
                    child: const Text('대상 연결'),
                  ),
                if (d.isParsed && d.status.canRematch && !d.isPossibleDuplicate)
                  OutlinedButton(
                    onPressed: busy ? null : onRematch,
                    child: const Text('다시 매칭'),
                  ),
                if (d.status.canUndo)
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(foregroundColor: c.error),
                    onPressed: busy ? null : onUndo,
                    child: const Text('확인 취소'),
                  ),
                if (d.status.canIgnore)
                  TextButton(
                    onPressed: busy ? null : onIgnore,
                    child: const Text('무시'),
                  ),
                if (d.status == DepositStatus.ignored && d.hasAmount)
                  TextButton(
                    onPressed: busy ? null : onUnignore,
                    child: const Text('무시 해제'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

sealed class _LinkSelection {
  const _LinkSelection({required this.targetAmount});

  final int targetAmount;
}

class _EventLinkSelection extends _LinkSelection {
  const _EventLinkSelection(
    this.eventPaymentId, {
    required super.targetAmount,
    required this.eventId,
    required this.quotable,
  });

  final String eventPaymentId;
  final String eventId;

  /// 가등록 규칙을 쓸 수 있는 대상이라 서버에서 유형과 기대 금액을 받아야 한다.
  final bool quotable;
}

class _OrdersLinkSelection extends _LinkSelection {
  const _OrdersLinkSelection(this.orderIds, {required super.targetAmount});

  final List<String> orderIds;
}

enum _LinkTab { orders, events }

class _LinkDepositDialog extends ConsumerStatefulWidget {
  const _LinkDepositDialog({required this.deposit});

  final BankDeposit deposit;

  @override
  ConsumerState<_LinkDepositDialog> createState() => _LinkDepositDialogState();
}

class _LinkDepositDialogState extends ConsumerState<_LinkDepositDialog> {
  _LinkTab _tab = _LinkTab.orders;
  String _query = '';
  final Set<String> _selectedOrderIds = {};
  String? _selectedEventPaymentId;

  @override
  void initState() {
    super.initState();
    if (widget.deposit.candidates.isNotEmpty &&
        widget.deposit.candidates.every((c) => c.isEvent)) {
      _tab = _LinkTab.events;
    }
  }

  /// Returns the current unpaid amount for [cand] from [targets], or null if
  /// any of its target IDs is no longer unpaid.
  int? _freshCandidateAmount(DepositCandidate cand, UnpaidLinkTargets targets) {
    if (!cand.isLinkable) return null;
    if (cand.isEvent) {
      for (final p in targets.eventPayments) {
        if (p.paymentId == cand.eventPaymentId) return p.amount;
      }
      return null;
    }
    final wanted = cand.orderIds.toSet();
    if (wanted.isEmpty) return null;
    var matchedCount = 0;
    var sum = 0;
    for (final o in targets.orders) {
      if (wanted.contains(o.orderId)) {
        matchedCount++;
        sum += o.amount;
      }
    }
    return matchedCount == wanted.length ? sum : null;
  }

  /// 동명이인 후보를 구분하도록 최신 미납 대상의 학번을 붙인다. (서버 후보 이름에는 학번이 없다)
  String _candidateTitle(DepositCandidate cand, UnpaidLinkTargets? targets) {
    String? studentId;
    if (targets != null && cand.isEvent) {
      studentId = _findEventTarget(
        targets,
        cand.eventPaymentId ?? '',
      )?.studentId;
    } else if (targets != null) {
      for (final o in targets.orders) {
        if (cand.orderIds.contains(o.orderId)) studentId = o.studentId;
      }
    }
    return studentId == null || studentId.isEmpty ? cand.label : '${cand.label} · $studentId';
  }

  /// 가등록 규칙을 쓸 수 있는 이벤트 후보는 입금 시각 기준으로 서버가 기록할 유형과 금액을 보여준다.
  String _candidateAmountText(
    DepositCandidate cand,
    int freshAmount,
    UnpaidLinkTargets? targets,
  ) {
    if (cand.isEvent && targets != null) {
      final target = _findEventTarget(targets, cand.eventPaymentId ?? '');
      final quote = target?.quoteFor(
        widget.deposit.depositedAt,
        widget.deposit.amount,
      );
      if (quote != null) {
        return '${payTypeLabel(quote.payableType)} ${formatWon(quote.expectedAmount)}';
      }
    }
    return formatWon(freshAmount);
  }

  void _pruneSelections(UnpaidLinkTargets targets) {
    final validOrderIds = {for (final o in targets.orders) o.orderId};
    final validEventIds = {for (final p in targets.eventPayments) p.paymentId};
    final removedOrders = _selectedOrderIds.any(
      (id) => !validOrderIds.contains(id),
    );
    final clearEvent =
        _selectedEventPaymentId != null &&
        !validEventIds.contains(_selectedEventPaymentId);
    if (!removedOrders && !clearEvent) return;
    setState(() {
      _selectedOrderIds.retainAll(validOrderIds);
      if (clearEvent) _selectedEventPaymentId = null;
    });
  }

  /// 목록 제목: 가등록 규칙을 쓸 수 있으면 입금 시각 기준 유형과 금액, 아니면 기존 금액.
  String _eventTargetTitle(UnpaidEventTarget p, BankDeposit d) {
    final quote = p.quoteFor(d.depositedAt, d.amount);
    final who = '${p.memberName} (${p.studentId})';
    if (quote == null || !(p.event?.hasPrereg ?? false)) {
      return '$who · ${formatWon(quote?.expectedAmount ?? p.amount)}';
    }
    return '$who · ${payTypeLabel(quote.payableType)} ${formatWon(quote.expectedAmount)}';
  }

  UnpaidEventTarget? _findEventTarget(UnpaidLinkTargets targets, String id) {
    for (final p in targets.eventPayments) {
      if (p.paymentId == id) return p;
    }
    return null;
  }

  void _pickCandidate(DepositCandidate cand, UnpaidLinkTargets targets) {
    final amount = _freshCandidateAmount(cand, targets);
    if (amount == null) return;
    if (cand.isEvent) {
      final target = _findEventTarget(targets, cand.eventPaymentId!);
      Navigator.pop(
        context,
        _EventLinkSelection(
          cand.eventPaymentId!,
          targetAmount: amount,
          eventId: target?.eventId ?? cand.eventId ?? '',
          quotable: target?.event != null,
        ),
      );
    } else {
      Navigator.pop(
        context,
        _OrdersLinkSelection(
          cand.orderIds.toSet().toList(),
          targetAmount: amount,
        ),
      );
    }
  }

  void _submitManual(UnpaidLinkTargets targets) {
    if (_tab == _LinkTab.events) {
      final id = _selectedEventPaymentId;
      if (id == null) return;
      UnpaidEventTarget? payment;
      for (final p in targets.eventPayments) {
        if (p.paymentId == id) {
          payment = p;
          break;
        }
      }
      if (payment == null) return;
      Navigator.pop(
        context,
        _EventLinkSelection(
          payment.paymentId,
          targetAmount: payment.amount,
          eventId: payment.eventId,
          quotable: payment.event != null,
        ),
      );
    } else {
      final validOrders = targets.orders
          .where((o) => _selectedOrderIds.contains(o.orderId))
          .toList();
      if (validOrders.isEmpty) return;
      final selectedSum = validOrders.fold<int>(0, (sum, o) => sum + o.amount);
      Navigator.pop(
        context,
        _OrdersLinkSelection([
          for (final o in validOrders) o.orderId,
        ], targetAmount: selectedSum),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<UnpaidLinkTargets>>(unpaidLinkTargetsProvider, (
      _,
      next,
    ) {
      if (!next.hasUsableValue || next.isLoading) return;
      _pruneSelections(next.requireValue);
    });

    final c = context.colors;
    final theme = Theme.of(context);
    final targetsAsync = ref.watch(unpaidLinkTargetsProvider);
    // 백그라운드 새로고침 중에는 선택 상태를 유지하고 버튼만 비활성화한다.
    final displayTargets = targetsAsync.hasUsableValue
        ? targetsAsync.requireValue
        : null;
    final availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    final d = widget.deposit;
    final freshCandidates = displayTargets == null
        ? const <(DepositCandidate, int)>[]
        : [
            for (final cand in d.candidates)
              if (_freshCandidateAmount(cand, displayTargets)
                  case final amount?)
                (cand, amount),
          ];
    final validOrderIds = displayTargets == null
        ? const <String>{}
        : {for (final o in displayTargets.orders) o.orderId};
    final validEventIds = displayTargets == null
        ? const <String>{}
        : {for (final p in displayTargets.eventPayments) p.paymentId};
    final activeSelectedOrderIds = _selectedOrderIds
        .where(validOrderIds.contains)
        .toSet();
    final activeSelectedEventId =
        validEventIds.contains(_selectedEventPaymentId)
        ? _selectedEventPaymentId
        : null;
    final canSubmit =
        displayTargets != null &&
        (_tab == _LinkTab.events
            ? activeSelectedEventId != null
            : activeSelectedOrderIds.isNotEmpty);

    return AlertDialog(
      title: const Text('입금 대상 연결'),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 460,
          maxHeight: (availableHeight * 0.65).clamp(200.0, 520.0),
        ),
        child: SizedBox(
          width: 460,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '${d.displayDepositorName} · ${d.amount == null ? '-' : formatWon(d.amount!)}',
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 10),
              if (freshCandidates.isNotEmpty) ...[
                Text(
                  '추천 후보',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                const SizedBox(height: 6),
                for (final (cand, freshAmount) in freshCandidates.take(4))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: c.surfaceMuted,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _candidateTitle(cand, displayTargets),
                                  style: theme.textTheme.bodyMedium,
                                ),
                                Text(
                                  _candidateAmountText(
                                    cand,
                                    freshAmount,
                                    displayTargets,
                                  ),
                                  style: theme.textTheme.bodySmall,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(64, 44),
                            ),
                            onPressed:
                                displayTargets == null || targetsAsync.isLoading
                                ? null
                                : () => _pickCandidate(cand, displayTargets),
                            child: const Text('연결'),
                          ),
                        ],
                      ),
                    ),
                  ),
                const Divider(height: 16),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('미납 교재 신청'),
                    selected: _tab == _LinkTab.orders,
                    onSelected: (_) => setState(() => _tab = _LinkTab.orders),
                  ),
                  ChoiceChip(
                    label: const Text('미납 이벤트'),
                    selected: _tab == _LinkTab.events,
                    onSelected: (_) => setState(() => _tab = _LinkTab.events),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                decoration: const InputDecoration(
                  labelText: '이름 / 학번 / 제목 검색',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: AsyncValueView<UnpaidLinkTargets>(
                  value: targetsAsync,
                  loading: const SkeletonList.tiles(count: 4, hasLeading: true),
                  onRetry: () => ref.invalidate(unpaidLinkTargetsProvider),
                  data: (targets) {
                    if (_tab == _LinkTab.orders) {
                      final filtered = targets.orders.where((o) {
                        final text =
                            '${o.memberName} ${o.studentId} ${o.itemsSummary} ${o.amount}';
                        return matchesKoreanQuery(text, _query);
                      }).toList();
                      if (filtered.isEmpty) {
                        return const EmptyView(message: '연결할 미납 교재 신청이 없습니다.');
                      }
                      final selectedSum = targets.orders
                          .where(
                            (o) => activeSelectedOrderIds.contains(o.orderId),
                          )
                          .fold<int>(0, (sum, o) => sum + o.amount);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (activeSelectedOrderIds.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Text(
                                '선택 합계 ${formatWon(selectedSum)} (${activeSelectedOrderIds.length}건)',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: c.primary,
                                ),
                              ),
                            ),
                          Expanded(
                            child: ListView(
                              children: [
                                for (final o in filtered)
                                  CheckboxListTile(
                                    contentPadding: EdgeInsets.zero,
                                    value: activeSelectedOrderIds.contains(
                                      o.orderId,
                                    ),
                                    onChanged: (v) => setState(() {
                                      if (v == true) {
                                        _selectedOrderIds.add(o.orderId);
                                      } else {
                                        _selectedOrderIds.remove(o.orderId);
                                      }
                                    }),
                                    title: Text(
                                      '${o.memberName} (${o.studentId}) · ${formatWon(o.amount)}',
                                    ),
                                    subtitle: Text(
                                      '${o.roundLabel} 회차 · ${o.itemsSummary}',
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      );
                    }

                    final filtered = targets.eventPayments.where((p) {
                      final text =
                          '${p.memberName} ${p.studentId} ${p.eventTitle} ${p.expectedDepositName} ${p.amount}';
                      return matchesKoreanQuery(text, _query);
                    }).toList();
                    if (filtered.isEmpty) {
                      return const EmptyView(message: '연결할 미납 이벤트가 없습니다.');
                    }
                    final selectedTarget = activeSelectedEventId == null
                        ? null
                        : _findEventTarget(targets, activeSelectedEventId);
                    final selectedQuote = selectedTarget?.quoteFor(
                      d.depositedAt,
                      d.amount,
                    );
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (selectedQuote != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text(
                              '기록 예정: ${payTypeLabel(selectedQuote.payableType)} '
                              '${formatWon(selectedQuote.expectedAmount)}'
                              '${d.amount != null && d.amount != selectedQuote.expectedAmount ? ' · 입금액 ${formatWon(d.amount!)}과 다름' : ''}',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                color: c.primary,
                              ),
                            ),
                          ),
                        Expanded(
                          child: ListView(
                            children: [
                              for (final p in filtered)
                                ListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                  selected:
                                      activeSelectedEventId == p.paymentId,
                                  leading: Icon(
                                    activeSelectedEventId == p.paymentId
                                        ? Icons.radio_button_checked
                                        : Icons.radio_button_off,
                                    color: activeSelectedEventId == p.paymentId
                                        ? c.primary
                                        : c.textSecondary,
                                  ),
                                  title: Text(_eventTargetTitle(p, d)),
                                  subtitle: Text(
                                    '${p.eventTitle} · 입금자명 ${p.expectedDepositName}',
                                  ),
                                  onTap: () => setState(
                                    () => _selectedEventPaymentId = p.paymentId,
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
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(
          onPressed:
              displayTargets == null || targetsAsync.isLoading || !canSubmit
              ? null
              : () => _submitManual(displayTargets),
          child: const Text('연결'),
        ),
      ],
    );
  }
}
