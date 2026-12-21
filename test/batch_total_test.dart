import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';

void main() {
  group('nextBatchTotal', () {
    test('a fresh batch counts what is outstanding', () {
      expect(nextBatchTotal(0, outstanding: 100, added: 100), 100);
      // Leftovers adopted from an earlier run are part of it too.
      expect(nextBatchTotal(0, outstanding: 120, added: 100), 120);
      expect(nextBatchTotal(0, outstanding: 0, added: 0), 0);
    });

    test('a running batch grows by exactly what was added', () {
      // 100-file batch, 60 done (40 outstanding), 30 more added: 60/130.
      expect(nextBatchTotal(100, outstanding: 70, added: 30), 130);
      // Nothing new (everything already busy or downloaded): unchanged.
      expect(nextBatchTotal(100, outstanding: 40, added: 0), 100);
    });

    test('never below what is outstanding', () {
      expect(nextBatchTotal(10, outstanding: 25, added: 5), 25);
    });
  });
}
