// Random editing sessions against the real widget: soft-keyboard deltas,
// hardware keys, toolbar actions and taps in any order. After every step the
// document and selection must be structurally sound and nothing may throw; at
// the end, undo-all then redo-all must reproduce both ends exactly.
//
// Wider run: flutter test test/editor_fuzz_test.dart --dart-define=SEEDS=2000
import 'dart:convert';
import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quire/quire.dart';

import 'support/ime.dart';

const _seeds = int.fromEnvironment('SEEDS', defaultValue: 24);
const _firstSeed = int.fromEnvironment('FIRST_SEED');
const _steps = int.fromEnvironment('STEPS', defaultValue: 70);

const _snippets = [
  'a',
  'bc',
  ' ',
  ' ',
  '  ',
  '\n',
  '\n',
  '#',
  '- ',
  '1. ',
  '[] ',
  '> ',
  '```',
  '---',
  '`',
  '[[',
  '😀',
  '👨‍👩‍👧',
  '🇨🇦',
  'é',
  'https://x.io',
  ':smi',
  '| a |',
  '**b**',
  'text\r\nwith crlf',
  'two\nlines',
  '\t',
  '中文',
  'مرحبا',
];

MutableDocument _seedDoc() => MutableDocument(
  nodes: [
    TextNode(id: 'a', text: AttributedText('Hello 😀 world')),
    TextNode(
      id: 'b',
      text: AttributedText('item', [
        AttributionSpan(const Attribution('bold'), 0, 2),
        AttributionSpan(
          const Attribution('link', value: {'url': 'https://a.io'}),
          2,
          4,
        ),
      ]),
      metadata: {'blockType': 'listItemUnordered'},
    ),
    HorizontalRuleNode(id: 'hr'),
    TextNode(
      id: 'c',
      text: AttributedText('task'),
      metadata: {'blockType': 'listItemTask'},
    ),
    TextNode(id: 'd', text: AttributedText('')),
  ],
);

Future<void> _key(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool shift = false,
  bool meta = false,
  bool alt = false,
}) async {
  final held = [
    if (shift) LogicalKeyboardKey.shiftLeft,
    if (meta) LogicalKeyboardKey.metaLeft,
    if (alt) LogicalKeyboardKey.altLeft,
  ];
  for (final k in held) {
    await tester.sendKeyDownEvent(k);
  }
  await tester.sendKeyEvent(key);
  for (final k in held.reversed) {
    await tester.sendKeyUpEvent(k);
  }
}

void main() {
  for (var seed = _firstSeed; seed < _firstSeed + _seeds; seed++) {
    final desktop = seed.isOdd;
    testWidgets(
      'editor fuzz seed $seed (${desktop ? 'macOS' : 'iOS'})',
      (tester) async {
        final rng = Random(seed);
        var clipboard = '';
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard = (call.arguments as Map)['text'] as String;
            }
            if (call.method == 'Clipboard.getData') return {'text': clipboard};
            return null;
          },
        );

        final controller = QuireEditorController(document: _seedDoc());
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  Expanded(child: QuireEditor(controller: controller)),
                  QuireToolbar(controller: controller),
                ],
              ),
            ),
          ),
        );
        final initial = jsonEncode(controller.document.toJson());
        await tester.tap(findNode('a'));
        await tester.pumpAndSettle();

        final log = <String>[];
        String why(Object e) => 'seed $seed: $e\n${log.join('\n')}';

        List<TextNode> texts() => controller.document.nodesInDocumentOrder
            .whereType<TextNode>()
            .toList();
        DocumentPosition position() {
          final all = texts();
          final node = all[rng.nextInt(all.length)];
          var offset = rng.nextInt(node.text.text.length + 1);
          // Whole grapheme clusters only, like a real tap.
          var at = 0;
          for (final g in node.text.text.characters) {
            if (offset > at && offset < at + g.length) offset = at;
            at += g.length;
          }
          return DocumentPosition(node.id, TextNodePosition(offset));
        }

        StackTrace? stack;
        final report = FlutterError.onError!;
        FlutterError.onError = (details) {
          stack ??= details.stack;
          report(details);
        };
        addTearDown(() => FlutterError.onError = report);

        for (var step = 0; step < _steps; step++) {
          if (texts().isEmpty) break;
          final op = rng.nextInt(24);
          String name = 'op $op';
          final focused = tester.testTextInput.hasAnyClients;
          switch (op) {
            case 0 || 1 || 2:
              final s = _snippets[rng.nextInt(_snippets.length)];
              name = 'type ${jsonEncode(s)}';
              if (focused) await typeText(tester, s);
            case 3:
              name = 'soft backspace';
              if (focused) {
                final v = trackedValue(tester);
                if (v.selection.isValid && v.selection.end <= v.text.length) {
                  await backspace(tester);
                }
              }
            case 4:
              final s = [
                'hi there\nmore ',
                '- x\n',
                'ab\b\bcd',
                '## T\nz',
              ][rng.nextInt(4)];
              name = 'batch ${jsonEncode(s)}';
              if (focused && trackedValue(tester).selection.isCollapsed) {
                final v = trackedValue(tester);
                // A batch can only backspace what it typed.
                if (v.selection.baseOffset > 0) await typeBatch(tester, s);
              }
            case 5:
              final p = position();
              name = 'caret ${p.nodeId}';
              controller.requestFocus(p.nodeId);
              controller.changeSelection(DocumentSelection.collapsed(p));
            case 6:
              final a = position(), b = position();
              name = 'select ${a.nodeId}..${b.nodeId}';
              controller.requestFocus(b.nodeId);
              controller.changeSelection(DocumentSelection(base: a, extent: b));
            case 7:
              final key = [
                LogicalKeyboardKey.arrowLeft,
                LogicalKeyboardKey.arrowRight,
                LogicalKeyboardKey.arrowUp,
                LogicalKeyboardKey.arrowDown,
                LogicalKeyboardKey.home,
                LogicalKeyboardKey.end,
              ][rng.nextInt(6)];
              final shift = rng.nextBool();
              final meta = rng.nextInt(4) == 0;
              final alt = !meta && rng.nextInt(4) == 0;
              name = 'key ${key.keyLabel} shift=$shift meta=$meta alt=$alt';
              await _key(tester, key, shift: shift, meta: meta, alt: alt);
            case 8:
              final key = [
                LogicalKeyboardKey.backspace,
                LogicalKeyboardKey.delete,
                LogicalKeyboardKey.enter,
                LogicalKeyboardKey.tab,
              ][rng.nextInt(4)];
              final shift = rng.nextInt(4) == 0;
              final meta = rng.nextInt(5) == 0;
              final alt = !meta && rng.nextInt(5) == 0;
              name = 'key ${key.keyLabel} shift=$shift meta=$meta alt=$alt';
              await _key(tester, key, shift: shift, meta: meta, alt: alt);
            case 9:
              final key = [
                LogicalKeyboardKey.keyA,
                LogicalKeyboardKey.keyC,
                LogicalKeyboardKey.keyX,
                LogicalKeyboardKey.keyV,
                LogicalKeyboardKey.keyB,
                LogicalKeyboardKey.keyD,
                LogicalKeyboardKey.keyZ,
              ][rng.nextInt(7)];
              name = 'cmd ${key.keyLabel}';
              await _key(tester, key, meta: true);
            case 10:
              final i = rng.nextInt(7);
              name = 'style $i';
              [
                controller.toggleBold,
                controller.toggleItalic,
                controller.toggleUnderline,
                controller.toggleStrikethrough,
                controller.toggleCode,
                () => controller.setTextColor('#ff0000'),
                () => controller.setHighlight(null),
              ][i]();
            case 11:
              final type = [
                'paragraph',
                'header1',
                'header2',
                'listItemUnordered',
                'listItemOrdered',
                'listItemTask',
                'blockquote',
                'code',
                'callout',
                'toggleList',
              ][rng.nextInt(10)];
              name = 'block $type';
              controller.setBlockType(type);
            case 12:
              name = 'indent';
              controller.changeIndent(rng.nextBool() ? 1 : -1);
            case 13:
              final i = rng.nextInt(5);
              name = 'insert $i';
              switch (i) {
                case 0:
                  controller.insertTable(rows: 2, columns: 2);
                case 1:
                  controller.insertDivider();
                case 2:
                  controller.insertImage('missing.png');
                case 3:
                  controller.insertEmoji('🎉');
                default:
                  controller.insertLink(url: 'https://q.io', displayText: 'q');
              }
            case 14:
              final i = rng.nextInt(6);
              name = 'table $i';
              [
                controller.insertTableRowBelow,
                controller.deleteTableRow,
                controller.insertTableColumnRight,
                controller.deleteTableColumn,
                controller.mergeWithNextCell,
                controller.splitFocusedCell,
              ][i]();
            case 15:
              final blocks = controller.document.nodes;
              final id = blocks[rng.nextInt(blocks.length)].id;
              final i = rng.nextInt(3);
              name = 'block op $i $id';
              if (i == 0) controller.moveBlock(id, rng.nextBool() ? 1 : -1);
              if (i == 1) controller.duplicateBlock(id);
              if (i == 2) controller.deleteBlock(id);
            case 16:
              name = 'undo';
              controller.undo();
            case 17:
              name = 'redo';
              controller.redo();
            case 18:
              final size = tester.getSize(find.byType(QuireEditor));
              final at = Offset(
                rng.nextDouble() * (size.width - 4) + 2,
                rng.nextDouble() * (size.height - 4) + 2,
              );
              name = 'tap $at';
              await tester.tapAt(
                tester.getTopLeft(find.byType(QuireEditor)) + at,
              );
            case 19:
              final origin = tester.getTopLeft(find.byType(QuireEditor));
              Offset point() =>
                  origin +
                  Offset(rng.nextDouble() * 700, rng.nextDouble() * 400);
              name = 'drag';
              final g = await tester.startGesture(
                point(),
                kind: desktop
                    ? PointerDeviceKind.mouse
                    : PointerDeviceKind.touch,
              );
              await tester.pump(const Duration(milliseconds: 600));
              await g.moveTo(point());
              await tester.pump();
              await g.up();
            case 20:
              final q = ['e', 'task', 'zz', ' '][rng.nextInt(4)];
              name = 'find/replace $q';
              controller.find(q);
              if (rng.nextBool()) controller.replaceCurrent('R');
              if (rng.nextInt(4) == 0) controller.replaceAll(q, q + q);
            case 21:
              name = 'newline';
              controller.insertNewline();
            case 22:
              name = 'toggle node';
              final all = texts();
              final n = all[rng.nextInt(all.length)];
              if (n.blockType == 'listItemTask') {
                controller.toggleTaskChecked(n.id);
              }
              if (n.blockType == 'toggleList') controller.toggleCollapsed(n.id);
            case 23:
              clipboard = [
                '# H\n- a\n- b',
                'plain',
                '| a | b |\n|---|---|\n| 1 | 2 |',
                'x\r\ny',
                '```\ncode\n```\nafter',
                '<details>\n<summary>s</summary>\nin\n</details>',
              ][rng.nextInt(6)];
              name = 'paste ${jsonEncode(clipboard)}';
              await controller.pasteClipboard();
          }
          log.add('$step $name');
          await tester.pump(const Duration(milliseconds: 20));
          // Close any dialog or menu a step opened.
          final navigator = tester.state<NavigatorState>(
            find.byType(Navigator),
          );
          if (navigator.canPop()) {
            navigator.pop();
            await tester.pumpAndSettle();
          }
          final error = tester.takeException();
          if (error != null) fail(why('$error\n$stack'));
          final problems = validateDocument(
            controller.document,
            controller.composer.selection,
          );
          if (problems.isNotEmpty) fail(why(problems));
          for (final n in texts()) {
            if (n.text.text.contains('\n') || n.text.text.contains('\r')) {
              fail(why('line break inside node ${jsonEncode(n.text.text)}'));
            }
            // A lone surrogate is half a character.
            if (utf8.decode(utf8.encode(n.text.text)) != n.text.text) {
              fail(why('broken character in ${jsonEncode(n.text.text)}'));
            }
          }
        }

        await tester.pumpAndSettle(const Duration(milliseconds: 20));
        // A session may end with redos still pending; take those first.
        while (controller.canRedo) {
          controller.redo();
        }
        final end = jsonEncode(controller.document.toJson());
        while (controller.canUndo) {
          controller.undo();
        }
        expect(
          jsonEncode(controller.document.toJson()),
          initial,
          reason: why('undo-all'),
        );
        while (controller.canRedo) {
          controller.redo();
        }
        expect(
          jsonEncode(controller.document.toJson()),
          end,
          reason: why('redo-all'),
        );
        expect(tester.takeException(), isNull, reason: why('after undo/redo'));
        FlutterError.onError = report;
        // Unmount so no blink/hold timer outlives the test.
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      },
      variant: TargetPlatformVariant.only(
        desktop ? TargetPlatform.macOS : TargetPlatform.iOS,
      ),
    );
  }
}
