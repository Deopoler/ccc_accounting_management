import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

// 기록 조작은 비동기(popstate)로 끝나므로 순서대로 하나씩 처리한다.
// 팝업이 닫히자마자 다른 팝업이 열려도 항목이 어긋나지 않는다.
Future<void> _queue = Future.value();
Completer<void>? _awaitingPop;
void Function()? _onBack;

void pushPopupEntry() {
  _queue = _queue.then((_) {
    // Flutter 엔진이 쓰는 state 를 그대로 복사해 같은 주소의 기록 항목을 하나 더 만든다.
    final history = web.window.history;
    history.pushState(history.state, '', web.window.location.href);
  });
}

void popPopupEntry() {
  _queue = _queue.then((_) {
    final done = Completer<void>();
    _awaitingPop = done;
    web.window.history.back();
    return done.future.timeout(
      const Duration(milliseconds: 500),
      onTimeout: () => _awaitingPop = null,
    );
  });
}

void listenBrowserBack(void Function() onBack) {
  _onBack = onBack;
  web.window.addEventListener(
    'popstate',
    ((web.Event _) {
      final done = _awaitingPop;
      if (done != null) {
        _awaitingPop = null;
        done.complete();
        return;
      }
      _onBack?.call();
    }).toJS,
  );
}
