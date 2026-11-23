import 'package:flutter/material.dart' hide TableCell, TableRow;
import 'package:flutter_test/flutter_test.dart';
import 'package:quire/quire.dart';

import 'support/ime.dart';

/// A long document mixing every block kind, so scrolling is exercised across
/// headers, lists, toggles, callouts, code, tables and images — and drags that
/// start on each of them.
MutableDocument _mixedDoc({bool collapsedToggles = false}) {
  TextNode t(String id, String text, [String? type, int indent = 0]) =>
      TextNode(
        id: id,
        text: AttributedText(text),
        metadata: {if (type != null) 'blockType': type, 'indent': indent},
      );
  final nodes = <DocumentNode>[];
  for (var i = 0; i < 25; i++) {
    nodes
      ..add(t('h$i', 'Header $i', 'header${1 + i % 3}'))
      ..add(t('p$i', 'Body $i ' * 12))
      ..add(t('q$i', 'Quote $i ' * 6, 'blockquote'))
      ..add(t('c$i', 'final x$i = ${i * 7};', 'code'))
      ..add(t('o$i', 'Ordered $i', 'listItemOrdered'))
      ..add(t('k$i', 'Task $i', 'listItemTask'))
      ..add(
        t('tg$i', 'Toggle $i', 'toggleList')
          ..metadata['collapsed'] = collapsedToggles,
      )
      ..add(t('tc$i', 'Inside toggle $i ' * 4, null, 1))
      ..add(t('co$i', 'Callout $i ' * 5, 'callout'))
      ..add(
        ImageNode(id: 'img$i', url: '/nonexistent/$i.png', altText: 'alt $i'),
      )
      ..add(
        TableNode(
          id: 'tb$i',
          rows: [
            for (var r = 0; r < 3; r++)
              TableRow(
                cells: [
                  for (var c = 0; c < 6; c++)
                    TableCell(
                      nodes: [t('tb$i-$r-$c', 'cell $r,$c wide content')],
                    ),
                ],
              ),
          ],
        ),
      )
      ..add(HorizontalRuleNode(id: 'hr$i'));
  }
  nodes.add(t('last', 'THE END'));
  return MutableDocument(nodes: nodes);
}

Future<ScrollPosition> _pump(
  WidgetTester tester,
  QuireEditorController controller, {
  double textScale = 1,
  double keyboard = 0,
  Size size = const Size(390, 844),
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1
    ..viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
          viewInsets: EdgeInsets.only(bottom: keyboard),
        ),
        child: Scaffold(
          resizeToAvoidBottomInset: true,
          body: Column(
            children: [
              Expanded(child: QuireEditor(controller: controller)),
              const SizedBox(height: 56), // toolbar stand-in
            ],
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tester.state<ScrollableState>(find.byType(Scrollable).first).position;
}

Future<void> _scrollToEnd(WidgetTester tester, ScrollPosition pos) async {
  for (var i = 0; i < 3000 && pos.pixels < pos.maxScrollExtent - 0.5; i++) {
    await tester.drag(find.byType(QuireEditor), const Offset(0, -600));
    await tester.pump(const Duration(milliseconds: 100));
  }
  await tester.pumpAndSettle();
}

void main() {
  final scenarios =
      <
        String,
        ({double scale, double kb, Size size, bool focus, bool collapsed})
      >{
        'default': (
          scale: 1,
          kb: 0,
          size: const Size(390, 844),
          focus: false,
          collapsed: false,
        ),
        'keyboard up, focused': (
          scale: 1,
          kb: 300,
          size: const Size(390, 844),
          focus: true,
          collapsed: false,
        ),
        'large text 2x': (
          scale: 2,
          kb: 0,
          size: const Size(390, 844),
          focus: false,
          collapsed: false,
        ),
        'large text 3x + keyboard': (
          scale: 3,
          kb: 300,
          size: const Size(390, 844),
          focus: true,
          collapsed: false,
        ),
        'landscape + keyboard': (
          scale: 1,
          kb: 200,
          size: const Size(844, 390),
          focus: true,
          collapsed: false,
        ),
        'small phone': (
          scale: 1.3,
          kb: 260,
          size: const Size(320, 568),
          focus: true,
          collapsed: false,
        ),
        'collapsed toggles': (
          scale: 1,
          kb: 0,
          size: const Size(390, 844),
          focus: false,
          collapsed: true,
        ),
      };

  scenarios.forEach((name, s) {
    testWidgets('scrolls end to end: $name', (tester) async {
      final controller = QuireEditorController(
        document: _mixedDoc(collapsedToggles: s.collapsed),
      );
      final pos = await _pump(
        tester,
        controller,
        textScale: s.scale,
        keyboard: s.kb,
        size: s.size,
      );
      if (s.focus) {
        controller.requestFocus('p0');
        await tester.pumpAndSettle();
      }
      expect(pos.maxScrollExtent, greaterThan(1000));
      await _scrollToEnd(tester, pos);
      expect(pos.pixels, pos.maxScrollExtent, reason: 'reached the end');
      // The last line must actually be on screen, not hidden by padding.
      final editor = tester.getRect(find.byType(QuireEditor));
      final end = tester.getRect(findNode('last'));
      expect(end.bottom, lessThanOrEqualTo(editor.bottom + 0.5));
      expect(end.top, greaterThanOrEqualTo(editor.top));
      // And back up.
      for (var i = 0; i < 3000 && pos.pixels > 0.5; i++) {
        await tester.drag(find.byType(QuireEditor), const Offset(0, 600));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      expect(pos.pixels, 0, reason: 'back at the top');
    });
  });

  testWidgets('a drag that starts on a table, image or code scrolls the page', (
    tester,
  ) async {
    final controller = QuireEditorController(document: _mixedDoc());
    final pos = await _pump(tester, controller);
    final targets = {
      'table cell': findNode('tb0-1-2'),
      'image': find.byType(Image),
      'code': findNode('c0'),
      'toggle': findNode('tg0'),
      'callout': findNode('co0'),
    };
    for (final MapEntry(key: id, value: target) in targets.entries) {
      pos.jumpTo(0);
      await tester.pumpAndSettle();
      expect(target, findsWidgets, reason: 'block $id is rendered');
      await tester.ensureVisible(target.first);
      await tester.pumpAndSettle();
      final before = pos.pixels;
      await tester.drag(target.first, const Offset(0, -120));
      await tester.pumpAndSettle();
      expect(pos.pixels, greaterThan(before), reason: 'drag on $id scrolls');
    }
  });

  testWidgets('scroll sticks after the caret is placed at the top', (
    tester,
  ) async {
    final controller = QuireEditorController(document: _mixedDoc());
    final pos = await _pump(tester, controller, keyboard: 300);
    await tester.tap(findNode('p0'));
    await tester.pumpAndSettle();
    await _scrollToEnd(tester, pos);
    final at = pos.pixels;
    // Idle time (caret blink, metrics) must not pull the view back to the caret.
    await tester.pump(const Duration(seconds: 3));
    expect(pos.pixels, at);
  });
}
