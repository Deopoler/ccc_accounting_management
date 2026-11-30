import 'popup_history_stub.dart'
    if (dart.library.js_interop) 'popup_history_web.dart'
    as impl;

/// 팝업(다이얼로그·바텀시트·날짜 선택)이 열려 있는 동안 브라우저 기록에 항목을 하나 더 쌓는다.
/// 그래야 뒤로가기가 페이지 이동 대신 팝업을 먼저 닫는다.
void pushPopupEntry() => impl.pushPopupEntry();

/// 팝업이 화면 안에서 닫혔을 때 [pushPopupEntry] 로 쌓은 항목을 되돌린다.
void popPopupEntry() => impl.popPopupEntry();

/// 사용자가 브라우저 뒤로가기를 눌렀을 때 호출된다. [popPopupEntry] 가 일으킨 이동은 제외한다.
void listenBrowserBack(void Function() onBack) => impl.listenBrowserBack(onBack);
