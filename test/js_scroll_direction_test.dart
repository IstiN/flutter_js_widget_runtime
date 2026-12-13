import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:js_widget_runtime/src/renderer/json_widget_renderer.dart';

/// Pins `scrollDirection: 'horizontal'` on `scroll` and `listView`: a
/// single-line chip/filter row must scroll sideways instead of wrapping
/// into a multi-row wall on narrow panels (the AIN pricing filter row).
void main() {
  late JsonWidgetRenderer renderer;
  setUp(() {
    renderer = JsonWidgetRenderer(onEvent: (_, __) {});
  });

  Widget harness(Widget child) => MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: 200,
        height: 60,
        child: Align(alignment: Alignment.topLeft, child: child),
      ),
    ),
  );

  Map<String, Object?> chip(String label) => {
    'type': 'button',
    'label': label,
    'onPressed': 'provider:$label',
  };

  testWidgets('scroll renders a horizontal scroller with a single row', (
    tester,
  ) async {
    await tester.pumpWidget(
      harness(
        renderer.build({
          'type': 'scroll',
          'scrollDirection': 'horizontal',
          'children': [
            chip('AIN'),
            chip('AIN Cloud'),
            chip('aion-labs'),
            chip('alibaba'),
          ],
        }),
      ),
    );
    final scroll = tester.widget<SingleChildScrollView>(
      find.byType(SingleChildScrollView),
    );
    expect(scroll.scrollDirection, Axis.horizontal);
    expect(
      tester.getTopLeft(find.text('AIN')).dy,
      tester.getTopLeft(find.text('alibaba')).dy,
      reason: 'every chip stays on ONE line — no wrapping',
    );

    final before = tester.getTopLeft(find.text('alibaba')).dx;
    await tester.drag(find.byType(SingleChildScrollView), const Offset(-120, 0));
    await tester.pumpAndSettle();
    final after = tester.getTopLeft(find.text('alibaba')).dx;
    expect(after, lessThan(before), reason: 'sideways drag scrolls the row');
  });

  testWidgets('scroll stays vertical by default', (tester) async {
    await tester.pumpWidget(
      harness(
        renderer.build({
          'type': 'scroll',
          'children': [chip('AIN')],
        }),
      ),
    );
    expect(
      tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView)).scrollDirection,
      Axis.vertical,
    );
  });

  testWidgets('listView honors scrollDirection horizontal', (tester) async {
    await tester.pumpWidget(
      harness(
        renderer.build({
          'type': 'listView',
          'scrollDirection': 'horizontal',
          'children': [chip('AIN'), chip('AIN Cloud')],
        }),
      ),
    );
    expect(
      tester.widget<ListView>(find.byType(ListView)).scrollDirection,
      Axis.horizontal,
    );
  });
}
