import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart' hide TableCell, TableRow;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quire/quire.dart';

import 'support/ime.dart';

TextNode _para(String id, String text) =>
    TextNode(id: id, text: AttributedText(text));

TableCell _cell(String id, [String text = '']) =>
    TableCell(nodes: [_para(id, text)]);

TableNode _grid(String id, int rows, int columns) => TableNode(
  id: id,
  rows: List.generate(
    rows,
    (r) => TableRow(
      cells: List.generate(columns, (c) => _cell('${id}_r${r}c$c', 'r${r}c$c')),
    ),
  ),
);

Finder _horizontalScrollView() => find.byWidgetPredicate(
  (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
);

Future<void> _pumpEditor(
  WidgetTester tester,
  QuireEditorController controller,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: QuireEditor(controller: controller)),
    ),
  );
}

void main() {
  testWidgets('a table renders one EditableText per cell', (tester) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 2, 2)]),
    );
    await _pumpEditor(tester, controller);

    expect(findAllNodes, findsNWidgets(4));
  });

  testWidgets('typing in a cell updates that cell\'s node in the model', (
    tester,
  ) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 2, 2)]),
    );
    await _pumpEditor(tester, controller);

    await tester.tap(findNode('t_r0c1'));
    await tester.pumpAndSettle();
    await replaceEntireText(tester, 'edited');
    await tester.pump();

    final table = controller.document.getNodeById('t') as TableNode;
    expect((table.cellAt(0, 1)!.nodes.single as TextNode).text.text, 'edited');
  });

  testWidgets('Tab moves focus to the next cell', (tester) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 2, 2)]),
    );
    await _pumpEditor(tester, controller);

    await tester.tap(findNode('t_r0c0'));
    await tester.pumpAndSettle();
    controller.changeSelection(
      DocumentSelection.collapsed(
        DocumentPosition('t_r0c0', const TextNodePosition(0)),
      ),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    expect(controller.focusedNodeId, 't_r0c1');
    expect(
      controller.composer.selection,
      DocumentSelection.collapsed(
        DocumentPosition('t_r0c1', const TextNodePosition(0)),
      ),
    );
  });

  testWidgets('Tab in the last cell appends a row', (tester) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 1, 1)]),
    );
    await _pumpEditor(tester, controller);

    await tester.tap(findNode('t_r0c0'));
    await tester.pumpAndSettle();
    controller.changeSelection(
      DocumentSelection.collapsed(
        DocumentPosition('t_r0c0', const TextNodePosition(0)),
      ),
    );
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();

    final table = controller.document.getNodeById('t') as TableNode;
    expect(table.gridSize, (2, 1));
    expect(controller.focusedNodeId, isNot('t_r0c0'));
  });

  testWidgets(
    'the toolbar\'s insert-table button inserts a table at the caret',
    (tester) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_para('a', 'hello')]),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                QuireToolbar(controller: controller),
                Expanded(child: QuireEditor(controller: controller)),
              ],
            ),
          ),
        ),
      );

      await tester.tap(findNode('a'));
      await tester.pumpAndSettle();
      controller.changeSelection(
        DocumentSelection.collapsed(
          DocumentPosition('a', const TextNodePosition(5)),
        ),
      );
      await tester.pump();

      // Table now lives in the toolbar's `+` panel, not the bar itself.
      await tester.tap(find.byIcon(Icons.add));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byIcon(Icons.table_chart_outlined),
        100,
        scrollable: find.descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.ensureVisible(find.byIcon(Icons.table_chart_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.table_chart_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Create'));
      await tester.pumpAndSettle();

      expect(controller.document.nodes.whereType<TableNode>().length, 1);
    },
  );

  testWidgets('a merged cell renders once and spans the right width', (
    tester,
  ) async {
    final table = TableNode(
      id: 't',
      rows: [
        TableRow(
          cells: [
            TableCell(nodes: [_para('a', 'A')], colSpan: 2),
          ],
        ),
        TableRow(cells: [_cell('b', 'B'), _cell('c', 'C')]),
      ],
    );
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [table]),
    );
    await _pumpEditor(tester, controller);

    // 3 cells total (one merged spanning row 0, two plain in row 1).
    expect(findAllNodes, findsNWidgets(3));

    final mergedSize = tester.getSize(find.byType(TableGrid));
    final bottomRowCellSize = tester.getSize(findNode('b'));
    // The merged cell's row spans the full table width; a single bottom-row
    // cell is roughly half of it (minus its own padding).
    expect(bottomRowCellSize.width, lessThan(mergedSize.width));
  });

  testWidgets(
    'a table with more columns than fit scrolls horizontally and is wider '
    'than the viewport',
    (tester) async {
      // 10 columns * the 96pt minimum > the ~768pt the default 800pt test
      // surface leaves after the editor's default padding.
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 1, 10)]),
      );
      await _pumpEditor(tester, controller);

      expect(_horizontalScrollView(), findsOneWidget);
      final gridWidth = tester.getSize(find.byType(TableGrid)).width;
      final viewportWidth =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(gridWidth, greaterThan(viewportWidth));
      expect(gridWidth, moreOrLessEquals(10 * TableGrid.defaultMinColumnWidth));
    },
  );

  testWidgets('a table that fits renders with no horizontal Scrollable', (
    tester,
  ) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 1, 2)]),
    );
    await _pumpEditor(tester, controller);

    expect(_horizontalScrollView(), findsNothing);
  });

  testWidgets('the settings button appears once per table and opens the menu', (
    tester,
  ) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 2, 2)]),
    );
    await _pumpEditor(tester, controller);

    expect(find.byTooltip('Table settings'), findsOneWidget);

    await tester.tap(find.byTooltip('Table settings'));
    await tester.pumpAndSettle();

    expect(find.text('Add row'), findsOneWidget);
    expect(find.text('Delete table'), findsOneWidget);
  });

  testWidgets(
    'with the caret outside the table, the menu offers only what needs no '
    'cell',
    (tester) async {
      final controller = QuireEditorController(
        document: MutableDocument(
          nodes: [_para('a', 'hello'), _grid('t', 2, 2)],
        ),
      );
      await _pumpEditor(tester, controller);
      // Nothing focused: focusedNodeId starts out null.

      await tester.tap(find.byTooltip('Table settings'));
      await tester.pumpAndSettle();

      expect(find.text('Delete row'), findsNothing);

      final addRow = tester.widget<PopupMenuItem<VoidCallback>>(
        find.widgetWithText(PopupMenuItem<VoidCallback>, 'Add row'),
      );
      expect(addRow.enabled, isTrue);
    },
  );

  testWidgets(
    'Add row at end adds a row; Delete table (after confirming) removes '
    'the node',
    (tester) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 1, 2)]),
      );
      await _pumpEditor(tester, controller);

      await tester.tap(find.byTooltip('Table settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add row'));
      await tester.pumpAndSettle();

      final table = controller.document.getNodeById('t') as TableNode;
      expect(table.gridSize, (2, 2));

      await tester.tap(find.byTooltip('Table settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete table'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Delete'));
      await tester.pumpAndSettle();

      expect(controller.document.getNodeById('t'), isNull);
    },
  );

  testWidgets(
    'a horizontal drag inside a wide table does not produce a text selection',
    (tester) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 1, 10)]),
      );
      await _pumpEditor(tester, controller);
      expect(_horizontalScrollView(), findsOneWidget);

      final cellCenter = tester.getCenter(findNode('t_r0c0'));
      final gesture = await tester.startGesture(
        cellCenter,
        kind: PointerDeviceKind.touch,
      );
      // Move immediately (well within the 500ms touch-hold that would
      // promote this into a selection drag) — this must read as a scroll.
      await gesture.moveBy(const Offset(-200, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(const Offset(-200, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.up();
      await tester.pumpAndSettle();

      // A scroll must not turn into a cross-cell *range* selection. A caret
      // is only placed on pointer-up when the finger didn't move, so a
      // scroll legitimately leaves no selection at all — either way there is
      // no range.
      final selection = controller.composer.selection;
      expect(selection == null || selection.isCollapsed, isTrue);
    },
  );

  testWidgets('a cell grows its row when its text gets longer', (tester) async {
    final controller = QuireEditorController(
      document: MutableDocument(nodes: [_grid('t', 2, 2)]),
    );
    await _pumpEditor(tester, controller);
    final tableBox = find.byType(TableGrid);
    final before = tester.getSize(tableBox).height;

    await tester.tap(findNode('t_r0c0'));
    await tester.pumpAndSettle();
    await replaceEntireText(tester, List.filled(40, 'word').join(' '));
    await tester.pumpAndSettle();

    expect(tester.getSize(tableBox).height, greaterThan(before));
    expect(
      tester.getBottomLeft(findNode('t_r0c0')).dy,
      lessThanOrEqualTo(tester.getBottomLeft(tableBox).dy),
    );
  });

  group('regressions', () {
    String? caretNode(QuireEditorController c) =>
        c.composer.selection?.extent.nodeId;

    testWidgets('a mouse click in a cell\'s empty area puts the caret there', (
      tester,
    ) async {
      final table = _grid('t', 2, 3);
      // A tall first cell makes the row taller than the other cells' text.
      (table.cellAt(0, 0)!.nodes.single as TextNode).text = AttributedText(
        'one\ntwo\nthree\nfour',
      );
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [table]),
      );
      await _pumpEditor(tester, controller);

      final cell = tester.getRect(findNode('t_r0c2'));
      // Bottom of the row, below the short cell's only line.
      final grid = tester.getRect(find.byType(TableGrid));
      await tester.tapAt(
        Offset(cell.right - 4, grid.top + 60),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(caretNode(controller), 't_r0c2');

      // Right of a short cell's text, on its line.
      await tester.tapAt(
        Offset(
          tester.getRect(findNode('t_r1c1')).right - 2,
          tester.getCenter(findNode('t_r1c1')).dy,
        ),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(caretNode(controller), 't_r1c1');
    });

    testWidgets('opening the table menu keeps the caret in its cell', (
      tester,
    ) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 2, 3)]),
      );
      await _pumpEditor(tester, controller);
      await tester.tap(findNode('t_r0c1'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Table settings'));
      await tester.pumpAndSettle();
      expect(caretNode(controller), 't_r0c1');
      expect(find.text('COLUMN 2'), findsOneWidget);

      await tester.tap(find.text('Insert left'));
      await tester.pumpAndSettle();
      expect((controller.document.getNodeById('t') as TableNode).gridSize, (
        2,
        4,
      ));
    });

    testWidgets('deleting a row leaves the caret in the table', (tester) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 3, 2)]),
      );
      await _pumpEditor(tester, controller);
      await tester.tap(findNode('t_r1c1'));
      await tester.pumpAndSettle();

      controller.deleteTableRow();
      await tester.pumpAndSettle();
      expect(caretNode(controller), 't_r2c1');
      expect(controller.focusedTableCell?.row, 1);
    });

    test('merge right on an already-merged cell takes the next column', () {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 2, 3)]),
      )..requestFocus('t_r0c0');
      controller.mergeWithNextCell();
      controller.mergeWithNextCell();
      final table = controller.document.getNodeById('t') as TableNode;
      expect(table.cellAt(0, 0)!.colSpan, 3);
      expect(controller.canMergeFocusedCellRight, isFalse);

      // Merging down a 3-wide cell needs a row whose cells line up: they do.
      expect(controller.canMergeFocusedCellDown, isTrue);
      controller.mergeWithCellBelow();
      expect(table.cellAt(0, 0)!.rowSpan, 2);
      expect(table.cellAt(0, 0)!.colSpan, 3);
    });

    test('a merge that would leave a ragged cell is not offered', () {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 2, 3)]),
      )..requestFocus('t_r0c1');
      controller.mergeWithCellBelow(); // (0,1) spans 2 rows
      controller.requestFocus('t_r0c0');
      // (0,0) is one row tall; its right neighbour is two — not a rectangle.
      expect(controller.canMergeFocusedCellRight, isFalse);
    });

    testWidgets('the menu still targets the caret\'s cell after focus left', (
      tester,
    ) async {
      final controller = QuireEditorController(
        document: MutableDocument(nodes: [_grid('t', 2, 2)]),
      );
      await _pumpEditor(tester, controller);
      await tester.tap(findNode('t_r1c1'));
      await tester.pumpAndSettle();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Table settings'));
      await tester.pumpAndSettle();
      expect(find.text('ROW 2'), findsOneWidget);
      expect(find.text('COLUMN 2'), findsOneWidget);
    });
  });
}
