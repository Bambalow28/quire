import 'dart:convert';
import 'dart:math' as math;

import 'attributed_text.dart';
import 'document.dart';
import 'editor.dart';
import 'node_ids.dart';
import 'nodes.dart';
import 'selection.dart';
import 'table_commands.dart';

export 'node_ids.dart';

AttributedText _concatText(AttributedText a, AttributedText b) {
  final offset = a.text.length;
  return AttributedText(a.text + b.text, [
    ...a.spans,
    ...b.spans.map(
      (s) => s.copyWith(start: s.start + offset, end: s.end + offset),
    ),
  ]);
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

// --- InsertTextRequest ------------------------------------------------

class InsertTextRequest extends EditRequest {
  InsertTextRequest(this.position, this.text, [this.attributions]);
  final DocumentPosition position;
  final String text;

  /// `null` means "use the composer's current `composingAttributions`";
  /// pass an explicit empty set for unstyled text.
  final Set<Attribution>? attributions;
}

class _InsertTextCommand extends EditCommand {
  _InsertTextCommand(this.request);
  final InsertTextRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final node = context.document.getNodeById(request.position.nodeId);
    if (node is! TextNode) return;
    final offset = (request.position.nodePosition as TextNodePosition).offset;
    node.text = node.text.insert(
      offset,
      request.text,
      attributions:
          request.attributions ?? context.composer.composingAttributions,
    );
    context.composer.selection = DocumentSelection.collapsed(
      DocumentPosition(node.id, TextNodePosition(offset + request.text.length)),
    );
    executor.emit(DocumentEdited([node.id]));
    executor.emit(SelectionChanged());
  }
}

// --- InsertRichContentRequest --------------------------------------------

/// Inserts [nodes] (clipped [TextNode]s from [extractSelectionNodes]) at the
/// current collapsed selection, splitting the target node the way
/// [InsertNewlineRequest] does — the rich-paste counterpart to
/// [InsertTextRequest]. A single-node paste merges straight into the target
/// node's own formatting (inline paste); multiple nodes preserve each
/// source node's `blockType`/metadata, splitting the target node's tail off
/// into a new node after the pasted content.
class InsertRichContentRequest extends EditRequest {
  InsertRichContentRequest(this.nodes);
  final List<TextNode> nodes;
}

class _InsertRichContentCommand extends EditCommand {
  _InsertRichContentCommand(this.request);
  final InsertRichContentRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final nodes = request.nodes;
    if (nodes.isEmpty) return;
    final selection = context.composer.selection;
    if (selection == null || !selection.isCollapsed) return;
    final position = selection.extent;
    final document = context.document;
    final node = document.getNodeById(position.nodeId);
    if (node is! TextNode) return;
    final nodePosition = position.nodePosition;
    if (nodePosition is! TextNodePosition) return;
    final offset = nodePosition.offset;
    final left = node.text.copyRange(0, offset);
    final right = node.text.copyRange(offset, node.text.text.length);

    final changedIds = <String>[node.id];

    if (nodes.length == 1) {
      final merged = _concatText(left, nodes.first.text);
      node.text = _concatText(merged, right);
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(node.id, TextNodePosition(merged.text.length)),
      );
    } else {
      // Pasted blocks land at the target's nesting level (a list pasted
      // into a callout stays in it), keeping their depth relative to each
      // other.
      final floor = nodes.map((n) => n.indent).reduce(math.min);
      Map<String, Object?> placed(TextNode n) {
        final meta = Map<String, Object?>.from(n.metadata);
        final depth = node.indent + n.indent - floor;
        if (depth > 0) {
          meta['indent'] = depth;
        } else {
          meta.remove('indent');
        }
        return meta;
      }

      // A callout or toggle owns the blocks after it, so it can't share a
      // line with text before the caret ("Hello" must not become its title).
      final separate =
          left.text.isNotEmpty &&
          _containerBlockTypes.contains(nodes.first.blockType);
      if (separate) {
        node.text = left;
      } else {
        node.text = _concatText(left, nodes.first.text);
        node.metadata = placed(nodes.first);
      }
      var previousId = node.id;
      for (var i = separate ? 0 : 1; i < nodes.length - 1; i++) {
        final middle = TextNode(
          id: generateNodeId(),
          text: nodes[i].text,
          metadata: placed(nodes[i]),
        );
        document.insertNodeAfter(previousId, middle);
        changedIds.add(middle.id);
        previousId = middle.id;
      }
      final last = nodes.last;
      final lastNode = TextNode(
        id: generateNodeId(),
        text: _concatText(last.text, right),
        metadata: placed(last),
      );
      document.insertNodeAfter(previousId, lastNode);
      changedIds.add(lastNode.id);
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(lastNode.id, TextNodePosition(last.text.text.length)),
      );
    }

    executor.emit(DocumentEdited(changedIds));
    executor.emit(SelectionChanged());
  }
}

// --- DeleteSelectionRequest --------------------------------------------

class DeleteSelectionRequest extends EditRequest {}

class _DeleteSelectionCommand extends EditCommand {
  @override
  void execute(EditContext context, CommandExecutor executor) {
    final selection = context.composer.selection;
    if (selection == null || selection.isCollapsed) return;
    final document = context.document;
    final (startPos, endPos) = selection.normalize(document);
    final startIndex = document.getNodeIndexById(startPos.nodeId);
    final endIndex = document.getNodeIndexById(endPos.nodeId);
    if (startIndex < 0 || endIndex < 0) return;
    final beforeStart = startIndex > 0
        ? document.getNodeAt(startIndex - 1)
        : null;
    final afterEnd = document.getNodeAfter(endPos.nodeId);
    final changedIds = <String>{};

    // Descending, so deleting a node (and, for a table, its cells further
    // along in document order) never shifts an index still to be visited.
    for (var i = endIndex - 1; i > startIndex; i--) {
      final node = document.getNodeAt(i);
      // A table the selection only partly covers (it ends inside it) stays;
      // only the cell content inside the range goes.
      if (node is TableNode && _containsId(node, endPos.nodeId)) continue;
      _removeNode(document, node, changedIds);
    }

    final startNode = document.getNodeById(startPos.nodeId);
    final endNode = document.getNodeById(endPos.nodeId);
    if (startNode == null || endNode == null) return;

    DocumentPosition? landing;
    if (startPos.nodeId == endPos.nodeId) {
      if (startNode is TextNode) {
        final start = (startPos.nodePosition as TextNodePosition).offset;
        final end = (endPos.nodePosition as TextNodePosition).offset;
        startNode.text = startNode.text.remove(start, end);
        changedIds.add(startNode.id);
        landing = DocumentPosition(startNode.id, TextNodePosition(start));
      } else {
        _removeNode(document, startNode, changedIds);
        landing = _landingAfterRemoval(document, beforeStart, afterEnd);
      }
    } else {
      final startPrefix = startNode is TextNode
          ? startNode.text.copyRange(
              0,
              (startPos.nodePosition as TextNodePosition).offset,
            )
          : null;
      final endSuffix = endNode is TextNode
          ? endNode.text.copyRange(
              (endPos.nodePosition as TextNodePosition).offset,
              endNode.text.text.length,
            )
          : null;
      // Lines only join when they live in the same container; text in two
      // different table cells must not be merged into one.
      final sameContainer = identical(
        document.containerOf(startNode.id),
        document.containerOf(endNode.id),
      );

      if (startNode is TextNode && endNode is TextNode) {
        changedIds.add(startNode.id);
        if (sameContainer) {
          startNode.text = _concatText(startPrefix!, endSuffix!);
          _removeNode(document, endNode, changedIds);
        } else {
          startNode.text = startPrefix!;
          endNode.text = endSuffix!;
          changedIds.add(endNode.id);
        }
        landing = DocumentPosition(
          startNode.id,
          TextNodePosition(startPrefix.text.length),
        );
      } else if (startNode is TextNode) {
        startNode.text = startPrefix!;
        changedIds.add(startNode.id);
        _removeNode(document, endNode, changedIds);
        landing = DocumentPosition(
          startNode.id,
          TextNodePosition(startPrefix.text.length),
        );
      } else if (endNode is TextNode) {
        endNode.text = endSuffix!;
        changedIds.add(endNode.id);
        _removeNode(document, startNode, changedIds);
        landing = DocumentPosition(endNode.id, const TextNodePosition(0));
      } else {
        _removeNode(document, startNode, changedIds);
        _removeNode(document, endNode, changedIds);
        landing = _landingAfterRemoval(document, beforeStart, afterEnd);
      }
    }

    context.composer.selection = landing == null
        ? null
        : DocumentSelection.collapsed(landing);
    // The caret now sits next to whatever survived: typing on continues its
    // style (deleting back to the end of a bold word keeps it bold).
    final landed = landing == null
        ? null
        : document.getNodeById(landing.nodeId);
    if (landed is TextNode && landing!.nodePosition is TextNodePosition) {
      context.composer.composingAttributions = _typingAttributionsAt(
        landed.text,
        (landing.nodePosition as TextNodePosition).offset,
      );
      executor.emit(ComposingAttributionsChanged());
    }
    executor.emit(DocumentEdited(changedIds.toList()));
    executor.emit(SelectionChanged());
  }
}

/// Whether [id] is [node] itself or sits anywhere inside it (a table's cells).
bool _containsId(DocumentNode node, String id) {
  if (node.id == id) return true;
  if (node is! TableNode) return false;
  for (final row in node.rows) {
    for (final cell in row.cells) {
      if (cell.nodes.any((n) => _containsId(n, id))) return true;
    }
  }
  return false;
}

/// Deletes [node], except that the last node of a table cell is blanked in
/// place: a cell with no nodes has nowhere to put a caret.
void _removeNode(
  MutableDocument document,
  DocumentNode node,
  Set<String> changedIds,
) {
  final container = document.containerOf(node.id);
  final isOnlyCellNode =
      container != null &&
      container.length == 1 &&
      !document.isTopLevel(node.id);
  changedIds.add(node.id);
  if (!isOnlyCellNode) {
    document.deleteNode(node.id);
    return;
  }
  if (node is TextNode) {
    node.text = AttributedText('');
    node.metadata = {};
    return;
  }
  final blank = TextNode(id: generateNodeId(), text: AttributedText(''));
  document.insertNodeAfter(node.id, blank);
  document.deleteNode(node.id);
  changedIds.add(blank.id);
}

DocumentPosition? _landingAfterRemoval(
  MutableDocument document,
  DocumentNode? beforeStart,
  DocumentNode? afterEnd,
) {
  final before = beforeStart == null
      ? null
      : document.getNodeById(beforeStart.id);
  if (before != null) return _endOf(before);
  final after = afterEnd == null ? null : document.getNodeById(afterEnd.id);
  return after == null ? null : _startOf(after);
}

// --- InsertNewlineRequest ------------------------------------------------

class InsertNewlineRequest extends EditRequest {}

const _headingBlockTypes = {
  'header1',
  'header2',
  'header3',
  'header4',
  'header5',
  'header6',
};

/// Block types that hold a title line followed by indented content —
/// `toggleList` (collapsible) and `callout` (a bordered box, always
/// expanded). Enter-key behavior on the title line, and on an empty content
/// line, is the same for both.
const _listBlockTypes = {
  'listItemUnordered',
  'listItemOrdered',
  'listItemTask',
};

const _containerBlockTypes = {'toggleList', 'callout'};

/// Whether outdenting [node] would pull it out of the toggle/callout it
/// belongs to — true when its direct parent is a container one level up.
bool _leavesContainer(MutableDocument document, TextNode node) {
  final index = document.getNodeIndexById(node.id);
  for (var i = index - 1; i >= 0; i--) {
    final candidate = document.getNodeAt(i);
    if (candidate is! TextNode || candidate.indent >= node.indent) continue;
    return _containerBlockTypes.contains(candidate.blockType) &&
        node.indent == candidate.indent + 1;
  }
  return false;
}

/// Whether [node] is nested — directly or transitively — under a
/// `toggleList`/`callout` ancestor. Walks the flat node list backward to
/// the nearest preceding node at a shallower indent (`node`'s "parent"); if
/// that parent is a container, `node` is its content, otherwise the walk
/// continues from the parent's own indent.
bool _isInsideContainer(MutableDocument document, TextNode node) {
  if (node.indent == 0) return false;
  final nodes = document.nodesInDocumentOrder.toList();
  final index = nodes.indexWhere((n) => n.id == node.id);
  if (index == -1) return false;
  var currentIndent = node.indent;
  for (var i = index - 1; i >= 0; i--) {
    final candidate = nodes[i];
    if (candidate is! TextNode || candidate.indent >= currentIndent) continue;
    if (_containerBlockTypes.contains(candidate.blockType)) return true;
    if (candidate.indent == 0) return false;
    currentIndent = candidate.indent;
  }
  return false;
}

/// The id to insert a new sibling line after when exiting [container] — the
/// last node of its (possibly hidden, if collapsed) content run, or
/// [container] itself if it has none. Content lives immediately after the
/// container in document order, so inserting right after it instead would
/// land the new line *ahead of* that content, which severs it from the
/// container (see [_isInsideContainer]: the new line's shallower indent
/// would become the nearest-ancestor match before the walk ever reaches the
/// container).
String _lastNodeIdInContainerContent(
  MutableDocument document,
  TextNode container,
) {
  final nodes = document.nodesInDocumentOrder.toList();
  final index = nodes.indexWhere((n) => n.id == container.id);
  var anchor = container.id;
  for (var i = index + 1; i < nodes.length; i++) {
    final candidate = nodes[i];
    if (candidate is! TextNode || candidate.indent <= container.indent) break;
    anchor = candidate.id;
  }
  return anchor;
}

class _InsertNewlineCommand extends EditCommand {
  @override
  void execute(EditContext context, CommandExecutor executor) {
    final selection = context.composer.selection;
    if (selection == null) return;
    final position = selection.extent;
    final document = context.document;
    final node = document.getNodeById(position.nodeId);
    if (node == null) return;

    if (node is TextNode) {
      if (node.text.text.isEmpty &&
          node.indent > 0 &&
          _isInsideContainer(document, node)) {
        // Enter on an already-empty line inside a toggle's/callout's
        // content steps the line out to the container's own indent instead
        // of nesting yet another empty line — mirrors the outliner "second
        // Enter exits the list" convention.
        node.metadata['indent'] = node.indent - 1;
        executor.emit(DocumentEdited([node.id]));
        executor.emit(SelectionChanged());
        return;
      }

      if (node.text.text.isEmpty &&
          (_listBlockTypes.contains(node.blockType) ||
              node.blockType == 'blockquote')) {
        // Enter on an empty list/quote line ends it (Apple Notes): step out
        // one level if nested, else back to a plain paragraph.
        if (node.indent > 0) {
          node.metadata = {...node.metadata, 'indent': node.indent - 1};
        } else {
          node.metadata = _metadataForBlockType(node, 'paragraph');
        }
        executor.emit(DocumentEdited([node.id]));
        executor.emit(SelectionChanged());
        return;
      }

      final offset = (position.nodePosition as TextNodePosition).offset;
      final left = node.text.copyRange(0, offset);
      final right = node.text.copyRange(offset, node.text.text.length);
      node.text = left;

      final secondMetadata = Map<String, Object?>.from(node.metadata);
      // Enter at the very start of a heading pushes it down intact (an empty
      // line opens above); only a split mid/end-of-heading yields a paragraph.
      if (_headingBlockTypes.contains(node.blockType) && offset > 0) {
        secondMetadata['blockType'] = 'paragraph';
      }
      if (node.blockType == 'listItemTask') {
        secondMetadata['checked'] = false;
      }
      if (_containerBlockTypes.contains(node.blockType)) {
        secondMetadata['blockType'] = 'paragraph';
        secondMetadata.remove('collapsed');
        if (!node.isCollapsed) {
          // Enter on an *expanded* toggle's (or a callout's — never
          // collapsed, so always this branch) title line writes into it,
          // not another title below it — the rest of the title (and
          // everything typed after) becomes its first line of content,
          // nested one indent deeper (indent is what marks content as
          // "inside" a container for collapse/expand — see
          // quire_editor.dart's `_visibleNodes`).
          secondMetadata['indent'] = node.indent + 1;
        }
        // Collapsed: its content is hidden, so Enter can't mean "write
        // into it" — the new line lands as a plain sibling at the
        // container's own indent instead, same as node.indent above.
      }
      final newNode = TextNode(
        id: generateNodeId(),
        text: right,
        metadata: secondMetadata,
      );
      final insertAfterId =
          (_containerBlockTypes.contains(node.blockType) && node.isCollapsed)
          ? _lastNodeIdInContainerContent(document, node)
          : node.id;
      document.insertNodeAfter(insertAfterId, newNode);
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(newNode.id, const TextNodePosition(0)),
      );
      // A new line starts plain: bold/italic/etc. armed on the old line
      // don't carry over (a split-off tail keeps its own formatting).
      context.composer.composingAttributions = _typingAttributionsAt(right, 0);
      executor.emit(ComposingAttributionsChanged());
      executor.emit(DocumentEdited([node.id, newNode.id]));
    } else {
      final isUpstream =
          (position.nodePosition as UpstreamDownstreamNodePosition).isUpstream;
      final newNode = TextNode(id: generateNodeId(), text: AttributedText(''));
      if (isUpstream) {
        document.insertNodeBefore(node.id, newNode);
      } else {
        document.insertNodeAfter(node.id, newNode);
      }
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(newNode.id, const TextNodePosition(0)),
      );
      executor.emit(DocumentEdited([newNode.id]));
    }
    executor.emit(SelectionChanged());
  }
}

// --- ChangeSelectionRequest ---------------------------------------------

class ChangeSelectionRequest extends EditRequest {
  ChangeSelectionRequest(this.selection);
  final DocumentSelection? selection;
}

class _ChangeSelectionCommand extends EditCommand {
  _ChangeSelectionCommand(this.request);
  final ChangeSelectionRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    context.composer.selection = request.selection;
    executor.emit(SelectionChanged());

    final selection = request.selection;
    // Mutable: toggling a style on a bare caret adds to this set in place.
    Set<Attribution> newComposing = {};
    if (selection != null && selection.isCollapsed) {
      final node = context.document.getNodeById(selection.extent.nodeId);
      final position = selection.extent.nodePosition;
      if (node is TextNode && position is TextNodePosition) {
        newComposing = _typingAttributionsAt(node.text, position.offset);
      }
    }
    if (!_setEquals(context.composer.composingAttributions, newComposing)) {
      context.composer.composingAttributions = newComposing;
      executor.emit(ComposingAttributionsChanged());
    }
  }
}

/// The formatting a character typed at [offset] should inherit: the
/// character *before* the caret (so typing at the end of a bold run stays
/// bold), or the one after it at the very start of a node. Links and inline
/// code never extend by typing at their edge (a markdown `code` shortcut
/// relies on typing on afterwards leaving the code style).
Set<Attribution> _typingAttributionsAt(AttributedText text, int offset) {
  if (offset <= 0) return text.attributionsAt(0);
  return text
      .attributionsAt(offset - 1)
      .where(
        (a) => a.name != 'link' && a.name != 'noteLink' && a.name != 'code',
      )
      .toSet();
}

bool _setEquals(Set<Attribution> a, Set<Attribution> b) =>
    a.length == b.length && a.containsAll(b);

// --- ToggleAttributionRequest ---------------------------------------------

class ToggleAttributionRequest extends EditRequest {
  ToggleAttributionRequest(this.attribution);
  final Attribution attribution;
}

class _ToggleAttributionCommand extends EditCommand {
  _ToggleAttributionCommand(this.request);
  final ToggleAttributionRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final selection = context.composer.selection;
    if (selection == null) return;
    final a = request.attribution;

    if (selection.isCollapsed) {
      final has = context.composer.composingAttributions.any((x) => x == a);
      if (has) {
        context.composer.composingAttributions.removeWhere((x) => x == a);
      } else {
        context.composer.composingAttributions.removeWhere(
          (x) => x.conflictsWith(a),
        );
        context.composer.composingAttributions.add(a);
      }
      executor.emit(ComposingAttributionsChanged());
      return;
    }

    final document = context.document;
    final (startPos, endPos) = selection.normalize(document);
    final startIndex = document.getNodeIndexById(startPos.nodeId);
    final endIndex = document.getNodeIndexById(endPos.nodeId);

    (int, int)? segmentOf(int i, DocumentNode node) {
      if (node is! TextNode) return null;
      final segStart = i == startIndex
          ? (startPos.nodePosition as TextNodePosition).offset
          : 0;
      final segEnd = i == endIndex
          ? (endPos.nodePosition as TextNodePosition).offset
          : node.text.text.length;
      if (segEnd <= segStart) return null;
      return (segStart, segEnd);
    }

    var allHave = true;
    for (var i = startIndex; i <= endIndex; i++) {
      final node = document.getNodeAt(i);
      final seg = segmentOf(i, node);
      if (seg == null) continue;
      if (!(node as TextNode).text.hasAttributionThroughout(
        a,
        seg.$1,
        seg.$2,
      )) {
        allHave = false;
        break;
      }
    }

    final changedIds = <String>[];
    for (var i = startIndex; i <= endIndex; i++) {
      final node = document.getNodeAt(i);
      final seg = segmentOf(i, node);
      if (seg == null) continue;
      final textNode = node as TextNode;
      textNode.text = allHave
          ? textNode.text.removeAttribution(a, seg.$1, seg.$2)
          : textNode.text.addAttribution(a, seg.$1, seg.$2);
      changedIds.add(textNode.id);
    }
    if (changedIds.isNotEmpty) executor.emit(DocumentEdited(changedIds));
  }
}

// --- ChangeBlockTypeRequest / ChangeIndentRequest -----------------------

class ChangeBlockTypeRequest extends EditRequest {
  ChangeBlockTypeRequest(this.blockType);
  final String blockType;
}

class ChangeIndentRequest extends EditRequest {
  /// [nestLists] is the Tab-key behaviour: an indented numbered item that
  /// follows another list item becomes a bullet under it, and a callout or
  /// toggle takes its content along instead of leaving it behind.
  ChangeIndentRequest(this.delta, {this.nestLists = false});
  final int delta;
  final bool nestLists;
}

Iterable<TextNode> _textNodesInSelection(EditContext context) sync* {
  final selection = context.composer.selection;
  if (selection == null) return;
  final document = context.document;
  final (startPos, endPos) = selection.normalize(document);
  final startIndex = document.getNodeIndexById(startPos.nodeId);
  final endIndex = document.getNodeIndexById(endPos.nodeId);
  for (var i = startIndex; i <= endIndex; i++) {
    final node = document.getNodeAt(i);
    if (node is TextNode) yield node;
  }
}

/// [node]'s metadata with `blockType` set to [blockType]. `checked` only
/// means anything on a task item, so it's dropped on the way out — a
/// reverted node comes back as a plain paragraph rather than one carrying an
/// invisible tick that reappears if the type is applied again.
Map<String, Object?> _metadataForBlockType(TextNode node, String blockType) {
  final metadata = {...node.metadata, 'blockType': blockType};
  if (blockType != 'listItemTask') metadata.remove('checked');
  if (blockType != 'code') metadata.remove('language');
  return metadata;
}

class _ChangeBlockTypeCommand extends EditCommand {
  _ChangeBlockTypeCommand(this.request);
  final ChangeBlockTypeRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final selected = _textNodesInSelection(context).toList();
    if (selected.length > 1 &&
        _containerBlockTypes.contains(request.blockType) &&
        identical(
          context.document.containerOf(selected.first.id),
          context.document.containerOf(selected.last.id),
        )) {
      return _wrapInContainer(context, executor);
    }
    final document = context.document;
    final changedIds = <String>[];
    TextNode? lastNode;
    for (final node in selected) {
      if (_containerBlockTypes.contains(node.blockType) &&
          !_containerBlockTypes.contains(request.blockType)) {
        // Unwrapping a toggle/callout lets its content out with it, rather
        // than leaving it indented under a line that no longer owns it.
        changedIds.addAll(_outdentContent(document, node));
      }
      node.metadata = _metadataForBlockType(node, request.blockType);
      changedIds.add(node.id);
      lastNode = node;
    }
    if (changedIds.isEmpty) return;

    // Picking a block (checklist, toggle, ...) from the plus menu converts
    // the current line in place — if that line is also the last one in the
    // document, there's nowhere left for the caret to go to keep writing
    // outside the new block. Give it a line, same as InsertNodeRequest does
    // for a non-text block. Reverting to 'paragraph' isn't a plus-menu pick,
    // so it's excluded.
    if (request.blockType != 'paragraph' &&
        changedIds.length == 1 &&
        lastNode != null &&
        document.getNodeAfterInContainer(lastNode.id) == null) {
      final paragraph = TextNode(
        id: generateNodeId(),
        text: AttributedText(''),
      );
      document.insertNodeAfter(lastNode.id, paragraph);
      changedIds.add(paragraph.id);
    }

    executor.emit(DocumentEdited(changedIds));
  }

  /// Several lines turned into a toggle/callout become *one*: the first line
  /// is its title, everything after it (images and tables included) its
  /// content, keeping its own relative nesting.
  void _wrapInContainer(EditContext context, CommandExecutor executor) {
    final document = context.document;
    final (_, endPos) = context.composer.selection!.normalize(document);
    final title = _textNodesInSelection(context).first;
    final siblings = document.containerOf(title.id);
    // Same container only: a table's own cell lines are not this box's.
    bool sameLevel(DocumentNode n) =>
        identical(document.containerOf(n.id), siblings);
    final order = document.nodesInDocumentOrder;
    final endIndex = document.getNodeIndexById(endPos.nodeId);
    final content = [
      for (var i = document.getNodeIndexById(title.id) + 1; i <= endIndex; i++)
        if (sameLevel(order[i])) order[i],
    ];
    if (content.isEmpty) return;
    // Whatever was nested under the last selected line travels with it.
    final lastIndent = content.last.indent;
    for (var i = endIndex + 1; i < order.length; i++) {
      if (!sameLevel(order[i])) continue;
      if (order[i].indent <= lastIndent) break;
      content.add(order[i]);
    }
    final shallowest = content.map((n) => n.indent).reduce(math.min);
    final shift = title.indent + 1 - shallowest;
    title.metadata = _metadataForBlockType(title, request.blockType)
      ..remove('collapsed');
    for (final node in content) {
      node.metadata = {
        ...node.metadata,
        'indent': (node.indent + shift).clamp(0, 8),
      };
    }
    final changedIds = [title.id, for (final n in content) n.id];
    // Somewhere to keep writing outside the new box, as for a single line.
    if (document.getNodeAfterInContainer(content.last.id) == null) {
      final paragraph = TextNode(
        id: generateNodeId(),
        text: AttributedText(''),
        metadata: {if (title.indent > 0) 'indent': title.indent},
      );
      document.insertNodeAfter(content.last.id, paragraph);
      changedIds.add(paragraph.id);
    }
    executor.emit(DocumentEdited(changedIds));
  }
}

/// Outdents the content run of [container] by one level; returns the ids.
List<String> _outdentContent(MutableDocument document, TextNode container) {
  final ids = <String>[];
  var next = document.getNodeAfter(container.id);
  while (next != null && next.indent > container.indent) {
    next.metadata = {...next.metadata, 'indent': next.indent - 1};
    ids.add(next.id);
    next = document.getNodeAfter(next.id);
  }
  return ids;
}

class _ChangeIndentCommand extends EditCommand {
  _ChangeIndentCommand(this.request);
  final ChangeIndentRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final changedIds = <String>[];
    final document = context.document;
    final selected = _textNodesInSelection(context).toList();
    final selectedIds = {for (final n in selected) n.id};
    for (final node in selected) {
      final oldIndent = node.indent;
      final newIndent = (oldIndent + request.delta).clamp(0, 8);
      final metadata = {...node.metadata, 'indent': newIndent};
      if (request.nestLists && request.delta > 0) {
        final before = document.getNodeBefore(node.id);
        if (node.blockType == 'listItemOrdered' &&
            before is TextNode &&
            before.blockType.startsWith('listItem')) {
          metadata['blockType'] = 'listItemUnordered';
        }
        if (_containerBlockTypes.contains(node.blockType)) {
          var next = document.getNodeAfter(node.id);
          while (next != null && next.indent > oldIndent) {
            if (!selectedIds.contains(next.id)) {
              final shifted = (next.indent + request.delta).clamp(0, 8);
              next.metadata = {...next.metadata, 'indent': shifted};
              changedIds.add(next.id);
            }
            next = document.getNodeAfter(next.id);
          }
        }
      }
      node.metadata = metadata;
      changedIds.add(node.id);
    }
    if (changedIds.isNotEmpty) executor.emit(DocumentEdited(changedIds));
  }
}

// --- ChangeTextAlignRequest ----------------------------------------------

class ChangeTextAlignRequest extends EditRequest {
  ChangeTextAlignRequest(this.align);
  final String align;
}

class _ChangeTextAlignCommand extends EditCommand {
  _ChangeTextAlignCommand(this.request);
  final ChangeTextAlignRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final changedIds = <String>[];
    for (final node in _textNodesInSelection(context)) {
      node.metadata = {...node.metadata, 'textAlign': request.align};
      changedIds.add(node.id);
    }
    if (changedIds.isNotEmpty) executor.emit(DocumentEdited(changedIds));
  }
}

// --- ChangeLineSpacingRequest ----------------------------------------------

class ChangeLineSpacingRequest extends EditRequest {
  ChangeLineSpacingRequest(this.spacing);
  final double spacing;
}

class _ChangeLineSpacingCommand extends EditCommand {
  _ChangeLineSpacingCommand(this.request);
  final ChangeLineSpacingRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final changedIds = <String>[];
    final clamped = request.spacing.clamp(1.0, 2.5);
    for (final node in _textNodesInSelection(context)) {
      node.metadata = {...node.metadata, 'lineSpacing': clamped};
      changedIds.add(node.id);
    }
    if (changedIds.isNotEmpty) executor.emit(DocumentEdited(changedIds));
  }
}

// --- InsertNodeRequest / DeleteNodeRequest -------------------------------

class InsertNodeRequest extends EditRequest {
  InsertNodeRequest(this.node, {this.afterNodeId});
  final DocumentNode node;
  final String? afterNodeId;
}

class _InsertNodeCommand extends EditCommand {
  _InsertNodeCommand(this.request);
  final InsertNodeRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final document = context.document;
    final node = request.node;
    // An anchor that no longer exists means "at the end", never a throw.
    final anchor = request.afterNodeId;
    var after = anchor == null || document.getNodeById(anchor) == null
        ? null
        : anchor;
    // Tables don't nest: one aimed into a cell goes after the whole table.
    if (node is TableNode && after != null) {
      after = document.topLevelIdOf(after);
    }
    // A block dropped into a toggle/callout joins it: it takes the depth of
    // the line it follows, unless the caller already chose one.
    final indent = after == null ? 0 : document.nestingAfter(after);
    if (indent > 0 &&
        node is! TextNode &&
        !node.metadata.containsKey('indent')) {
      node.metadata = {...node.metadata, 'indent': indent};
    }
    if (after != null) {
      document.insertNodeAfter(after, node);
    } else {
      document.insertNodeAt(document.nodes.length, node);
    }
    final changedIds = [node.id];

    // A non-text block (image, rule) needs somewhere for the caret to land
    // next — add a trailing empty paragraph unless one is already there, and
    // put the caret in it either way.
    if (node is! TextNode) {
      var next = document.getNodeAfterInContainer(node.id);
      if (next is! TextNode) {
        final paragraph = TextNode(
          id: generateNodeId(),
          text: AttributedText(''),
          metadata: node.indent > 0 ? {'indent': node.indent} : null,
        );
        document.insertNodeAfter(node.id, paragraph);
        changedIds.add(paragraph.id);
        next = paragraph;
      }
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(next.id, const TextNodePosition(0)),
      );
      executor.emit(SelectionChanged());
    }

    executor.emit(DocumentEdited(changedIds));
  }
}

class DeleteNodeRequest extends EditRequest {
  DeleteNodeRequest(this.nodeId);
  final String nodeId;
}

class _DeleteNodeCommand extends EditCommand {
  _DeleteNodeCommand(this.request);
  final DeleteNodeRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    context.document.deleteNode(request.nodeId);
    final selection = context.composer.selection;
    if (selection != null &&
        (selection.base.nodeId == request.nodeId ||
            selection.extent.nodeId == request.nodeId)) {
      context.composer.selection = null;
      executor.emit(SelectionChanged());
    }
    executor.emit(DocumentEdited([request.nodeId]));
  }
}

// --- MergeWithPreviousNodeRequest ---------------------------------------

/// Merges the node identified by [nodeId] into the node immediately before
/// it. If the previous node is a [TextNode], its text is joined with the
/// (only-if-also-text) target node's text and the caret lands at the join
/// point; otherwise the previous node is simply deleted and the caret lands
/// at the start of [nodeId].
///
/// If [nodeId] is the first node in its container, there is nothing to merge
/// into — backspace there instead unwinds the node's own formatting one step
/// at a time (dedent, then drop the block type back to a plain paragraph).
/// That's what merging already does for every *other* line: the merged-away
/// node's formatting doesn't survive the join, so a list/heading item loses
/// it the moment it's backspaced into the line above. The first line has no
/// line above to fall into, so without this it would otherwise take a trip
/// back to the toolbar to clear the same formatting.
class MergeWithPreviousNodeRequest extends EditRequest {
  MergeWithPreviousNodeRequest(this.nodeId);
  final String nodeId;
}

class _MergeWithPreviousNodeCommand extends EditCommand {
  _MergeWithPreviousNodeCommand(this.request);
  final MergeWithPreviousNodeRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final document = context.document;
    final node = document.getNodeById(request.nodeId);
    if (node == null) return;
    // A sibling in [node]'s own container, not `getNodeBefore`'s document-
    // order predecessor — the latter would dive into a preceding table's
    // last cell instead of treating the table itself as "the node above".
    final previous = document.getNodeBeforeInContainer(request.nodeId);
    if (previous == null) {
      if (node is TextNode) {
        if (node.indent > 0) {
          node.metadata = {...node.metadata, 'indent': node.indent - 1};
          executor.emit(DocumentEdited([node.id]));
        } else if (node.blockType != 'paragraph') {
          node.metadata = _metadataForBlockType(node, 'paragraph');
          executor.emit(DocumentEdited([node.id]));
        }
      }
      return;
    }

    if (node is TextNode) {
      final isList = _listBlockTypes.contains(node.blockType);
      // Backspace at the start peels one layer at a time, as in Apple Notes:
      // an emptied list line loses its marker first (keeping its indent),
      // then indent steps back, and only a flush plain line merges upward.
      // A non-empty nested list line just outdents and keeps its marker.
      if (isList || (node.indent > 0 && !_leavesContainer(document, node))) {
        if (isList && node.text.text.isEmpty) {
          node.metadata = _metadataForBlockType(node, 'paragraph');
        } else if (node.indent > 0) {
          node.metadata = {...node.metadata, 'indent': node.indent - 1};
        } else {
          node.metadata = _metadataForBlockType(node, 'paragraph');
        }
        executor.emit(DocumentEdited([node.id]));
        return;
      }
    }

    if (previous is TextNode && node is TextNode) {
      final joinOffset = previous.text.text.length;
      previous.text = _concatText(previous.text, node.text);
      document.deleteNode(node.id);
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(previous.id, TextNodePosition(joinOffset)),
      );
      executor.emit(DocumentEdited([previous.id, node.id]));
    } else {
      document.deleteNode(previous.id);
      context.composer.selection = DocumentSelection.collapsed(_startOf(node));
      executor.emit(DocumentEdited([previous.id]));
    }
    executor.emit(SelectionChanged());
  }
}

// --- ToggleTaskCheckedRequest --------------------------------------------

class ToggleTaskCheckedRequest extends EditRequest {
  ToggleTaskCheckedRequest(this.nodeId);
  final String nodeId;
}

class _ToggleTaskCheckedCommand extends EditCommand {
  _ToggleTaskCheckedCommand(this.request);
  final ToggleTaskCheckedRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final node = context.document.getNodeById(request.nodeId);
    if (node is! TextNode) return;
    node.metadata = {...node.metadata, 'checked': !node.isChecked};
    executor.emit(DocumentEdited([node.id]));
  }
}

// --- RemoveAttributionInRangeRequest -------------------------------------

/// Strips [attribution] from `[start, end)` of [nodeId]'s text outright —
/// unlike [ToggleAttributionRequest], this doesn't read the current
/// selection or toggle based on it; the caller already knows exactly which
/// range to clear (e.g. a link about to be edited, invalidating it).
class RemoveAttributionInRangeRequest extends EditRequest {
  RemoveAttributionInRangeRequest(
    this.nodeId,
    this.attribution,
    this.start,
    this.end,
  );
  final String nodeId;
  final Attribution attribution;
  final int start;
  final int end;
}

class _RemoveAttributionInRangeCommand extends EditCommand {
  _RemoveAttributionInRangeCommand(this.request);
  final RemoveAttributionInRangeRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final node = context.document.getNodeById(request.nodeId);
    if (node is! TextNode) return;
    node.text = node.text.removeAttribution(
      request.attribution,
      request.start,
      request.end,
    );
    executor.emit(DocumentEdited([node.id]));
  }
}

// --- ToggleCollapsedRequest --------------------------------------------

class ToggleCollapsedRequest extends EditRequest {
  ToggleCollapsedRequest(this.nodeId);
  final String nodeId;
}

class _ToggleCollapsedCommand extends EditCommand {
  _ToggleCollapsedCommand(this.request);
  final ToggleCollapsedRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final node = context.document.getNodeById(request.nodeId);
    if (node is! TextNode) return;
    node.metadata = {...node.metadata, 'collapsed': !node.isCollapsed};
    executor.emit(DocumentEdited([node.id]));
  }
}

// --- SetAttributionRequest -----------------------------------------------

/// Applies the attribution [name] with [value] over the selection, replacing
/// any other value of the same name — or clears it when [value] is null.
/// Unlike [ToggleAttributionRequest] this *names* the state it wants, so
/// picking the colour already on the text does not remove it. With a
/// collapsed selection it arms (or disarms) the composing attributions.
class SetAttributionRequest extends EditRequest {
  SetAttributionRequest(this.name, this.value);
  final String name;
  final Map<String, Object?>? value;
}

class _SetAttributionCommand extends EditCommand {
  _SetAttributionCommand(this.request);
  final SetAttributionRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final selection = context.composer.selection;
    if (selection == null) return;
    final value = request.value;
    final attribution = value == null
        ? null
        : Attribution(request.name, value: value);

    if (selection.isCollapsed) {
      context.composer.composingAttributions.removeWhere(
        (x) => x.name == request.name,
      );
      if (attribution != null) {
        context.composer.composingAttributions.add(attribution);
      }
      executor.emit(ComposingAttributionsChanged());
      return;
    }

    final document = context.document;
    final (startPos, endPos) = selection.normalize(document);
    final startIndex = document.getNodeIndexById(startPos.nodeId);
    final endIndex = document.getNodeIndexById(endPos.nodeId);
    final changedIds = <String>[];
    for (var i = startIndex; i <= endIndex; i++) {
      final node = document.getNodeAt(i);
      if (node is! TextNode) continue;
      final segStart = i == startIndex
          ? (startPos.nodePosition as TextNodePosition).offset
          : 0;
      final segEnd = i == endIndex
          ? (endPos.nodePosition as TextNodePosition).offset
          : node.text.text.length;
      if (segEnd <= segStart) continue;
      if (attribution != null) {
        node.text = node.text.addAttribution(attribution, segStart, segEnd);
      } else {
        // removeAttribution matches by equality, so strip each distinct
        // value of this name that overlaps the range.
        for (final span in node.text.spans.toList()) {
          if (span.attribution.name != request.name) continue;
          node.text = node.text.removeAttribution(
            span.attribution,
            segStart,
            segEnd,
          );
        }
      }
      changedIds.add(node.id);
    }
    if (changedIds.isNotEmpty) executor.emit(DocumentEdited(changedIds));
  }
}

// --- SetNodeMetadataRequest ------------------------------------------------

/// Sets (or, with a null [value], removes) one metadata key on [nodeId] — a
/// code block's `language`, say.
class SetNodeMetadataRequest extends EditRequest {
  SetNodeMetadataRequest(this.nodeId, this.key, this.value);
  final String nodeId;
  final String key;
  final Object? value;
}

class _SetNodeMetadataCommand extends EditCommand {
  _SetNodeMetadataCommand(this.request);
  final SetNodeMetadataRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final node = context.document.getNodeById(request.nodeId);
    if (node == null) return;
    final metadata = {...node.metadata};
    if (request.value == null) {
      metadata.remove(request.key);
    } else {
      metadata[request.key] = request.value;
    }
    node.metadata = metadata;
    executor.emit(DocumentEdited([node.id]));
  }
}

// --- Block moves, duplicates and deletes ----------------------------------

/// The nodes that travel with [nodeId] when it is moved, copied or deleted as
/// one block: the node itself plus every node right after it, in the same
/// container, indented deeper (a toggle's contents, a list item's children).
List<DocumentNode> blockOf(MutableDocument document, String nodeId) {
  final container = document.containerOf(nodeId);
  if (container == null) return const [];
  final start = container.indexWhere((n) => n.id == nodeId);
  if (start < 0) return const [];
  final indent = container[start].indent;
  var end = start + 1;
  while (end < container.length && container[end].indent > indent) {
    end++;
  }
  return container.sublist(start, end);
}

/// The first node of the sibling block just before (`-1`) or after (`1`)
/// [nodeId]'s block, or null when there is none at the same depth — the first
/// child of a toggle has no sibling above it, and moving out of a container
/// is not a move this editor offers.
DocumentNode? siblingBlockHead(
  MutableDocument document,
  String nodeId,
  int direction,
) {
  final container = document.containerOf(nodeId);
  if (container == null) return null;
  final index = container.indexWhere((n) => n.id == nodeId);
  if (index < 0) return null;
  final indent = container[index].indent;
  if (direction < 0) {
    for (var i = index - 1; i >= 0; i--) {
      if (container[i].indent == indent) return container[i];
      if (container[i].indent < indent) return null;
    }
    return null;
  }
  final end = index + blockOf(document, nodeId).length;
  if (end >= container.length) return null;
  return container[end].indent == indent ? container[end] : null;
}

/// Moves [nodeId]'s block past [steps] sibling blocks (negative = up). Stops
/// at the first end it hits rather than failing, so a drag that overshoots
/// lands on the last slot.
class MoveBlockRequest extends EditRequest {
  MoveBlockRequest(this.nodeId, this.steps);
  final String nodeId;
  final int steps;
}

class _MoveBlockCommand extends EditCommand {
  _MoveBlockCommand(this.request);
  final MoveBlockRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final document = context.document;
    if (request.steps == 0) return;
    final direction = request.steps < 0 ? -1 : 1;
    final changedIds = <String>{};
    for (var i = 0; i < request.steps.abs(); i++) {
      final sibling = siblingBlockHead(document, request.nodeId, direction);
      if (sibling == null) break;
      final container = document.containerOf(request.nodeId)!;
      final block = blockOf(document, request.nodeId);
      final other = blockOf(document, sibling.id);
      final from = container.indexOf(block.first);
      final lo = direction < 0 ? container.indexOf(other.first) : from;
      final hi = direction < 0
          ? from + block.length
          : container.indexOf(other.first) + other.length;
      final first = direction < 0 ? block : other;
      final second = direction < 0 ? other : block;
      container.replaceRange(lo, hi, [...first, ...second]);
      changedIds.addAll([...block, ...other].map((n) => n.id));
    }
    if (changedIds.isEmpty) return;
    // The container list was reordered in place; refresh the order caches.
    document.reindexNestedNodes();
    executor.emit(DocumentEdited(changedIds.toList()));
  }
}

void _reissueIds(DocumentNode node) {
  node.id = generateNodeId();
  if (node is TableNode) {
    for (final row in node.rows) {
      for (final cell in row.cells) {
        for (final n in cell.nodes) {
          _reissueIds(n);
        }
      }
    }
  }
}

/// Inserts a copy of [nodeId]'s block right after it, with fresh ids, and
/// puts the caret in the copy's first text line.
class DuplicateBlockRequest extends EditRequest {
  DuplicateBlockRequest(this.nodeId);
  final String nodeId;
}

class _DuplicateBlockCommand extends EditCommand {
  _DuplicateBlockCommand(this.request);
  final DuplicateBlockRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final document = context.document;
    final block = blockOf(document, request.nodeId);
    if (block.isEmpty) return;
    final copies = [
      for (final n in block)
        nodeFromJson(
          jsonDecode(jsonEncode(n.toJson())) as Map<String, Object?>,
        ),
    ];
    var anchor = block.last.id;
    for (final copy in copies) {
      _reissueIds(copy);
      document.insertNodeAfter(anchor, copy);
      anchor = copy.id;
    }
    final firstText = [
      for (final c in copies)
        if (c is TextNode) c,
    ].firstOrNull;
    if (firstText != null) {
      context.composer.selection = DocumentSelection.collapsed(
        DocumentPosition(firstText.id, const TextNodePosition(0)),
      );
      executor.emit(SelectionChanged());
    }
    executor.emit(DocumentEdited(copies.map((n) => n.id).toList()));
  }
}

/// Deletes [nodeId]'s whole block. The document is never left without a line
/// to type in: if nothing remains, an empty paragraph takes its place.
class DeleteBlockRequest extends EditRequest {
  DeleteBlockRequest(this.nodeId);
  final String nodeId;
}

class _DeleteBlockCommand extends EditCommand {
  _DeleteBlockCommand(this.request);
  final DeleteBlockRequest request;

  @override
  void execute(EditContext context, CommandExecutor executor) {
    final document = context.document;
    final block = blockOf(document, request.nodeId);
    if (block.isEmpty) return;
    final container = document.containerOf(request.nodeId)!;
    final index = container.indexOf(block.first);
    final ids = block.map((n) => n.id).toList();
    for (final n in block) {
      document.deleteNode(n.id);
    }
    final changed = [...ids];
    DocumentNode? landing;
    if (container.isEmpty) {
      landing = TextNode(id: generateNodeId(), text: AttributedText(''));
      container.add(landing);
      document.reindexNestedNodes();
      changed.add(landing.id);
    } else {
      landing = container[index < container.length ? index : index - 1];
    }
    context.composer.selection = landing is TextNode
        ? DocumentSelection.collapsed(
            DocumentPosition(landing.id, const TextNodePosition(0)),
          )
        : null;
    executor.emit(SelectionChanged());
    executor.emit(DocumentEdited(changed));
  }
}

// --- Default handlers ------------------------------------------------

final List<EditRequestHandler> defaultRequestHandlers = [
  (request) =>
      request is InsertTextRequest ? _InsertTextCommand(request) : null,
  (request) => request is InsertRichContentRequest
      ? _InsertRichContentCommand(request)
      : null,
  (request) =>
      request is DeleteSelectionRequest ? _DeleteSelectionCommand() : null,
  (request) => request is InsertNewlineRequest ? _InsertNewlineCommand() : null,
  (request) => request is ChangeSelectionRequest
      ? _ChangeSelectionCommand(request)
      : null,
  (request) => request is ToggleAttributionRequest
      ? _ToggleAttributionCommand(request)
      : null,
  (request) => request is ChangeBlockTypeRequest
      ? _ChangeBlockTypeCommand(request)
      : null,
  (request) =>
      request is ChangeIndentRequest ? _ChangeIndentCommand(request) : null,
  (request) => request is ChangeTextAlignRequest
      ? _ChangeTextAlignCommand(request)
      : null,
  (request) => request is ChangeLineSpacingRequest
      ? _ChangeLineSpacingCommand(request)
      : null,
  (request) =>
      request is InsertNodeRequest ? _InsertNodeCommand(request) : null,
  (request) =>
      request is DeleteNodeRequest ? _DeleteNodeCommand(request) : null,
  (request) => request is MergeWithPreviousNodeRequest
      ? _MergeWithPreviousNodeCommand(request)
      : null,
  (request) => request is ToggleTaskCheckedRequest
      ? _ToggleTaskCheckedCommand(request)
      : null,
  (request) => request is ToggleCollapsedRequest
      ? _ToggleCollapsedCommand(request)
      : null,
  (request) => request is RemoveAttributionInRangeRequest
      ? _RemoveAttributionInRangeCommand(request)
      : null,
  (request) =>
      request is SetAttributionRequest ? _SetAttributionCommand(request) : null,
  (request) => request is SetNodeMetadataRequest
      ? _SetNodeMetadataCommand(request)
      : null,
  (request) => request is MoveBlockRequest ? _MoveBlockCommand(request) : null,
  (request) =>
      request is DuplicateBlockRequest ? _DuplicateBlockCommand(request) : null,
  (request) =>
      request is DeleteBlockRequest ? _DeleteBlockCommand(request) : null,
  ...tableRequestHandlers,
];
