import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/main.dart';

void main() {
  testWidgets('TextCastApp smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const TextCastApp());
    expect(find.textContaining('TextCast'), findsWidgets);
    await tester.pump(const Duration(milliseconds: 500));
  });
}
