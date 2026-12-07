import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quire/quire.dart';

import 'support/ime.dart';

void main() {
  testWidgets('the caret hides when the editor loses focus', (tester) async {
    final controller = QuireEditorController(
      document: MutableDocument(
        nodes: [TextNode(id: 'a', text: AttributedText('hello'))],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: QuireEditor(controller: controller)),
      ),
    );
    final caret = find.byKey(const ValueKey('quire-caret'));

    await tester.tap(findNode('a'));
    await tester.pumpAndSettle();
    expect(caret, findsOneWidget);

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.pump();
    expect(caret, findsNothing);
    expect(controller.composer.selection, isNotNull);
  });
}
