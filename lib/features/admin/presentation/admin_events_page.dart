import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/router/routes.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/widgets/feedback.dart';
import '../../../core/widgets/responsive.dart';
import '../../../core/widgets/skeleton.dart';
import '../../../core/widgets/state_views.dart';
import '../../campus/presentation/campus_providers.dart';
import '../../events/domain/event.dart';
import '../../events/domain/event_prereg.dart';
import '../../events/presentation/event_providers.dart';
import '../../events/presentation/widgets/event_widgets.dart';

class AdminEventsPage extends ConsumerWidget {
  const AdminEventsPage({super.key});

  Future<void> _create(BuildContext context, WidgetRef ref) async {
    final input = await showEventFormDialog(context);
    if (input == null || !context.mounted) return;
    try {
      final id = await ref
          .read(eventRepositoryProvider)
          .createEvent(await ref.requireAdminCampusId(), input);
      ref
        ..invalidate(eventsProvider)
        ..invalidate(myEventPaymentsProvider)
        ..invalidate(eventSummariesProvider);
      if (context.mounted) {
        showSnack(context, '이벤트를 만들었습니다.');
        context.go(AppRoutes.adminEventDetail(id));
      }
    } catch (e) {
      if (context.mounted) showErrorSnack(context, e);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activeCampusId = ref.watch(adminCampusIdProvider);
    final campusFallback = missingCampusFallback(ref, activeCampusId);
    if (campusFallback != null) return campusFallback;

    final events = ref.watch(eventsProvider(CampusScope.admin));
    final summaries = ref.watch(eventSummariesProvider);
    final refreshing =
        events.isBackgroundRefreshing || summaries.isBackgroundRefreshing;
    final eventsReady = activeCampusId != null && events.hasUsableValue;
    final summariesReady = activeCampusId != null && summaries.hasUsableValue;
    final summariesError = summaries.hasError && !summaries.isLoading;
    final list = eventsReady ? events.requireValue : const <Event>[];
    final sums = summariesReady
        ? summaries.requireValue
        : const <String, EventSummary>{};

    return RefreshOverlay(
      refreshing: refreshing,
      child: ScrollPageBody(
        maxWidth: 900,
        children: [
          if (eventsReady)
            SectionTitle(
              '이벤트 ${list.length}개',
              trailing: FilledButton.icon(
                onPressed: () => _create(context, ref),
                icon: const Icon(Icons.add),
                label: const Text('이벤트 추가'),
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                children: [
                  Text(
                    '이벤트',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (!events.hasError)
                    const SkeletonBox(width: 28, height: 18),
                  const Spacer(),
                  FilledButton.icon(
                    onPressed: null,
                    icon: const Icon(Icons.add),
                    label: const Text('이벤트 추가'),
                  ),
                ],
              ),
            ),
          if (events.hasError && !events.isLoading)
            ErrorView(
              error: events.error!,
              onRetry: () {
                ref.invalidate(eventsProvider);
                ref.invalidate(eventSummariesProvider);
              },
            )
          else if (!eventsReady)
            SkeletonList.cards(
              count: 3,
              spacing: 12,
              itemBuilder: (_, _) => const _AdminEventCardPlaceholder(),
            )
          else if (list.isEmpty)
            const EmptyView(
              icon: Icons.event_note_outlined,
              message: '등록된 이벤트가 없습니다.',
            )
          else ...[
            if (summaries.hasError && !summaries.isLoading) ...[
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 18,
                        color: Theme.of(context).colorScheme.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '송금 현황을 불러오지 못했습니다.',
                          style: TextStyle(
                            fontSize: 13,
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => ref.invalidate(eventSummariesProvider),
                        child: const Text('다시 시도'),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
            for (final e in list) ...[
              Card(
                clipBehavior: Clip.antiAlias,
                child: Semantics(
                  button: true,
                  child: InkWell(
                    onTap: () => context.go(AppRoutes.adminEventDetail(e.id)),
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  e.title,
                                  style: Theme.of(context).textTheme.titleMedium
                                      ?.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                              const Icon(Icons.chevron_right),
                            ],
                          ),
                          const SizedBox(height: 4),
                          EventMetaLine(event: e),
                          const SizedBox(height: 12),
                          if (summariesReady)
                            PaymentProgress(
                              summary: sums[e.id] ?? EventSummary.empty,
                            )
                          else if (summariesError)
                            Text(
                              '송금 현황: -',
                              style: Theme.of(context).textTheme.bodySmall,
                            )
                          else
                            const PaymentProgressPlaceholder(),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ],
        ],
      ),
    );
  }
}

class _AdminEventCardPlaceholder extends StatelessWidget {
  const _AdminEventCardPlaceholder();

  @override
  Widget build(BuildContext context) {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: SkeletonText(
                    maxWidth: 180,
                    fontSize: 16,
                    announce: false,
                  ),
                ),
                SizedBox(width: 12),
                SkeletonBox(width: 20, height: 20, announce: false),
              ],
            ),
            SizedBox(height: 6),
            SkeletonText(maxWidth: 96, fontSize: 22, announce: false),
            SizedBox(height: 4),
            SkeletonText(maxWidth: 140, fontSize: 14, announce: false),
            SizedBox(height: 12),
            PaymentProgressPlaceholder(),
          ],
        ),
      ),
    );
  }
}

Future<EventInput?> showEventFormDialog(
  BuildContext context, {
  Event? initial,
}) {
  return showDialog<EventInput>(
    context: context,
    builder: (_) => _EventFormDialog(initial: initial),
  );
}

class _EventFormDialog extends StatefulWidget {
  const _EventFormDialog({this.initial});

  final Event? initial;

  @override
  State<_EventFormDialog> createState() => _EventFormDialogState();
}

class _EventFormDialogState extends State<_EventFormDialog> {
  final _formKey = GlobalKey<FormState>();
  late final _title = TextEditingController(text: widget.initial?.title);
  late final _amount = TextEditingController(
    text: widget.initial?.amount.toString(),
  );
  late final _description = TextEditingController(
    text: widget.initial?.description,
  );
  late final _depositName = TextEditingController(
    text: widget.initial?.depositName,
  );
  late DateTime? _dueDate = widget.initial?.dueDate;
  late bool _autoEnroll = widget.initial?.autoEnrollNewMembers ?? false;
  late bool _preregOn = widget.initial?.hasPrereg ?? false;
  late final _preregAmount = TextEditingController(
    text: widget.initial?.preregAmount?.toString(),
  );
  late final _preregDiscount = TextEditingController(
    text: widget.initial?.preregDiscount?.toString(),
  );
  late DateTime? _preregEnd = widget.initial?.preregEndDate;
  EventConvertPaidAs _convertPaidAs = EventConvertPaidAs.full;
  bool _submitted = false;

  /// 가등록 없던 이벤트에 가등록을 켜는 중인지. 이때만 이미 낸 금액 처리를 고른다.
  bool get _converting =>
      widget.initial != null && !widget.initial!.hasPrereg && _preregOn;

  @override
  void dispose() {
    _title.dispose();
    _amount.dispose();
    _description.dispose();
    _depositName.dispose();
    _preregAmount.dispose();
    _preregDiscount.dispose();
    super.dispose();
  }

  PreregFormErrors _preregErrors() => validatePreregForm(
    amount: int.tryParse(_amount.text),
    preregAmount: int.tryParse(_preregAmount.text),
    discount: int.tryParse(_preregDiscount.text),
    endDate: _preregEnd,
    dueDate: _dueDate,
  );

  Future<void> _pickPreregEnd() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _preregEnd ?? _dueDate ?? now,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 2),
    );
    if (picked != null) setState(() => _preregEnd = picked);
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _dueDate ?? now,
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 2),
    );
    if (picked != null) setState(() => _dueDate = picked);
  }

  void _submit() {
    final fieldsOk = _formKey.currentState!.validate();
    setState(() => _submitted = true);
    if (_preregOn && _preregErrors().hasAny) return;
    if (!fieldsOk) return;
    Navigator.pop(
      context,
      EventInput(
        title: _title.text.trim(),
        amount: int.parse(_amount.text),
        dueDate: _dueDate,
        description: _description.text.trim(),
        depositName: _depositName.text.trim(),
        autoEnrollNewMembers: _autoEnroll,
        preregAmount: _preregOn ? int.parse(_preregAmount.text) : null,
        preregDiscount: _preregOn ? int.parse(_preregDiscount.text) : null,
        preregEndDate: _preregOn ? _preregEnd : null,
        convertPaidAs: _converting ? _convertPaidAs : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final creating = widget.initial == null;
    final errors = _preregOn && _submitted
        ? _preregErrors()
        : const PreregFormErrors();
    final preview = _preregOn
        ? previewPrereg(
            amount: int.tryParse(_amount.text),
            preregAmount: int.tryParse(_preregAmount.text),
            discount: int.tryParse(_preregDiscount.text),
          )
        : null;
    final availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom;
    return AlertDialog(
      title: Text(creating ? '이벤트 추가' : '이벤트 수정'),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 440,
          maxHeight: (availableHeight * 0.7).clamp(160.0, 620.0),
        ),
        child: SizedBox(
          width: 440,
          child: Form(
            key: _formKey,
            child: SingleChildScrollView(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextFormField(
                    controller: _title,
                    decoration: const InputDecoration(labelText: '이벤트명'),
                    validator: (v) => (v == null || v.trim().isEmpty)
                        ? '이벤트명을 입력해 주세요.'
                        : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _amount,
                    decoration: const InputDecoration(
                      labelText: '금액 (1인)',
                      suffixText: '원',
                    ),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    onChanged: (_) => setState(() {}),
                    validator: (v) {
                      final n = int.tryParse(v ?? '');
                      if (n == null) return '금액을 입력해 주세요.';
                      if (n > 100000000) return '금액이 너무 큽니다.';
                      return null;
                    },
                  ),
                  const SizedBox(height: 16),
                  InputDecorator(
                    decoration: InputDecoration(
                      labelText: '마감일',
                      errorText: errors.dueDate,
                      errorMaxLines: 3,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _dueDate == null ? '없음' : formatDate(_dueDate!),
                          ),
                        ),
                        if (_dueDate != null)
                          IconButton(
                            tooltip: '마감일 없음',
                            onPressed: () => setState(() => _dueDate = null),
                            icon: const Icon(Icons.clear, size: 18),
                          ),
                        TextButton(
                          onPressed: _pickDate,
                          child: const Text('선택'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('가등록 받기'),
                    value: _preregOn,
                    onChanged: (v) => setState(() => _preregOn = v),
                  ),
                  if (_preregOn) ...[
                    const SizedBox(height: 8),
                    TextFormField(
                      controller: _preregAmount,
                      decoration: InputDecoration(
                        labelText: '가등록금',
                        suffixText: '원',
                        errorText: errors.preregAmount,
                        errorMaxLines: 3,
                      ),
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 16),
                    TextFormField(
                      controller: _preregDiscount,
                      decoration: InputDecoration(
                        labelText: '가등록 할인액',
                        suffixText: '원',
                        errorText: errors.discount,
                        errorMaxLines: 3,
                      ),
                      keyboardType: TextInputType.number,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 16),
                    InputDecorator(
                      decoration: InputDecoration(
                        labelText: '가등록 종료일',
                        errorText: errors.endDate,
                        errorMaxLines: 3,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _preregEnd == null
                                  ? '선택해 주세요'
                                  : formatDate(_preregEnd!),
                            ),
                          ),
                          TextButton(
                            onPressed: _pickPreregEnd,
                            child: const Text('선택'),
                          ),
                        ],
                      ),
                    ),
                    if (_converting) ...[
                      const SizedBox(height: 16),
                      Text(
                        '이미 낸 금액',
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                      const SizedBox(height: 8),
                      SegmentedButton<EventConvertPaidAs>(
                        segments: [
                          for (final v in EventConvertPaidAs.values)
                            ButtonSegment(value: v, label: Text(v.label)),
                        ],
                        selected: {_convertPaidAs},
                        showSelectedIcon: false,
                        onSelectionChanged: (s) =>
                            setState(() => _convertPaidAs = s.first),
                      ),
                    ],
                    if (preview != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        preview.preregLine,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                      Text(
                        preview.fullLine,
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ],
                  ],
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _depositName,
                    decoration: InputDecoration(
                      labelText: '입금자명',
                      hintText: '예) {이름}순여행',
                      helperText:
                          '${depositNamePlaceholders.join(', ')} 사용 가능 · 비우면 회원 이름\n'
                          '예: 홍길동 → ${renderDepositName(_depositName.text, name: '홍길동', studentId: '20240001')}',
                      helperMaxLines: 3,
                    ),
                    onChanged: (_) => setState(() {}),
                    validator: (v) => (v?.trim().length ?? 0) > 50
                        ? '50자 이하로 입력해 주세요.'
                        : null,
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    controller: _description,
                    decoration: const InputDecoration(labelText: '설명'),
                    minLines: 2,
                    maxLines: 5,
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('새로 가입한 회원을 송금 대상에 자동 추가'),
                    value: _autoEnroll,
                    onChanged: (v) => setState(() => _autoEnroll = v),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('취소'),
        ),
        FilledButton(onPressed: _submit, child: const Text('저장')),
      ],
    );
  }
}
