import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:p2p_file_transfer/widgets/image_gallery_screen.dart';

void main() {
  final pixel = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEUlEQVR4nGPoSPv/H4QZYAwAZUYLsRwXFKcAAAAASUVORK5CYII=',
  );

  testWidgets('browse either direction and swipe down to return', (
    tester,
  ) async {
    final images = [
      for (final name in ['first.jpg', 'second.jpg', 'third.jpg'])
        GalleryImage(name: name, loadBytes: () async => pixel),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) =>
                      ImageGalleryScreen(images: images, initialIndex: 1),
                ),
              ),
              child: const Text('Open images'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open images'));
    await tester.pumpAndSettle();
    expect(find.text('second.jpg'), findsOneWidget);

    final viewer = find.byType(InteractiveViewer);
    final center = tester.getCenter(viewer);
    final left = await tester.startGesture(center - const Offset(50, 0));
    final right = await tester.startGesture(center + const Offset(50, 0));
    await left.moveBy(const Offset(-50, 0));
    await right.moveBy(const Offset(50, 0));
    await left.up();
    await right.up();
    await tester.pumpAndSettle();

    final transform = tester
        .widget<InteractiveViewer>(viewer)
        .transformationController!;
    expect(transform.value.getMaxScaleOnAxis(), greaterThan(1));
    await tester.drag(viewer, const Offset(0, 180));
    await tester.pumpAndSettle();
    expect(find.text('second.jpg'), findsOneWidget);

    final pinchInLeft = await tester.startGesture(
      center - const Offset(120, 0),
    );
    final pinchInRight = await tester.startGesture(
      center + const Offset(120, 0),
    );
    await pinchInLeft.moveBy(const Offset(100, 0));
    await pinchInRight.moveBy(const Offset(-100, 0));
    await pinchInLeft.up();
    await pinchInRight.up();
    await tester.pumpAndSettle();
    expect(transform.value.getMaxScaleOnAxis(), closeTo(1, 0.01));

    final gallery = find.byType(PageView);
    await tester.timedDrag(
      gallery,
      const Offset(-500, 0),
      const Duration(milliseconds: 360),
    );
    await tester.pumpAndSettle();
    expect(find.text('third.jpg'), findsOneWidget);

    await tester.timedDrag(
      gallery,
      const Offset(500, 0),
      const Duration(milliseconds: 360),
    );
    await tester.pumpAndSettle();
    expect(find.text('second.jpg'), findsOneWidget);

    await tester.drag(gallery, const Offset(0, 35));
    await tester.pumpAndSettle();
    expect(find.text('second.jpg'), findsOneWidget);

    await tester.timedDrag(
      gallery,
      const Offset(0, 220),
      const Duration(milliseconds: 360),
    );
    await tester.pumpAndSettle();
    expect(find.text('Open images'), findsOneWidget);
  });
}
