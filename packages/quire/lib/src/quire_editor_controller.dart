import 'dart:async';
import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:quire_core/quire_core.dart';
import 'package:quire_markdown/quire_markdown.dart';

import 'note_links.dart';

const _boldAttribution = Attribution('bold');
const _italicAttribution = Attribution('italic');
const _underlineAttribution = Attribution('underline');
const _strikethroughAttribution = Attribution('strikethrough');
const _codeAttribution = Attribution('code');

// Markdown block shortcuts typed at the start of a paragraph.
//
// Anchored on both ends so a prefix only matches when it's *everything*
// typed on the line so far — never mid-text.
final _mdUnordered = RegExp(r'^[-*]$');
final _mdOrdered = RegExp(r'^\d+\.$');
final _mdTaskChecked = RegExp(r'^(?:-\s)?\[[xX]\]$');
final _mdTaskUnchecked = RegExp(r'^(?:-\s)?\[\s?\]$');
final _mdHeader = RegExp(r'^#{1,6}$');
final _mdBlockquote = RegExp(r'^>$');
// An optional language straight after the fence (```dart) names the block's
// language.
final _mdCode = RegExp(r'^```([A-Za-z0-9+#-]*)$');

// Auto-linking a typed URL.
//
// Trailing punctuation that reads as sentence punctuation rather than part
// of the address, stripped off the token before linking it.
final _urlTrailingPunct = RegExp(r'''[.,;:!?)"']+$''');
final _whitespace = RegExp(r'\s');

/// A single find match: the range `[start, end)` of a query hit within one
/// [TextNode]'s text.
typedef FindMatch = ({String nodeId, int start, int end});

/// Owns the document/composer/editor/history and is the single place the
/// widget layer talks to the model. Every mutation goes through
/// [EditHistory.execute] (never the document directly), so undo/redo stay
/// correct.
class QuireEditorController extends ChangeNotifier implements EditListener {
  QuireEditorController({
    MutableDocument? document,
    this.copyAsMarkdown = false,
    this.noteLinks,
  }) : document = document ?? MutableDocument(),
       composer = DocumentComposer() {
    editor = Editor(
      this.document,
      composer,
      requestHandlers: [...defaultRequestHandlers, historyRequestHandler],
    );
    history = EditHistory(editor);
    editor.addListener(this);
  }

  final MutableDocument document;
  final DocumentComposer composer;

  /// Put Markdown on the system clipboard instead of bare text, so pasting
  /// into another app (Notion, Obsidian, a chat box) keeps headings, lists
  /// and emphasis. Costs literal `**` and `#` marks where the destination
  /// does not parse Markdown, hence off by default.
  final bool copyAsMarkdown;

  /// How the editor reaches the host's other notes; `null` turns the `[[`
  /// picker, the toolbar's "Link to note" row and note-link taps off.
  final QuireNoteLinks? noteLinks;

  /// Set by the editor widget: opens the note picker. [bracketsNodeId] and
  /// [bracketsStart] locate the `[[` the user typed (to be replaced by the
  /// link); both null when the picker was asked for explicitly.
  void Function(String? bracketsNodeId, int? bracketsStart)? onNoteLinkRequest;
  late final Editor editor;
  late final EditHistory history;

  String? _focusedNodeId;
  String? get focusedNodeId => _focusedNodeId;

  /// Whether an unfocused editor hides its caret — true by default, so
  /// clicking away leaves no faint bar behind. Only the +/emoji panel clears
  /// it while open (focus leaves for the panel, but the dimmed ghost still
  /// marks where an insert will land); real focus returning sets it again.
  bool _hideGhostCaret = true;
  bool get hideGhostCaret => _hideGhostCaret;
  set hideGhostCaret(bool value) {
    if (_hideGhostCaret == value) return;
    _hideGhostCaret = value;
    notifyListeners();
  }

  int _focusRequest = 0;

  /// Bumped by [requestFocus]. The editor watches this rather than
  /// [focusedNodeId] so that asking for the caret in the node it already
  /// believes is focused still works — focus may have moved to a field
  /// outside the editor (a title box, say) since it last looked.
  int get focusRequest => _focusRequest;

  /// Reports that [nodeId]'s field has taken focus. This is bookkeeping, not
  /// a request — use [requestFocus] to actually move the caret.
  void focusNode(String nodeId) {
    if (_focusedNodeId == nodeId) return;
    _focusedNodeId = nodeId;
    notifyListeners();
  }

  /// Asks the editor to put focus in [nodeId], even if that is already
  /// [focusedNodeId].
  void requestFocus(String nodeId) {
    _focusedNodeId = nodeId;
    _focusRequest++;
    notifyListeners();
  }

  /// Clears [focusedNodeId] if it's still [nodeId] — called once the widget
  /// layer confirms focus genuinely left the editor (not just moved between
  /// two of its own nodes, and not the toolbar's own momentary unfocus while
  /// it swaps in its panel), so a later tap starts from a clean state.
  void clearFocusIfCurrent(String nodeId) {
    if (_focusedNodeId != nodeId) return;
    _focusedNodeId = null;
    notifyListeners();
  }

  @override
  void onEdit(List<EditEvent> events) {
    // Undo, merges and shortcuts can remove the focused node; anything that
    // anchors on it (inserting an image or divider) must follow the caret.
    final id = _focusedNodeId;
    if (id != null && document.getNodeById(id) == null) {
      _focusedNodeId = composer.selection?.extent.nodeId;
    }
    notifyListeners();
  }

  // Guards the scheduleMicrotask callbacks in [replaceText] (markdown/
  // auto-link shortcuts) against running after this controller is gone.
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    editor.removeListener(this);
    super.dispose();
  }

  // --- Toolbar actions ----------------------------------------------------

  void toggleBold() => _toggle(_boldAttribution);
  void toggleItalic() => _toggle(_italicAttribution);
  void toggleUnderline() => _toggle(_underlineAttribution);
  void toggleStrikethrough() => _toggle(_strikethroughAttribution);
  void toggleCode() => _toggle(_codeAttribution);

  /// Sets the selection's text colour (or arms it for the next characters
  /// when collapsed) to [hex] — `#RRGGBB` or `AARRGGBB` — or clears it with
  /// null. Names the colour rather than toggling, so choosing the colour
  /// already there keeps it.
  void setTextColor(String? hex) => _set('color', hex);
  void setHighlight(String? hex) => _set('backgroundColor', hex);

  String? get activeTextColor => _activeHex('color');
  String? get activeHighlight => _activeHex('backgroundColor');

  String? _activeHex(String name) {
    for (final a in activeAttributions) {
      if (a.name == name) return a.value['hex'] as String?;
    }
    return null;
  }

  void _set(String name, String? hex) {
    final selection = composer.selection;
    if (selection == null) return;
    final request = SetAttributionRequest(
      name,
      hex == null ? null : {'hex': hex},
    );
    // Same split as [_toggle]: arming the caret isn't an undoable edit.
    if (selection.isCollapsed) {
      editor.execute([request]);
    } else {
      history.execute([request]);
    }
  }

  void toggleTaskChecked(String nodeId) =>
      history.execute([ToggleTaskCheckedRequest(nodeId)]);

  void toggleCollapsed(String nodeId) =>
      history.execute([ToggleCollapsedRequest(nodeId)]);

  /// Inserts an empty paragraph right after [toggleNodeId], indented one
  /// level deeper, and returns its id — what tapping an empty toggle's
  /// "Empty toggle" hint does, so a toggle with no content yet doesn't
  /// require pressing Enter on its title first to get content into it.
  ///
  /// Doesn't focus the new node itself — the tap that calls this also
  /// reaches the editor's own document-level pointer handling (a `Listener`
  /// sees every pointer event regardless of gesture-arena/widget-tree
  /// nesting), which requests focus on whatever node it resolves the tap
  /// nearest to; doing it here too just races that and sometimes loses.
  /// The caller defers its own focus request a frame to reliably go last.
  String addToggleContent(String toggleNodeId) {
    final toggle = document.getNodeById(toggleNodeId);
    if (toggle is! TextNode) return toggleNodeId;
    final newNode = TextNode(
      id: generateNodeId(),
      text: AttributedText(''),
      metadata: {'indent': toggle.indent + 1},
    );
    history.execute([InsertNodeRequest(newNode, afterNodeId: toggleNodeId)]);
    return newNode.id;
  }

  /// Inserts [displayText] carrying a `'link'` attribution pointing at
  /// [url], replacing the current selection if there is one. The toolbar's
  /// Link button and paste's URL-detection both route through this — it's
  /// the one path that needs to force a specific attribution rather than
  /// insert with whatever the composer is already composing in.
  void insertLink({required String url, required String displayText}) {
    if (displayText.isEmpty) return;
    final selection = composer.selection;
    if (selection == null) return;
    if (!selection.isCollapsed) deleteSelection();

    final position = composer.selection?.extent;
    if (position == null) return;
    if (position.nodePosition is! TextNodePosition) return;
    history.execute([
      InsertTextRequest(position, displayText, {
        Attribution('link', value: {'url': url}),
      }),
    ]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Inserts [emoji] at the caret carrying a `'largeEmoji'` attribution, so
  /// it renders bigger than the surrounding text (see
  /// `NodeTextController._applyAttribution`) — a picked emoji reads as
  /// content, not a tiny glyph lost in the line. Doesn't request focus back:
  /// the emoji panel stays open (inline, not a modal) for further picks, the
  /// same reasoning as [replaceSelectionWithText]'s `requestFocusAfter`.
  void insertEmoji(String emoji) {
    if (emoji.isEmpty) return;
    final selection = composer.selection;
    if (selection == null) return;
    if (!selection.isCollapsed) deleteSelection();

    final position = composer.selection?.extent;
    if (position == null) return;
    if (position.nodePosition is! TextNodePosition) return;
    history.execute([
      InsertTextRequest(position, emoji, {const Attribution('largeEmoji')}),
    ]);
  }

  /// The grapheme cluster ending at [offset] in [nodeId]'s text, if it
  /// carries the `'largeEmoji'` attribution — i.e. backspacing at [offset]
  /// would land on a picked emoji. A plain single-character backspace deletes
  /// by UTF-16 code unit, which would split a surrogate pair or ZWJ sequence
  /// in half instead of removing the whole emoji; callers use this to detect
  /// that case and delete the full grapheme in one step instead.
  String? _emojiGraphemeBefore(String nodeId, int offset) {
    if (offset <= 0) return null;
    final node = document.getNodeById(nodeId);
    if (node is! TextNode) return null;
    final chars = node.text.text.substring(0, offset).characters;
    if (chars.isEmpty) return null;
    final grapheme = chars.last;
    final start = offset - grapheme.length;
    return node.text.hasAttributionThroughout(
          const Attribution('largeEmoji'),
          start,
          offset,
        )
        ? grapheme
        : null;
  }

  /// Whether backspacing at [offset] in [nodeId] would hit a picked emoji —
  /// see [_emojiGraphemeBefore].
  bool isEmojiBefore(String nodeId, int offset) =>
      _emojiGraphemeBefore(nodeId, offset) != null;

  /// Deletes the whole emoji grapheme ending at [offset] in [nodeId] as one
  /// step, rather than letting native backspace delete part of it.
  void deleteEmojiBefore(String nodeId, int offset) {
    final grapheme = _emojiGraphemeBefore(nodeId, offset);
    if (grapheme == null) return;
    replaceText(
      nodeId: nodeId,
      start: offset - grapheme.length,
      end: offset,
      insertedText: '',
    );
    requestFocus(nodeId);
  }

  /// What a physical Backspace key press does at the caret — deletes the
  /// current selection, merges into the previous node at offset 0, deletes
  /// a picked emoji whole (see [deleteEmojiBefore]), or else deletes one
  /// grapheme cluster. The emoji panel's own Backspace button (see
  /// `quire_toolbar.dart`'s `_EmojiActionBar`) needs this: it replaces the
  /// keyboard entirely while the panel is open, so there is no physical or
  /// soft-keyboard backspace key to press.
  void backspaceAtCaret() {
    final selection = composer.selection;
    if (selection == null) return;
    if (!selection.isCollapsed) {
      deleteSelection();
      return;
    }
    final position = selection.extent;
    final nodePosition = position.nodePosition;
    if (nodePosition is! TextNodePosition) return;
    final offset = nodePosition.offset;
    if (offset == 0) {
      mergeWithPrevious(position.nodeId);
      return;
    }
    final node = document.getNodeById(position.nodeId);
    if (node is! TextNode) return;
    if (isEmojiBefore(position.nodeId, offset)) {
      deleteEmojiBefore(position.nodeId, offset);
      return;
    }
    final grapheme = node.text.text.substring(0, offset).characters.last;
    replaceText(
      nodeId: position.nodeId,
      start: offset - grapheme.length,
      end: offset,
      insertedText: '',
    );
    requestFocus(position.nodeId);
  }

  /// The Delete key: removes the selection, the character after the caret, or
  /// at the end of a line joins the next one (a following image or divider is
  /// deleted). Never reaches into or out of a table cell.
  void deleteForwardAtCaret() {
    final selection = composer.selection;
    if (selection == null) return;
    if (!selection.isCollapsed) {
      deleteSelection();
      return;
    }
    final position = selection.extent;
    final at = position.nodePosition;
    final node = document.getNodeById(position.nodeId);
    if (at is! TextNodePosition || node is! TextNode) return;
    if (at.offset < node.text.text.length) {
      final grapheme = node.text.text.substring(at.offset).characters.first;
      replaceText(
        nodeId: node.id,
        start: at.offset,
        end: at.offset + grapheme.length,
        insertedText: '',
      );
      return;
    }
    final next = document.getNodeAfterInContainer(node.id);
    // Joining a line folded away under this toggle would surprise the user.
    if (next != null &&
        node.blockType == 'toggleList' &&
        node.isCollapsed &&
        next.indent > node.indent) {
      return;
    }
    if (next is TextNode) {
      history.transaction(() {
        history.execute([
          ChangeSelectionRequest(
            DocumentSelection(
              base: position,
              extent: DocumentPosition(next.id, const TextNodePosition(0)),
            ),
          ),
          DeleteSelectionRequest(),
        ]);
      });
    } else if (next is ImageNode || next is HorizontalRuleNode) {
      history.execute([DeleteNodeRequest(next!.id)]);
    }
  }

  /// Inserts an [ImageNode] right after the currently-focused node (or at
  /// the document end if nothing is focused).
  void insertImage(String url) {
    history.execute([
      InsertNodeRequest(
        ImageNode(id: generateNodeId(), url: url),
        afterNodeId: _focusedNodeId ?? document.nodes.lastOrNull?.id,
      ),
    ]);
    // InsertNodeRequest already parks the selection in the paragraph right
    // after the image — requestFocus (not just focusNode) so the caret
    // actually shows there instead of leaving the user unsure where the
    // next thing they type will land.
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Inserts a [HorizontalRuleNode] after the focused node, caret in the
  /// paragraph after it (same as [insertImage]).
  void insertDivider() {
    history.execute([
      InsertNodeRequest(
        HorizontalRuleNode(id: generateNodeId()),
        afterNodeId: _focusedNodeId ?? document.nodes.lastOrNull?.id,
      ),
    ]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  void _toggle(Attribution attribution) {
    final selection = composer.selection;
    if (selection == null) return;
    // A collapsed selection only arms `composingAttributions`, which isn't
    // part of the document snapshot — routing it through `history` would
    // record an undo step that visibly does nothing.
    if (selection.isCollapsed) {
      editor.execute([ToggleAttributionRequest(attribution)]);
    } else {
      history.execute([ToggleAttributionRequest(attribution)]);
    }
  }

  /// Whether the focused node already carries [blockType] — what makes a
  /// toolbar button light up. [setBlockType] toggles on the same condition,
  /// so "lit" and "pressing this turns it off" can't drift apart.
  /// Over several lines a list type is lit only when every line already is
  /// one, so pressing it fills in the rest instead of clearing them all; a
  /// toggle/callout is judged by its title, the first line.
  bool isBlockType(String blockType) {
    final selection = composer.selection;
    if (selection == null ||
        selection.isCollapsed ||
        blockType == 'callout' ||
        blockType == 'toggleList') {
      return focusedTextNode?.blockType == blockType;
    }
    final (start, end) = selection.normalize(document);
    final from = document.getNodeIndexById(start.nodeId);
    final to = document.getNodeIndexById(end.nodeId);
    final nodes = [
      for (var i = from; i <= to; i++) document.getNodeAt(i),
    ].whereType<TextNode>();
    return nodes.isNotEmpty && nodes.every((n) => n.blockType == blockType);
  }

  /// Sets [blockType] outright. For a control that *names* the state it wants
  /// — the text-size menu — where pressing the current choice again should do
  /// nothing rather than undo it.
  void applyBlockType(String blockType) {
    if (composer.selection == null) return;
    history.execute([ChangeBlockTypeRequest(blockType)]);
  }

  /// Applies [blockType] to the selection, or reverts it to a plain paragraph
  /// when it's already active — pressing a lit block button turns it off.
  /// Insertions (image, table) aren't toggles and don't come through here.
  void setBlockType(String blockType) =>
      applyBlockType(isBlockType(blockType) ? 'paragraph' : blockType);

  void changeIndent(int delta) {
    if (composer.selection == null) return;
    history.execute([ChangeIndentRequest(delta)]);
  }

  /// Desktop Tab / Shift+Tab: indents (or outdents) every selected block.
  /// Inside a code block with a caret it types two spaces instead.
  void indentWithTab({bool outdent = false}) {
    final selection = composer.selection;
    if (selection == null) return;
    final node = document.getNodeById(selection.extent.nodeId);
    if (!outdent &&
        selection.isCollapsed &&
        node is TextNode &&
        node.blockType == 'code') {
      replaceSelectionWithText('  ');
      return;
    }
    history.execute([ChangeIndentRequest(outdent ? -1 : 1, nestLists: true)]);
  }

  /// Whether the focused node's alignment is already [align] — what makes an
  /// alignment button light up, mirroring [isBlockType].
  bool isTextAlign(String align) => focusedTextNode?.textAlign == align;

  void changeTextAlign(String align) {
    if (composer.selection == null) return;
    history.execute([ChangeTextAlignRequest(align)]);
  }

  void changeLineSpacing(double spacing) {
    if (composer.selection == null) return;
    history.execute([ChangeLineSpacingRequest(spacing)]);
  }

  void undo() {
    history.undo();
    _focusFollowsCaret();
  }

  void redo() {
    history.redo();
    _focusFollowsCaret();
  }

  /// A restored snapshot moves the caret; focus (without raising the
  /// keyboard) has to move with it.
  void _focusFollowsCaret() {
    final id = composer.selection?.extent.nodeId;
    if (_focusedNodeId != null && id != null) focusNode(id);
  }

  bool get canUndo => history.canUndo;
  bool get canRedo => history.canRedo;

  /// The attributions active for the current selection: `composingAttributions`
  /// when collapsed, or every attribution that covers the whole (single-node)
  /// selection range otherwise.
  Set<Attribution> get activeAttributions {
    final selection = composer.selection;
    if (selection == null) return const {};
    if (selection.isCollapsed) return composer.composingAttributions;

    final node = document.getNodeById(selection.extent.nodeId);
    if (node is! TextNode) return const {};
    final basePos = selection.base.nodePosition;
    final extentPos = selection.extent.nodePosition;
    if (basePos is! TextNodePosition || extentPos is! TextNodePosition) {
      return const {};
    }
    final lo = basePos.offset < extentPos.offset
        ? basePos.offset
        : extentPos.offset;
    final hi = basePos.offset < extentPos.offset
        ? extentPos.offset
        : basePos.offset;

    final candidates = node.text.spans.map((s) => s.attribution).toSet();
    return candidates
        .where((a) => node.text.hasAttributionThroughout(a, lo, hi))
        .toSet();
  }

  TextNode? get focusedTextNode {
    final id = _focusedNodeId;
    if (id == null) return null;
    final node = document.getNodeById(id);
    return node is TextNode ? node : null;
  }

  // --- Requests used by the editor widget's node syncing -------------------

  void insertNewline() {
    // Enter over a selection replaces it, as typing does.
    if (composer.selection?.isCollapsed == false) {
      history.transaction(() {
        deleteSelection();
        insertNewline();
      });
      return;
    }
    // A bare URL followed by Enter gets auto-linked, same as by a space
    // (see [replaceText]). Its own undo step, before the newline's.
    final selection = composer.selection;
    final nodePosition = selection?.extent.nodePosition;
    if (selection != null &&
        selection.isCollapsed &&
        nodePosition is TextNodePosition) {
      _maybeAutoLinkUrlBefore(selection.extent.nodeId, nodePosition.offset);
    }
    history.execute([InsertNewlineRequest()]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  void mergeWithPrevious(String nodeId) {
    history.execute([MergeWithPreviousNodeRequest(nodeId)]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  void changeSelection(DocumentSelection? selection) {
    history.execute([ChangeSelectionRequest(selection)]);
  }

  // --- Table navigation/toolbar actions -------------------------------

  /// The table cell the caret currently sits in, as grid coordinates
  /// (resolving spans) — `null` when the caret isn't inside a table. Drives
  /// which table-editing buttons the toolbar shows.
  ({TableNode table, int row, int column})? get focusedTableCell {
    final id = _focusedNodeId;
    if (id == null) return null;
    for (final node in document.nodes) {
      if (node is! TableNode) continue;
      final grid = node.grid;
      for (var r = 0; r < grid.length; r++) {
        for (var c = 0; c < grid[r].length; c++) {
          final cell = grid[r][c];
          if (cell != null && cell.nodes.any((n) => n.id == id)) {
            return (table: node, row: r, column: c);
          }
        }
      }
    }
    return null;
  }

  bool isInsideTable(String nodeId) {
    for (final node in document.nodes) {
      if (node is! TableNode) continue;
      for (final row in node.rows) {
        for (final cell in row.cells) {
          if (cell.nodes.any((n) => n.id == nodeId)) return true;
        }
      }
    }
    return false;
  }

  void insertTable({int rows = 3, int columns = 3}) {
    history.execute([
      InsertTableRequest(
        rows: rows,
        columns: columns,
        afterNodeId: _topLevelAnchorId(),
      ),
    ]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) focusNode(id);
  }

  /// Never inserts inside a cell (nested tables are unsupported) — anchors
  /// after the currently-focused top-level node, or after the table
  /// enclosing the focused node if it's nested, or at the document end.
  String? _topLevelAnchorId() {
    final id = _focusedNodeId;
    if (id == null) return null;
    if (document.nodes.any((n) => n.id == id)) return id;
    for (final node in document.nodes) {
      if (node is TableNode &&
          node.rows.any(
            (row) => row.cells.any((c) => c.nodes.any((n) => n.id == id)),
          )) {
        return node.id;
      }
    }
    return null;
  }

  void insertTableRowAbove() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([InsertTableRowRequest(cell.table.id, atRow: cell.row)]);
  }

  void insertTableRowBelow() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([
      InsertTableRowRequest(cell.table.id, atRow: cell.row + 1),
    ]);
  }

  void deleteTableRow() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([DeleteTableRowRequest(cell.table.id, row: cell.row)]);
    _refocusCell(cell.table.id, cell.row, cell.column);
  }

  /// After a row/column delete the caret's own cell is gone and the core
  /// clears the selection — put it in the cell that took its place (or the
  /// last one before it), so the next table action still has a target.
  void _refocusCell(String tableId, int row, int column) {
    final table = document.getNodeById(tableId);
    if (table is! TableNode) return;
    final (rows, columns) = table.gridSize;
    if (rows == 0 || columns == 0) return;
    final cell = table.cellAt(
      row.clamp(0, rows - 1),
      column.clamp(0, columns - 1),
    );
    final id = cell?.nodes.firstOrNull?.id;
    if (id == null) return;
    changeSelection(
      DocumentSelection.collapsed(
        DocumentPosition(id, const TextNodePosition(0)),
      ),
    );
    requestFocus(id);
  }

  void insertTableColumnLeft() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([
      InsertTableColumnRequest(cell.table.id, atColumn: cell.column),
    ]);
  }

  void insertTableColumnRight() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([
      InsertTableColumnRequest(cell.table.id, atColumn: cell.column + 1),
    ]);
  }

  void deleteTableColumn() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([
      DeleteTableColumnRequest(cell.table.id, column: cell.column),
    ]);
    _refocusCell(cell.table.id, cell.row, cell.column);
  }

  /// The rectangle (inclusive) that merging the caret's cell with its
  /// neighbour [right] of it, or below it, would cover — `null` when that
  /// neighbour doesn't line up with the cell's own edge (merging it would
  /// leave a ragged, non-rectangular cell) or there is none.
  ({int r0, int c0, int r1, int c1})? _mergeTarget({required bool right}) {
    final focus = focusedTableCell;
    if (focus == null) return null;
    final grid = focus.table.grid;
    final rows = grid.length;
    final columns = rows == 0 ? 0 : grid[0].length;
    final cell = grid[focus.row][focus.column];
    if (cell == null) return null;
    final r0 = focus.row, c0 = focus.column;
    final r1 = r0 + cell.rowSpan - 1, c1 = c0 + cell.colSpan - 1;
    // The strip of grid positions just past the cell's right/bottom edge.
    final edge = right ? c1 + 1 : r1 + 1;
    if (edge >= (right ? columns : rows)) return null;
    final strip = [
      if (right)
        for (var r = r0; r <= r1; r++) (r, edge)
      else
        for (var c = c0; c <= c1; c++) (edge, c),
    ];
    // Every neighbour must start on that edge, stay inside the cell's
    // extent, and reach equally far — then the union is a rectangle.
    var far = -1;
    for (final (r, c) in strip) {
      final n = grid[r][c]!;
      final (nr, nc) = _originOf(grid, n);
      if ((right ? nc : nr) != edge) return null;
      if (right
          ? (nr < r0 || nr + n.rowSpan - 1 > r1)
          : (nc < c0 || nc + n.colSpan - 1 > c1)) {
        return null;
      }
      final reach = right ? nc + n.colSpan - 1 : nr + n.rowSpan - 1;
      if (far != -1 && reach != far) return null;
      far = reach;
    }
    return right
        ? (r0: r0, c0: c0, r1: r1, c1: far)
        : (r0: r0, c0: c0, r1: far, c1: c1);
  }

  static (int, int) _originOf(List<List<TableCell?>> grid, TableCell cell) {
    for (var r = 0; r < grid.length; r++) {
      for (var c = 0; c < grid[r].length; c++) {
        if (identical(grid[r][c], cell)) return (r, c);
      }
    }
    return (-1, -1);
  }

  bool get canMergeFocusedCellRight => _mergeTarget(right: true) != null;
  bool get canMergeFocusedCellDown => _mergeTarget(right: false) != null;

  void mergeWithNextCell() => _merge(right: true);
  void mergeWithCellBelow() => _merge(right: false);

  void _merge({required bool right}) {
    final target = _mergeTarget(right: right);
    if (target == null) return;
    history.execute([
      MergeTableCellsRequest(
        focusedTableCell!.table.id,
        fromRow: target.r0,
        fromColumn: target.c0,
        toRow: target.r1,
        toColumn: target.c1,
      ),
    ]);
  }

  /// Whether the caret's cell actually spans more than one grid position —
  /// splitting an unmerged cell would be a no-op.
  bool get canSplitFocusedCell {
    final cell = focusedTableCell;
    if (cell == null) return false;
    final tableCell = cell.table.cellAt(cell.row, cell.column);
    return tableCell != null &&
        (tableCell.rowSpan > 1 || tableCell.colSpan > 1);
  }

  void splitFocusedCell() {
    if (!canSplitFocusedCell) return;
    final cell = focusedTableCell!;
    history.execute([
      SplitTableCellRequest(cell.table.id, row: cell.row, column: cell.column),
    ]);
  }

  /// Deletes the whole table the caret is currently inside.
  void deleteTable() {
    final cell = focusedTableCell;
    if (cell == null) return;
    history.execute([DeleteNodeRequest(cell.table.id)]);
  }

  // --- Table actions by explicit id (for the per-table settings button, --
  // --- which doesn't require the caret to be inside the table) -----------

  void addTableRowAtEnd(String tableId) {
    final table = document.getNodeById(tableId);
    if (table is! TableNode) return;
    final (rowCount, _) = table.gridSize;
    history.execute([InsertTableRowRequest(tableId, atRow: rowCount)]);
  }

  void addTableColumnAtEnd(String tableId) {
    final table = document.getNodeById(tableId);
    if (table is! TableNode) return;
    final (_, columnCount) = table.gridSize;
    history.execute([InsertTableColumnRequest(tableId, atColumn: columnCount)]);
  }

  void deleteTableById(String tableId) {
    history.execute([DeleteNodeRequest(tableId)]);
  }

  /// Tab/Shift-Tab: moves the caret to the next/previous cell in reading
  /// order (row-major over cells, wrapping into the next row); Tab in the
  /// last cell appends a row, the way Word does.
  void moveToAdjacentCell(String nodeId, {required bool forward}) {
    TableNode? table;
    var flatIndex = 0;
    outer:
    for (final node in document.nodes) {
      if (node is! TableNode) continue;
      var index = 0;
      for (final row in node.rows) {
        for (final cell in row.cells) {
          if (cell.nodes.any((n) => n.id == nodeId)) {
            table = node;
            flatIndex = index;
            break outer;
          }
          index++;
        }
      }
    }
    if (table == null) return;

    final flat = [for (final row in table.rows) ...row.cells];
    final targetIndex = forward ? flatIndex + 1 : flatIndex - 1;

    TableCell? target;
    if (targetIndex < 0) {
      return;
    } else if (targetIndex >= flat.length) {
      history.execute([
        InsertTableRowRequest(table.id, atRow: table.rows.length),
      ]);
      final lastRow = table.rows.last.cells;
      target = lastRow.isEmpty ? null : lastRow.first;
    } else {
      target = flat[targetIndex];
    }
    if (target == null || target.nodes.isEmpty) return;

    final firstNode = target.nodes.first;
    final position = firstNode is TextNode
        ? DocumentPosition(firstNode.id, const TextNodePosition(0))
        : DocumentPosition(
            firstNode.id,
            const UpstreamDownstreamNodePosition.upstream(),
          );
    changeSelection(DocumentSelection.collapsed(position));
    focusNode(firstNode.id);
  }

  // --- Find & replace -------------------------------------------------

  bool findBarOpen = false;
  String? findQuery;
  List<FindMatch> matches = [];
  int currentMatchIndex = -1;

  void openFind() {
    findBarOpen = true;
    notifyListeners();
  }

  void closeFind() {
    findBarOpen = false;
    findQuery = null;
    matches = [];
    currentMatchIndex = -1;
    notifyListeners();
  }

  /// Recomputes [matches] for [query] (case-insensitive) by scanning every
  /// text node in document order (including table cells), and selects the
  /// first match if any.
  void find(String query) {
    findQuery = query;
    matches = _findMatches(query);
    currentMatchIndex = matches.isEmpty ? -1 : 0;
    _selectCurrentMatch();
    notifyListeners();
  }

  List<FindMatch> _findMatches(String query) {
    if (query.isEmpty) return [];
    final lowerQuery = query.toLowerCase();
    final result = <FindMatch>[];
    for (final node in document.nodesInDocumentOrder) {
      if (node is! TextNode) continue;
      final text = node.text.text.toLowerCase();
      var searchStart = 0;
      while (true) {
        final index = text.indexOf(lowerQuery, searchStart);
        if (index < 0) break;
        result.add((nodeId: node.id, start: index, end: index + query.length));
        searchStart = index + query.length;
      }
    }
    return result;
  }

  void _selectCurrentMatch() {
    if (currentMatchIndex < 0 || currentMatchIndex >= matches.length) return;
    final match = matches[currentMatchIndex];
    changeSelection(
      DocumentSelection(
        base: DocumentPosition(match.nodeId, TextNodePosition(match.start)),
        extent: DocumentPosition(match.nodeId, TextNodePosition(match.end)),
      ),
    );
    requestFocus(match.nodeId);
  }

  void findNext() {
    if (matches.isEmpty) return;
    currentMatchIndex = (currentMatchIndex + 1) % matches.length;
    _selectCurrentMatch();
    notifyListeners();
  }

  void findPrevious() {
    if (matches.isEmpty) return;
    currentMatchIndex =
        (currentMatchIndex - 1 + matches.length) % matches.length;
    _selectCurrentMatch();
    notifyListeners();
  }

  /// Replaces just the current match, then re-runs [find] (offsets shift
  /// after any edit, so matches are recomputed rather than patched by hand),
  /// landing on the match that took its place — or the last one, if it was
  /// the final match.
  void replaceCurrent(String replacement) {
    if (currentMatchIndex < 0 || currentMatchIndex >= matches.length) return;
    final match = matches[currentMatchIndex];
    changeSelection(
      DocumentSelection(
        base: DocumentPosition(match.nodeId, TextNodePosition(match.start)),
        extent: DocumentPosition(match.nodeId, TextNodePosition(match.end)),
      ),
    );
    replaceSelectionWithText(replacement);
    final query = findQuery;
    if (query == null) return;
    matches = _findMatches(query);
    currentMatchIndex = matches.isEmpty
        ? -1
        : currentMatchIndex.clamp(0, matches.length - 1);
    _selectCurrentMatch();
    notifyListeners();
  }

  /// Replaces every existing match in one pass, in reverse document order —
  /// not by looping [replaceCurrent] and re-finding, because if [replacement]
  /// itself contains [query] (e.g. find "Bob", replace "Bobby"), a re-find
  /// after each replacement matches the text it just inserted and never
  /// terminates. Reverse order means every match's offset, computed once
  /// up front, is still valid when it's replaced — nothing before it in its
  /// node has moved yet.
  void replaceAll(String query, String replacement) {
    final toReplace = _findMatches(query);
    for (final match in toReplace.reversed) {
      changeSelection(
        DocumentSelection(
          base: DocumentPosition(match.nodeId, TextNodePosition(match.start)),
          extent: DocumentPosition(match.nodeId, TextNodePosition(match.end)),
        ),
      );
      replaceSelectionWithText(replacement);
    }
    findQuery = query;
    matches = _findMatches(query);
    currentMatchIndex = matches.isEmpty ? -1 : 0;
    _selectCurrentMatch();
    notifyListeners();
  }

  void replaceText({
    required String nodeId,
    required int start,
    required int end,
    required String insertedText,
  }) {
    final requests = <EditRequest>[];
    // Capture the attributions at the deletion point *before* issuing the
    // selection change — a non-collapsed ChangeSelectionRequest resets
    // composingAttributions to {}, which would otherwise make the following
    // insert (attributions: null -> composer's set) come out unformatted.
    Set<Attribution>? attributions;
    final node = document.getNodeById(nodeId);
    if (end > start) {
      if (node is TextNode) attributions = node.text.attributionsAt(start);
      // A link is atomic: editing any part of it (not just the characters
      // actually removed) invalidates the whole thing, converting the rest
      // back to plain text — otherwise deleting one character out of a link
      // would leave the remaining, now-inaccurate text still styled and
      // clickable as a link. Stripped in the range's *original* coordinates,
      // before the delete below shifts anything.
      if (node is TextNode) {
        final overlappingLinks = node.text.spans.where(
          (s) =>
              (s.attribution.name == 'link' ||
                  s.attribution.name == 'noteLink') &&
              s.start < end &&
              s.end > start,
        );
        for (final span in overlappingLinks) {
          requests.add(
            RemoveAttributionInRangeRequest(
              nodeId,
              span.attribution,
              span.start,
              span.end,
            ),
          );
          attributions = attributions
              ?.where((a) => a.name != 'link' && a.name != 'noteLink')
              .toSet();
        }
      }
      requests.add(
        ChangeSelectionRequest(
          DocumentSelection(
            base: DocumentPosition(nodeId, TextNodePosition(start)),
            extent: DocumentPosition(nodeId, TextNodePosition(end)),
          ),
        ),
      );
      requests.add(DeleteSelectionRequest());
    }
    // No deterministic auto-capitalize here: the first letter of a paragraph
    // is capitalized because the soft keyboard comes up shifted
    // (`TextCapitalization.sentences`, now that the field's sentinel is a
    // real space rather than a zero-width one — see [kEmptyNodeSentinel]),
    // exactly like a plain TextField. Typing a deliberate lowercase first
    // letter stays lowercase, which force-uppercasing the insert here made
    // impossible.
    final textToInsert = insertedText;
    // A second space in a row drops the style: it goes in plain, and typing
    // on continues plain (the way out of a bold run without the toolbar).
    final doubleSpace =
        start == end &&
        insertedText == ' ' &&
        start > 0 &&
        node is TextNode &&
        node.text.text[start - 1] == ' ';
    if (textToInsert.isNotEmpty) {
      requests.add(
        InsertTextRequest(
          DocumentPosition(nodeId, TextNodePosition(start)),
          textToInsert,
          doubleSpace ? <Attribution>{} : attributions,
        ),
      );
      if (doubleSpace) {
        requests.add(
          ChangeSelectionRequest(
            DocumentSelection.collapsed(
              DocumentPosition(nodeId, TextNodePosition(start + 1)),
            ),
          ),
        );
      }
    }
    if (requests.isNotEmpty) history.execute(requests);

    // A completed "- "/"1. "/"# "/etc. prefix converts the
    // block, and a bare URL followed by a space gets auto-linked. Only a
    // pure single-space insert (nothing was deleted) can complete either —
    // deferred a microtask because this can run from inside the field's own
    // NodeTextController.notifyListeners (see quire_editor.dart's
    // `_onControllerChanged`), and both shortcuts restructure the document
    // (block-type change, node replacement) in ways that field's other
    // branches already defer for the same reentrancy reason. Each shortcut
    // is its own undo step, recorded here strictly after the literal
    // space's step above, so one Undo always restores the literal text.
    if (start == end && insertedText == ' ') {
      scheduleMicrotask(() {
        if (_disposed) return;
        if (!_maybeApplyMarkdownShortcut(nodeId, start)) {
          _maybeAutoLinkUrlBefore(nodeId, start);
        }
      });
    } else if (start == end && insertedText == '`') {
      scheduleMicrotask(() {
        if (_disposed) return;
        _maybeApplyInlineCode(nodeId, start);
      });
    } else if (start == end && insertedText == '[' && start > 0) {
      scheduleMicrotask(() {
        if (_disposed) return;
        _maybeTriggerNoteLink(nodeId, start - 1);
      });
    }
  }

  /// Turns `` `code` `` into inline code the moment the closing backtick is
  /// typed at [closeAt]: both backticks go, the text between them takes the
  /// code style, and the caret lands after it, outside the style. Its own undo
  /// step, after the literal backtick's. Needs text between the ticks and no
  /// further backtick adjacent, so a ``` fence is left alone.
  void _maybeApplyInlineCode(String nodeId, int closeAt) {
    final node = document.getNodeById(nodeId);
    if (node is! TextNode || node.blockType == 'code') return;
    final text = node.text.text;
    // Needs room for an opening tick and at least one character before it.
    if (closeAt < 2 || closeAt >= text.length || text[closeAt] != '`') return;
    final open = text.lastIndexOf('`', closeAt - 1);
    if (open < 0 || closeAt - open < 2) return;
    final inner = text.substring(open + 1, closeAt);
    if (inner.contains('`') || inner.trim().isEmpty) return;
    if (open > 0 && text[open - 1] == '`') return;
    if (closeAt + 1 < text.length && text[closeAt + 1] == '`') return;

    DocumentSelection range(int a, int b) => DocumentSelection(
      base: DocumentPosition(nodeId, TextNodePosition(a)),
      extent: DocumentPosition(nodeId, TextNodePosition(b)),
    );
    history.transaction(() {
      history.execute([
        ChangeSelectionRequest(range(closeAt, closeAt + 1)),
        DeleteSelectionRequest(),
        ChangeSelectionRequest(range(open, open + 1)),
        DeleteSelectionRequest(),
        ChangeSelectionRequest(range(open, open + inner.length)),
        SetAttributionRequest('code', const {}),
        ChangeSelectionRequest(
          DocumentSelection.collapsed(
            DocumentPosition(nodeId, TextNodePosition(open + inner.length)),
          ),
        ),
      ]);
    });
  }

  /// Typing "2. " below a numbered item continues that list: the new item
  /// takes the indent of the numbered line above it (looking past deeper
  /// lines), so a line left indented after backspacing rejoins the list.
  void _rejoinOrderedList(String nodeId, String prefix) {
    final number = int.tryParse(prefix.replaceAll('.', ''));
    if (number == null || number < 2) return;
    final node = document.getNodeById(nodeId);
    if (node is! TextNode) return;
    for (var i = document.getNodeIndexById(nodeId) - 1; i >= 0; i--) {
      final prev = document.getNodeAt(i);
      if (prev is! TextNode) return;
      if (prev.indent > node.indent) continue;
      if (prev.blockType == 'listItemOrdered' && prev.indent < node.indent) {
        history.execute([
          SetNodeMetadataRequest(nodeId, 'indent', prev.indent),
        ]);
      }
      return;
    }
  }

  /// Converts the paragraph at [nodeId] to
  /// the block type implied by a markdown prefix that's just been completed
  /// by a typed space — "- " -> bullet list, "1. " -> numbered list, "# " ->
  /// heading, etc. [start] is the offset the space was inserted at, so
  /// `text[0, start)` is the candidate prefix (text after it, if any, is
  /// preserved). Returns whether a conversion happened.
  bool _maybeApplyMarkdownShortcut(String nodeId, int start) {
    final node = document.getNodeById(nodeId);
    if (node is! TextNode || node.blockType != 'paragraph') return false;
    if (isInsideTable(nodeId)) return false;
    // The trigger space must still be there (the microtask this runs in can
    // follow further edits from the same IME batch).
    if (start >= node.text.text.length || node.text.text[start] != ' ') {
      return false;
    }
    final prefix = node.text.text.substring(0, start);

    // The whole node — not just the prefix before the caret — must be
    // "---": nothing may follow the trigger space either. iOS smart dashes
    // turn "--" into an em dash as it's typed, so "—-" and "—" count too.
    // Space only, not Enter: Enter also runs inside multi-line paste, where
    // a "---" line is followed by more text in the same node.
    if (const {'---', '—-', '—'}.contains(prefix) &&
        node.text.text.length == start + 1) {
      _convertToHorizontalRule(nodeId);
      return true;
    }

    String blockType;
    String? language;
    var checked = false;
    if (_mdUnordered.hasMatch(prefix)) {
      blockType = 'listItemUnordered';
    } else if (_mdOrdered.hasMatch(prefix)) {
      blockType = 'listItemOrdered';
    } else if (_mdTaskChecked.hasMatch(prefix)) {
      blockType = 'listItemTask';
      checked = true;
    } else if (_mdTaskUnchecked.hasMatch(prefix)) {
      blockType = 'listItemTask';
    } else if (_mdHeader.hasMatch(prefix)) {
      blockType = 'header${prefix.length}';
    } else if (_mdBlockquote.hasMatch(prefix)) {
      blockType = 'blockquote';
    } else if (_mdCode.hasMatch(prefix)) {
      blockType = 'code';
      language = _mdCode.firstMatch(prefix)!.group(1);
    } else {
      return false;
    }

    // One undo step for "strip the prefix + convert the block (+ check the
    // task)" — separate from the literal typing's own step recorded above.
    // The caret usually sits right after the trigger space, but when
    // several keystrokes arrived in one IME batch ("- milk⏎bread" at once)
    // it's already further along — possibly in a later paragraph. Put it
    // back on the same character (shifted left by the stripped prefix when
    // it's in this node) rather than snapping to this node's start, or the
    // next keystroke lands in the wrong place.
    final caret = composer.selection;
    DocumentPosition shifted(DocumentPosition p) {
      final offset = p.nodePosition;
      if (p.nodeId != nodeId || offset is! TextNodePosition) return p;
      return DocumentPosition(
        nodeId,
        TextNodePosition(math.max(0, offset.offset - (start + 1))),
      );
    }

    history.transaction(() {
      replaceText(nodeId: nodeId, start: 0, end: start + 1, insertedText: '');
      applyBlockType(blockType);
      if (language != null && language.isNotEmpty) {
        history.execute([SetNodeMetadataRequest(nodeId, 'language', language)]);
      }
      if (checked) history.execute([ToggleTaskCheckedRequest(nodeId)]);
      if (blockType == 'listItemOrdered') _rejoinOrderedList(nodeId, prefix);
      if (caret != null) {
        changeSelection(
          DocumentSelection(
            base: shifted(caret.base),
            extent: shifted(caret.extent),
          ),
        );
      }
    });
    return true;
  }

  /// Replaces the paragraph at [nodeId] — whose
  /// entire text is exactly "---" — with a [HorizontalRuleNode].
  /// [InsertNodeRequest] already parks the caret in a trailing paragraph
  /// (adding one if needed), the same way [insertImage] relies on it.
  void _convertToHorizontalRule(String nodeId) {
    history.execute([
      InsertNodeRequest(
        HorizontalRuleNode(id: generateNodeId()),
        afterNodeId: nodeId,
      ),
      DeleteNodeRequest(nodeId),
    ]);
  }

  /// Auto-links a bare URL token (http://, https://, www.) once
  /// it's followed by a space — the run of non-whitespace characters ending
  /// at [caretOffset], minus trailing sentence punctuation. Its own undo
  /// step. Skips code blocks and tokens that are already linked.
  void _maybeAutoLinkUrlBefore(String nodeId, int caretOffset) {
    final node = document.getNodeById(nodeId);
    if (node is! TextNode || node.blockType == 'code') return;
    final text = node.text.text;
    if (caretOffset <= 0 || caretOffset > text.length) return;

    var tokenStart = caretOffset;
    while (tokenStart > 0 && !_whitespace.hasMatch(text[tokenStart - 1])) {
      tokenStart--;
    }
    var token = text.substring(tokenStart, caretOffset);
    final trailing = _urlTrailingPunct.firstMatch(token);
    var tokenEnd = caretOffset;
    if (trailing != null) {
      tokenEnd -= trailing.group(0)!.length;
      token = token.substring(0, trailing.start);
    }
    if (token.isEmpty) return;
    final isUrl =
        token.startsWith('http://') ||
        token.startsWith('https://') ||
        token.startsWith('www.');
    if (!isUrl) return;
    if (node.text.attributionsAt(tokenStart).any((a) => a.name == 'link')) {
      return;
    }

    final url = token.startsWith('www.') ? 'https://$token' : token;
    final caretPosition = composer.selection?.extent;
    history.transaction(() {
      changeSelection(
        DocumentSelection(
          base: DocumentPosition(nodeId, TextNodePosition(tokenStart)),
          extent: DocumentPosition(nodeId, TextNodePosition(tokenEnd)),
        ),
      );
      history.execute([
        ToggleAttributionRequest(Attribution('link', value: {'url': url})),
      ]);
      if (caretPosition != null) {
        changeSelection(DocumentSelection.collapsed(caretPosition));
      }
    });
  }

  /// Sets a code block's language ([id] from `kCodeLanguages`; `plain` clears
  /// it) and puts the caret back in the block.
  void setCodeLanguage(String nodeId, String id) {
    final node = document.getNodeById(nodeId);
    if (node is! TextNode || node.blockType != 'code') return;
    history.execute([
      SetNodeMetadataRequest(nodeId, 'language', id == 'plain' ? null : id),
    ]);
    requestFocus(nodeId);
  }

  // --- Note links ----------------------------------------------------------

  /// Asks the editor to open the note picker at the caret (the toolbar's
  /// "Link to note"). Does nothing when the host gave no [noteLinks].
  void requestNoteLink() {
    if (noteLinks == null || composer.selection == null) return;
    onNoteLinkRequest?.call(null, null);
  }

  /// Links to [ref]: replaces the `[[` at [bracketsStart] in [bracketsNodeId]
  /// with the note's title, or — from the toolbar — links the selected text,
  /// or inserts the title at a bare caret. One undo step.
  void insertNoteLink(
    QuireNoteRef ref, {
    String? bracketsNodeId,
    int? bracketsStart,
  }) {
    final title = ref.title.trim().isEmpty ? 'Untitled' : ref.title.trim();
    final attribution = Attribution('noteLink', value: {'id': ref.id});
    history.transaction(() {
      if (bracketsNodeId != null && bracketsStart != null) {
        final node = document.getNodeById(bracketsNodeId);
        if (node is! TextNode ||
            node.text.text.length < bracketsStart + 2 ||
            node.text.text.substring(bracketsStart, bracketsStart + 2) !=
                '[[') {
          return;
        }
        history.execute([
          ChangeSelectionRequest(
            DocumentSelection(
              base: DocumentPosition(
                bracketsNodeId,
                TextNodePosition(bracketsStart),
              ),
              extent: DocumentPosition(
                bracketsNodeId,
                TextNodePosition(bracketsStart + 2),
              ),
            ),
          ),
          DeleteSelectionRequest(),
          InsertTextRequest(
            DocumentPosition(bracketsNodeId, TextNodePosition(bracketsStart)),
            title,
            {attribution},
          ),
        ]);
        return;
      }
      final selection = composer.selection;
      if (selection == null) return;
      if (!selection.isCollapsed &&
          selection.base.nodeId == selection.extent.nodeId) {
        history.execute([SetAttributionRequest('noteLink', attribution.value)]);
        return;
      }
      if (!selection.isCollapsed) {
        history.execute([
          ChangeSelectionRequest(
            DocumentSelection.collapsed(selection.normalize(document).$2),
          ),
        ]);
      }
      final at = composer.selection?.extent;
      if (at == null || at.nodePosition is! TextNodePosition) return;
      history.execute([
        InsertTextRequest(at, title, {attribution}),
      ]);
    });
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// If the two characters before [caretOffset] are `[[`, asks the editor to
  /// open the picker for them.
  void _maybeTriggerNoteLink(String nodeId, int openStart) {
    if (noteLinks == null || onNoteLinkRequest == null) return;
    final node = document.getNodeById(nodeId);
    if (node is! TextNode || node.blockType == 'code') return;
    final text = node.text.text;
    if (openStart < 0 ||
        openStart + 2 > text.length ||
        text.substring(openStart, openStart + 2) != '[[') {
      return;
    }
    onNoteLinkRequest!(nodeId, openStart);
  }

  // --- Block actions ---------------------------------------------------------

  /// The top-level block that holds [nodeId]: the node itself, or — for a
  /// line inside a table cell — the table.
  String? topLevelBlockIdOf(String nodeId) {
    if (document.getNodeById(nodeId) == null) return null;
    if (document.isTopLevel(nodeId)) return nodeId;
    for (final node in document.nodes) {
      if (node is! TableNode) continue;
      for (final row in node.rows) {
        for (final cell in row.cells) {
          if (cell.nodes.any((n) => n.id == nodeId)) return node.id;
        }
      }
    }
    return null;
  }

  /// The block the caret is in. Read from the composer, not [focusedNodeId],
  /// which clears while the toolbar panel has the keyboard down.
  String? get selectedBlockId {
    final id = composer.selection?.extent.nodeId;
    return id == null ? null : topLevelBlockIdOf(id);
  }

  bool canMoveBlock(String blockId, {required bool up}) =>
      document.isTopLevel(blockId) &&
      siblingBlockHead(document, blockId, up ? -1 : 1) != null;

  /// Moves [blockId] past [steps] sibling blocks (negative = up), carrying
  /// whatever is nested under it.
  void moveBlock(String blockId, int steps) {
    if (steps == 0 || !document.isTopLevel(blockId)) return;
    history.execute([MoveBlockRequest(blockId, steps)]);
  }

  void duplicateBlock(String blockId) {
    if (!document.isTopLevel(blockId)) return;
    history.execute([DuplicateBlockRequest(blockId)]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  void deleteBlock(String blockId) {
    if (!document.isTopLevel(blockId)) return;
    history.execute([DeleteBlockRequest(blockId)]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Converts [blockId] to [blockType] outright (no toggle-off). Text blocks
  /// only — an image or table has no block type.
  void turnBlockInto(String blockId, String blockType) {
    final node = document.getNodeById(blockId);
    if (node is! TextNode) return;
    final selection = composer.selection;
    if (selection == null ||
        selection.base.nodeId != blockId ||
        selection.extent.nodeId != blockId) {
      changeSelection(
        DocumentSelection.collapsed(
          DocumentPosition(blockId, TextNodePosition(node.text.text.length)),
        ),
      );
    }
    applyBlockType(blockType);
    requestFocus(blockId);
  }

  // --- Cross-node selection operations -------------------------------

  void deleteSelection() {
    final selection = composer.selection;
    if (selection == null || selection.isCollapsed) return;
    history.execute([DeleteSelectionRequest()]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Selects the entire document, from the start of the first node to the
  /// end of the last (in document order, so this reaches into table cells).
  void selectAll() {
    final ordered = document.nodesInDocumentOrder.toList();
    if (ordered.isEmpty) return;
    changeSelection(
      DocumentSelection(
        base: _startOf(ordered.first),
        extent: _endOf(ordered.last),
      ),
    );
  }

  Future<void> copySelection() async {
    final selection = composer.selection;
    if (selection == null) return;
    final plain = flattenSelectionText(document, selection);
    if (plain.isEmpty) return;
    final nodes = extractSelectionNodes(document, selection);
    // A fragment inside one block stays plain: Markdown would wrap it in that
    // block's own bullet, heading or fence marks.
    final text = copyAsMarkdown && nodes.length > 1
        ? quireToMarkdown(MutableDocument(nodes: nodes))
        : plain;
    QuireClipboard.instance.store(text, nodes);
    await Clipboard.setData(ClipboardData(text: text));
  }

  Future<void> cutSelection() async {
    final selection = composer.selection;
    if (selection == null || selection.isCollapsed) return;
    await copySelection();
    if (_disposed) return;
    history.execute([DeleteSelectionRequest()]);
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  Future<void> pasteClipboard() async {
    final data = await Clipboard.getData('text/plain');
    // The editor can be gone by the time the clipboard answers.
    if (_disposed || data?.text == null) return;
    final text = normalizeLineBreaks(data!.text!);
    if (text.isEmpty) return;

    final richNodes = QuireClipboard.instance.richNodesFor(text);
    if (richNodes != null && richNodes.isNotEmpty) {
      replaceSelectionWithNodes(richNodes);
      return;
    }
    // Text pasted from outside the app carries no rich nodes —
    // if it looks like Markdown, convert it instead of pasting it literally.
    if (_looksLikeMarkdown(text)) {
      final nodes = markdownToQuireOrNull(text)?.nodes.toList();
      if (nodes != null && nodes.isNotEmpty) {
        _pasteNodes(nodes);
        return;
      }
    }
    // ponytail: the OS clipboard only carries plain text without a plugin, so
    // formatting crosses apps only as Markdown (see [copyAsMarkdown]) and
    // text copied elsewhere pastes unformatted unless it looks like Markdown.
    // Ceiling: a clipboard plugin (e.g. super_clipboard) for text/html.
    replaceSelectionWithText(text);
  }

  /// Splices converted Markdown into the document: runs of text lines go
  /// through the rich-text paste, tables/images/rules are inserted as blocks.
  /// One undo step.
  void _pasteNodes(List<DocumentNode> nodes) {
    if (composer.selection == null) return;
    history.transaction(() {
      if (!composer.selection!.isCollapsed) deleteSelection();
      final hasBlock = nodes.any((n) => n is! TextNode);
      if (hasBlock) _splitTailOffCaretLine();
      var run = <TextNode>[];
      void flush() {
        if (run.isEmpty || composer.selection == null) return;
        replaceSelectionWithNodes(run);
        run = [];
      }

      for (final node in nodes) {
        if (node is TextNode) {
          run.add(node);
          continue;
        }
        flush();
        final at = composer.selection?.extent.nodeId;
        if (at == null) break;
        history.execute([InsertNodeRequest(node, afterNodeId: at)]);
      }
      flush();
    });
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Moves whatever follows the caret onto its own line and parks the caret
  /// at the end of the line before it, so blocks pasted there land between
  /// the two halves instead of after the tail.
  void _splitTailOffCaretLine() {
    final selection = composer.selection;
    if (selection == null) return;
    final node = document.getNodeById(selection.extent.nodeId);
    final at = selection.extent.nodePosition;
    if (node is! TextNode ||
        at is! TextNodePosition ||
        at.offset >= node.text.text.length) {
      return;
    }
    insertNewline();
    final tailId = composer.selection?.extent.nodeId;
    final head = tailId == null ? null : document.getNodeBefore(tailId);
    if (head is TextNode) {
      changeSelection(
        DocumentSelection.collapsed(
          DocumentPosition(head.id, TextNodePosition(head.text.text.length)),
        ),
      );
    }
  }

  /// Whether [text] is plausibly Markdown rather than plain prose: at least
  /// one line opens with a block marker (heading/bullet/ordered/task/
  /// blockquote/fence), or the text contains inline markup (`**bold**`,
  /// `` `code` ``, `[text](http...)`). Deliberately looser than
  /// [markdownToQuire]'s own parsing — this only decides which paste path
  /// to take, not how to parse it.
  static final _mdBlockLine = RegExp(
    r'^ {0,3}(#{1,6}\s|[-*]\s|\d+\.\s|\[[ xX]\]\s|>\s|`{3}|<aside>|<details>|\|.*\|\s*$)',
    multiLine: true,
  );
  static final _mdInlineMarkup = RegExp(
    r'\*\*[^*\n]+\*\*|`[^`\n]+`|\[[^\]\n]+\]\(https?://[^)\n]+\)',
  );
  bool _looksLikeMarkdown(String text) =>
      _mdBlockLine.hasMatch(text) || _mdInlineMarkup.hasMatch(text);

  /// Rich-paste counterpart to [replaceSelectionWithText]: replaces the
  /// current selection with [nodes] (clipped [TextNode]s from an in-app
  /// copy), preserving each node's inline attributions and block type.
  void replaceSelectionWithNodes(List<TextNode> nodes) {
    final selection = composer.selection;
    if (selection == null || nodes.isEmpty) return;
    history.transaction(() {
      if (!selection.isCollapsed) deleteSelection();
      if (composer.selection == null) return;
      history.execute([InsertRichContentRequest(nodes)]);
    });
    final id = composer.selection?.extent.nodeId;
    if (id != null) requestFocus(id);
  }

  /// Replaces the current selection (deleting it first, if expanded) with
  /// [text] — used for cross-node typing and for paste. A caret-only
  /// (collapsed) selection just inserts at that position. The whole
  /// replacement — delete, then one insert/newline per pasted line — is a
  /// single undo step.
  void replaceSelectionWithText(String text, {bool requestFocusAfter = true}) {
    final selection = composer.selection;
    if (selection == null) return;
    history.transaction(() => _replaceSelectionWithText(selection, text));
    final id = composer.selection?.extent.nodeId;
    if (requestFocusAfter && id != null) requestFocus(id);
  }

  void _replaceSelectionWithText(DocumentSelection selection, String text) {
    if (!selection.isCollapsed) deleteSelection();

    final position = composer.selection?.extent;
    if (position == null || text.isEmpty) return;
    final nodePosition = position.nodePosition;
    if (nodePosition is! TextNodePosition) return;

    final segments = normalizeLineBreaks(text).split('\n');
    replaceText(
      nodeId: position.nodeId,
      start: nodePosition.offset,
      end: nodePosition.offset,
      insertedText: segments.first,
    );
    for (var i = 1; i < segments.length; i++) {
      insertNewline();
      final currentNodeId = composer.selection?.extent.nodeId;
      if (currentNodeId != null && segments[i].isNotEmpty) {
        replaceText(
          nodeId: currentNodeId,
          start: 0,
          end: 0,
          insertedText: segments[i],
        );
      }
    }
  }

  DocumentPosition _startOf(DocumentNode node) => DocumentPosition(
    node.id,
    node is TextNode
        ? const TextNodePosition(0)
        : const UpstreamDownstreamNodePosition.upstream(),
  );

  DocumentPosition _endOf(DocumentNode node) => DocumentPosition(
    node.id,
    node is TextNode
        ? TextNodePosition(node.text.text.length)
        : const UpstreamDownstreamNodePosition.downstream(),
  );
}

final _foreignLineBreak = RegExp('\r\n?|\u2028|\u2029');

/// [text] with Windows, old-Mac and Unicode line breaks as plain `\n`, so no
/// stray `\r` is ever stored inside a block.
String normalizeLineBreaks(String text) =>
    text.replaceAll(_foreignLineBreak, '\n');
