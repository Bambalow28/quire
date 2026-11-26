import 'package:flutter/material.dart' hide TableCell, TableRow;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quire/quire.dart';

import 'support/ime.dart';

QuireEditorController _controller(List<DocumentNode> nodes) =>
    QuireEditorController(document: MutableDocument(nodes: nodes));

TextNode _text(String id, String text) =>
    TextNode(id: id, text: AttributedText(text));

Future<void> _pump(WidgetTester tester, QuireEditorController c) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: QuireEditor(controller: c)),
    ),
  );
}

Future<void> _caret(
  WidgetTester tester,
  QuireEditorController c,
  String id,
  int offset,
) async {
  c.requestFocus(id);
  c.changeSelection(
    DocumentSelection.collapsed(DocumentPosition(id, TextNodePosition(offset))),
  );
  await tester.pumpAndSettle();
}

Future<void> _key(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  LogicalKeyboardKey? modifier,
}) async {
  if (modifier != null) await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  if (modifier != null) await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

List<String> _lines(QuireEditorController c) => [
  for (final n in c.document.nodes)
    if (n is TextNode) n.text.text else n.runtimeType.toString(),
];

void _expectCaret(QuireEditorController c, String id, int offset) {
  expect(
    c.composer.selection?.extent,
    DocumentPosition(id, TextNodePosition(offset)),
  );
}

const _desktop = TargetPlatformVariant(<TargetPlatform>{TargetPlatform.macOS});

void main() {
  testWidgets('pasted CRLF text becomes separate lines with no stray \\r', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? {'text': 'one\r\ntwo\rthree'}
          : null,
    );
    final c = _controller([_text('a', '')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 0);
    await c.pasteClipboard();
    await tester.pumpAndSettle();
    expect(_lines(c), ['one', 'two', 'three']);
  });

  testWidgets('inserting after undo removed the focused line does not throw', (
    tester,
  ) async {
    final c = _controller([_text('a', 'hi')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 2);
    c.insertNewline();
    c.undo();
    c.insertDivider();
    c.undo();
    c.insertImage('x.png');
    c.undo();
    c.insertTable(rows: 1, columns: 1);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(validateDocument(c.document, c.composer.selection), isEmpty);
  });

  testWidgets('a table pasted into a cell lands after it, not inside it', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? {'text': '| a | b |\n|---|---|\n| 1 | 2 |'}
          : null,
    );
    final c = _controller([_text('a', '')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 0);
    c.insertTable(rows: 1, columns: 1);
    await tester.pumpAndSettle();
    await c.pasteClipboard();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final tables = c.document.nodes.whereType<TableNode>().toList();
    expect(tables, hasLength(2));
    expect(c.document.nodesInDocumentOrder.whereType<TableNode>(), tables);
  });

  testWidgets('a stored table nested in a cell still opens', (tester) async {
    final inner = TableNode(
      id: 'inner',
      rows: [
        TableRow(
          cells: [
            TableCell(nodes: [_text('deep', 'deep')]),
          ],
        ),
      ],
    );
    final c = _controller([
      TableNode(
        id: 'outer',
        rows: [
          TableRow(
            cells: [
              TableCell(nodes: [inner]),
            ],
          ),
        ],
      ),
    ]);
    await _pump(tester, c);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(findNode('deep'), findsOneWidget);
  });

  testWidgets('a connection the system closes drops focus; a tap reattaches', (
    tester,
  ) async {
    final c = _controller([_text('a', 'hello')]);
    await _pump(tester, c);
    await tester.tap(findNode('a'));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isTrue);

    tester.testTextInput.closeConnection();
    await tester.pumpAndSettle();
    expect(c.focusedNodeId, isNull);

    tester.testTextInput.log.clear();
    await tester.tapAt(tester.getCenter(findNode('a')) + const Offset(60, 0));
    await tester.pumpAndSettle();
    expect(
      tester.testTextInput.log.map((m) => m.method),
      containsAll(['TextInput.setClient', 'TextInput.show']),
    );
  });

  testWidgets('swapping the controller shows and edits the new document', (
    tester,
  ) async {
    final first = _controller([_text('a', 'old')]);
    await _pump(tester, first);
    await _caret(tester, first, 'a', 3);
    final second = _controller([_text('z', 'new')]);
    await _pump(tester, second);
    await tester.pumpAndSettle();
    expect(findNode('z'), findsOneWidget);
    expect(findNode('a'), findsNothing);
    await _caret(tester, second, 'z', 3);
    await typeText(tester, '!');
    expect(_lines(second), ['new!']);
    expect(_lines(first), ['old']);
  });

  testWidgets('shift+arrow keeps selecting across a line boundary', (
    tester,
  ) async {
    final c = _controller([_text('a', 'ab'), _text('b', 'cd')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 2);
    await _key(
      tester,
      LogicalKeyboardKey.arrowRight,
      modifier: LogicalKeyboardKey.shiftLeft,
    );
    expect(
      c.composer.selection!.base,
      DocumentPosition('a', const TextNodePosition(2)),
    );
    _expectCaret(c, 'b', 0);
  }, variant: _desktop);

  testWidgets('a plain arrow collapses a selection to that end', (
    tester,
  ) async {
    final c = _controller([_text('a', 'hello'), _text('b', 'world')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 1);
    // Selected backwards: base after extent.
    c.changeSelection(
      DocumentSelection(
        base: DocumentPosition('b', const TextNodePosition(3)),
        extent: DocumentPosition('a', const TextNodePosition(1)),
      ),
    );
    await _key(tester, LogicalKeyboardKey.arrowRight);
    _expectCaret(c, 'b', 3);
    expect(c.composer.selection!.isCollapsed, isTrue);
  }, variant: _desktop);

  testWidgets('Delete removes forward, joins lines and removes a divider', (
    tester,
  ) async {
    final c = _controller([
      _text('a', 'a👨‍👩‍👧b'),
      _text('b', 'c'),
      HorizontalRuleNode(id: 'hr'),
      _text('d', 'd'),
    ]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 1);
    await _key(tester, LogicalKeyboardKey.delete);
    expect(_lines(c).first, 'ab');
    await _caret(tester, c, 'a', 2);
    await _key(tester, LogicalKeyboardKey.delete);
    expect(_lines(c), ['abc', 'HorizontalRuleNode', 'd']);
    await _caret(tester, c, 'a', 3);
    await _key(tester, LogicalKeyboardKey.delete);
    expect(_lines(c), ['abc', 'd']);
  }, variant: _desktop);

  testWidgets('word-wise movement and deletion, and Home/End', (tester) async {
    final c = _controller([_text('a', 'one two, three')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 0);
    const alt = LogicalKeyboardKey.altLeft;
    await _key(tester, LogicalKeyboardKey.arrowRight, modifier: alt);
    _expectCaret(c, 'a', 3);
    await _key(tester, LogicalKeyboardKey.arrowRight, modifier: alt);
    _expectCaret(c, 'a', 7);
    await _key(tester, LogicalKeyboardKey.arrowLeft, modifier: alt);
    _expectCaret(c, 'a', 4);
    await _key(tester, LogicalKeyboardKey.end);
    _expectCaret(c, 'a', 14);
    await _key(tester, LogicalKeyboardKey.backspace, modifier: alt);
    expect(_lines(c), ['one two, ']);
    await _key(tester, LogicalKeyboardKey.home);
    _expectCaret(c, 'a', 0);
    await _key(tester, LogicalKeyboardKey.delete, modifier: alt);
    expect(_lines(c), [' two, ']);
  }, variant: _desktop);

  testWidgets('word delete never splits an emoji', (tester) async {
    final c = _controller([_text('a', 'a ❤️')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 4);
    await _key(
      tester,
      LogicalKeyboardKey.backspace,
      modifier: LogicalKeyboardKey.altLeft,
    );
    expect(_lines(c), ['']);
  }, variant: _desktop);

  testWidgets('End stays on a wrapped line', (tester) async {
    final c = _controller([_text('a', 'word ' * 60)]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 0);
    await _key(tester, LogicalKeyboardKey.end);
    final end = c.composer.selection!.extent.nodePosition as TextNodePosition;
    expect(end.offset, greaterThan(0));
    expect(end.offset, lessThan(300));
    // Home from there returns to the start of that same first line.
    await _key(tester, LogicalKeyboardKey.home);
    _expectCaret(c, 'a', 0);
  }, variant: _desktop);

  testWidgets('arrows collapse a selection that ends on a divider', (
    tester,
  ) async {
    final c = _controller([_text('a', 'hi'), HorizontalRuleNode(id: 'hr')]);
    await _pump(tester, c);
    await _caret(tester, c, 'a', 0);
    c.selectAll();
    await _key(tester, LogicalKeyboardKey.arrowLeft);
    _expectCaret(c, 'a', 0);
    expect(c.composer.selection!.isCollapsed, isTrue);
  }, variant: _desktop);

  testWidgets('Delete leaves a collapsed toggle\'s hidden lines alone', (
    tester,
  ) async {
    final c = _controller([
      TextNode(
        id: 't',
        text: AttributedText('head'),
        metadata: {'blockType': 'toggleList', 'collapsed': true},
      ),
      TextNode(
        id: 'k',
        text: AttributedText('hidden'),
        metadata: {'indent': 1},
      ),
    ]);
    await _pump(tester, c);
    await _caret(tester, c, 't', 4);
    await _key(tester, LogicalKeyboardKey.delete);
    expect(_lines(c), ['head', 'hidden']);
  }, variant: _desktop);
}
