import 'package:flutter/material.dart';

import 'quire_editor_controller.dart';

/// The table-editing menu, shared by [QuireToolbar]'s "Table" row and each
/// table's own settings button in [QuireEditor].
///
/// With the caret in this table the menu is about *that* cell: its row, its
/// column, the merges that would make a clean rectangle, then the table.
/// With the caret elsewhere the cell actions have no target, so instead of a
/// wall of disabled rows it offers only what needs none: add a row or column
/// at the end, delete the table.
class TableSettingsMenu extends StatelessWidget {
  const TableSettingsMenu({
    super.key,
    required this.controller,
    required this.tableId,
    this.icon = const Icon(Icons.settings_outlined),
    this.iconSize,
    this.padding = const EdgeInsets.all(8),
    this.tooltip = 'Table settings',
    this.child,
  });

  final QuireEditorController controller;
  final String tableId;
  final Widget icon;
  final double? iconSize;
  final EdgeInsetsGeometry padding;
  final String tooltip;

  /// Replaces the icon button: the whole widget opens the menu (the
  /// toolbar's labelled row uses this).
  final Widget? child;

  @override
  Widget build(BuildContext context) => PopupMenuButton<VoidCallback>(
    tooltip: tooltip,
    icon: child == null ? icon : null,
    iconSize: iconSize,
    padding: padding,
    onSelected: (action) => action(),
    itemBuilder: _items,
    child: child,
  );

  List<PopupMenuEntry<VoidCallback>> _items(BuildContext context) {
    // Focus may already have left the editor (the window lost focus, or the
    // button took it) and taken the focused node with it — the caret's
    // selection still says which cell the user is in.
    final caretId = controller.composer.selection?.extent.nodeId;
    if (controller.focusedNodeId == null && caretId != null) {
      controller.focusNode(caretId);
    }
    final cell = controller.focusedTableCell;
    final scheme = Theme.of(context).colorScheme;

    // The open menu takes focus, and the editor forgets its focused node when
    // focus leaves it — so by the time an item runs, the caret's cell would
    // be gone and every cell action a no-op. Put it back first.
    final focusedId = controller.focusedNodeId;
    PopupMenuItem<VoidCallback> item(
      String label,
      IconData icon,
      VoidCallback action, {
      Color? color,
    }) => PopupMenuItem(
      value: () {
        if (focusedId != null) controller.requestFocus(focusedId);
        action();
      },
      height: 40,
      child: Row(
        children: [
          Icon(icon, size: 18, color: color ?? scheme.onSurfaceVariant),
          const SizedBox(width: 12),
          Text(label, style: color == null ? null : TextStyle(color: color)),
        ],
      ),
    );

    PopupMenuEntry<VoidCallback> header(String label) => PopupMenuItem(
      enabled: false,
      height: 28,
      child: Text(
        label,
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    );

    final deleteTable = item(
      'Delete table',
      Icons.delete_outline,
      () => _confirmDelete(context),
      color: scheme.error,
    );

    if (cell == null || cell.table.id != tableId) {
      return [
        item(
          'Add row',
          Icons.table_rows_outlined,
          () => controller.addTableRowAtEnd(tableId),
        ),
        item(
          'Add column',
          Icons.view_column_outlined,
          () => controller.addTableColumnAtEnd(tableId),
        ),
        const PopupMenuDivider(),
        deleteTable,
      ];
    }

    return [
      header('ROW ${cell.row + 1}'),
      item('Insert above', Icons.north, controller.insertTableRowAbove),
      item('Insert below', Icons.south, controller.insertTableRowBelow),
      item('Delete row', Icons.remove, controller.deleteTableRow),
      const PopupMenuDivider(),
      header('COLUMN ${cell.column + 1}'),
      item('Insert left', Icons.west, controller.insertTableColumnLeft),
      item('Insert right', Icons.east, controller.insertTableColumnRight),
      item('Delete column', Icons.remove, controller.deleteTableColumn),
      if (controller.canMergeFocusedCellRight ||
          controller.canMergeFocusedCellDown ||
          controller.canSplitFocusedCell) ...[
        const PopupMenuDivider(),
        header('CELL'),
        if (controller.canMergeFocusedCellRight)
          item(
            'Merge with right',
            Icons.join_right,
            controller.mergeWithNextCell,
          ),
        if (controller.canMergeFocusedCellDown)
          item(
            'Merge with below',
            Icons.vertical_align_bottom,
            controller.mergeWithCellBelow,
          ),
        if (controller.canSplitFocusedCell)
          item('Split cell', Icons.call_split, controller.splitFocusedCell),
      ],
      const PopupMenuDivider(),
      deleteTable,
    ];
  }

  /// Deleting a table removes a chunk of content, so this asks first —
  /// undo covers it either way, but confirmation is the cheaper safety net
  /// against an accidental tap.
  Future<void> _confirmDelete(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete table?'),
        content: const Text('This removes the table and everything in it.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      controller.deleteTableById(tableId);
    }
  }
}
