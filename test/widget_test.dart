import 'package:flutter_test/flutter_test.dart';
import 'package:week10_provider_lab/main.dart';

void main() {
  test('Auto Trader app can be created', () {
    final app = AutoTraderApp();
    expect(app, isA<AutoTraderApp>());
  });
}
