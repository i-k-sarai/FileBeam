import 'package:flutter_test/flutter_test.dart';

import 'package:p2p_file_transfer/main.dart';

void main() {
  testWidgets('App renders title', (WidgetTester tester) async {
    await tester.pumpWidget(const FileBeamApp(needsLock: false));
    expect(find.text('FileBeam'), findsOneWidget);
  });
}
