import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/feedback.dart';
import 'push_providers.dart';

/// 설정 화면: 이 기기에서 가입 신청 알림(웹 푸시) 받기.
class SignupPushCard extends StatelessWidget {
  const SignupPushCard({super.key});

  @override
  Widget build(BuildContext context) {
    return const _PushCard(
      title: '가입 신청 알림',
      enabledSnack: '이 기기에서 가입 신청 알림을 받습니다.',
      disabledSnack: '이 기기의 가입 신청 알림을 껐습니다.',
    );
  }
}

/// 내 신청 화면: 이 기기에서 교재 도착 알림(웹 푸시) 받기.
class OrderPushCard extends StatelessWidget {
  const OrderPushCard({super.key});

  @override
  Widget build(BuildContext context) {
    return const _PushCard(
      title: '교재 도착 알림',
      enabledSnack: '이 기기에서 교재 도착 알림을 받습니다.',
      disabledSnack: '이 기기의 교재 도착 알림을 껐습니다.',
    );
  }
}

class _PushCard extends ConsumerStatefulWidget {
  const _PushCard({
    required this.title,
    required this.enabledSnack,
    required this.disabledSnack,
  });

  final String title;
  final String enabledSnack;
  final String disabledSnack;

  @override
  ConsumerState<_PushCard> createState() => _PushCardState();
}

class _PushCardState extends ConsumerState<_PushCard> {
  bool _busy = false;

  Future<void> _toggle(bool on) async {
    if (_busy) return;
    setState(() => _busy = true);
    final controller = ref.read(signupPushProvider.notifier);
    try {
      // 권한 요청은 누른 직후여야 하므로 다른 비동기 작업 없이 바로 호출한다.
      await (on ? controller.enable() : controller.disable());
      if (mounted) {
        showSnack(context, on ? widget.enabledSnack : widget.disabledSnack);
      }
    } catch (e) {
      if (mounted) showErrorSnack(context, e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = ref.watch(signupPushProvider);
    final value = status.value;

    final isOn =
        value == SignupPushStatus.on ||
        value == SignupPushStatus.pendingPermission;
    final canToggle =
        !_busy &&
        (value == SignupPushStatus.on ||
            value == SignupPushStatus.off ||
            value == SignupPushStatus.pendingPermission);

    final hint = switch (value) {
      SignupPushStatus.unsupported =>
        '이 브라우저는 알림을 지원하지 않습니다.',
      SignupPushStatus.needsInstall =>
        'iPhone / iPad 는 "홈 화면에 추가"한 앱에서 켤 수 있습니다.',
      SignupPushStatus.denied =>
        '알림 권한이 거부되었습니다. 브라우저 설정에서 허용해 주세요.',
      _ => null,
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 12, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: SectionTitle(widget.title)),
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: MergeSemantics(
                    child: Semantics(
                      label: widget.title,
                      child: Switch(
                        value: isOn,
                        onChanged: canToggle ? _toggle : null,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  if (hint != null)
                    Text(
                      hint,
                      style: TextStyle(
                        fontSize: 13,
                        color: context.colors.textSecondary,
                      ),
                    ),
                  if (value == SignupPushStatus.pendingPermission)
                    Align(
                      alignment: Alignment.centerRight,
                      child: OutlinedButton(
                        onPressed: _busy ? null : () => _toggle(true),
                        child: const Text('알림 권한 허용'),
                      ),
                    ),
                  if (status.hasError)
                    Text(
                      '알림 상태를 확인하지 못했습니다.',
                      style: TextStyle(
                        fontSize: 13,
                        color: context.colors.textSecondary,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
