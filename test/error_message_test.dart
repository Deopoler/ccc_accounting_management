import 'package:ccc_accounting_management/core/utils/error_message.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('서버 메시지의 용어를 화면 표기에 맞춘다', () {
    test('직접 던진 메시지(P0001)의 잔금은 완등록금으로 바뀐다', () {
      expect(
        errorMessage(const PostgrestException(message: '잔금 먼저 취소', code: 'P0001')),
        '완등록금 먼저 취소',
      );
      expect(
        errorMessage(
          const PostgrestException(
            message: '잔금 납부 상태가 올바르지 않습니다.',
            code: 'P0001',
          ),
        ),
        '완등록금 납부 상태가 올바르지 않습니다.',
      );
    });

    test('다른 코드의 메시지도 같은 표기를 쓰고, 알려진 코드는 기존 문구 그대로다', () {
      expect(
        errorMessage(const PostgrestException(message: '잔금 오류', code: 'XX000')),
        '완등록금 오류',
      );
      expect(
        errorMessage(const PostgrestException(message: 'x', code: '42501')),
        '권한이 없습니다.',
      );
    });
  });
}
