import 'package:material_ui/material_ui.dart';

import 'popup_history.dart';

/// 팝업 라우트가 열리면 브라우저 기록을 한 칸 쌓고, 뒤로가기를 누르면 그 팝업을 먼저 닫는다.
class PopupBackObserver extends NavigatorObserver {
  PopupBackObserver() {
    listenBrowserBack(_closeTop);
  }

  final _open = <PopupRoute<dynamic>>[];
  final _closedByBack = <Route<dynamic>>{};

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! PopupRoute) return;
    _open.add(route);
    pushPopupEntry();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _release(route);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _release(route);

  void _release(Route<dynamic> route) {
    if (!_open.remove(route)) return;
    // 뒤로가기로 닫힌 팝업은 브라우저가 이미 기록을 되돌렸다.
    if (!_closedByBack.remove(route)) popPopupEntry();
  }

  void _closeTop() {
    if (_open.isEmpty) return;
    final route = _open.last;
    _closedByBack.add(route);
    route.navigator?.pop();
  }
}
