import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// makes the text under it selectable and copyable (drag with a mouse, press
/// and hold on a phone). Every page gets one from [selectablePages] in the
/// theme, every dialog and sheet from [showAppDialog] and [showAppSheet].
/// For something that's dragged by press and hold, wrap it in
/// [SelectionContainer.disabled].
class AppSelectionArea extends StatefulWidget {
  const AppSelectionArea({required this.child, super.key});

  final Widget child;

  @override
  State<AppSelectionArea> createState() => _AppSelectionAreaState();
}

class _AppSelectionAreaState extends State<AppSelectionArea> {
  final _content = GlobalKey();
  late final _delegate =
      _LinesDelegate(() => _content.currentContext?.findRenderObject());

  @override
  void dispose() {
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SelectionArea(
      child: SelectionContainer(
          delegate: _delegate,
          child: KeyedSubtree(key: _content, child: widget.child)));
}

/// Flutter joins separate pieces of text with nothing between them
/// ("INV-0042Paid\$180.00"). This copies them the way they look: what's on
/// one line stays on one line, and the rest goes on new lines.
class _LinesDelegate extends StaticSelectionContainerDelegate {
  _LinesDelegate(this.content);

  final RenderObject? Function() content;

  @override
  SelectedContent? getSelectedContent() {
    final pieces = <(Rect, String)>[];
    void collect(RenderObject object) {
      if (object is RenderParagraph && object.attached && object.hasSize) {
        final all = object.text.toPlainText(includeSemanticsLabels: false);
        // the only way to ask a paragraph what's highlighted in it
        // ignore: invalid_use_of_visible_for_testing_member
        for (final part in object.selections) {
          if (!part.isValid || part.isCollapsed) continue;
          final boxes = object.getBoxesForSelection(part);
          if (boxes.isEmpty) continue;
          pieces.add((
            MatrixUtils.transformRect(
                object.getTransformTo(null), boxes.first.toRect()),
            part.textInside(all),
          ));
        }
      }
      object.visitChildren(collect);
    }

    final root = content();
    if (root != null) collect(root);
    if (pieces.isEmpty) return super.getSelectedContent();

    pieces.sort((a, b) => a.$1.center.dy.compareTo(b.$1.center.dy));
    final lines = <List<(Rect, String)>>[];
    for (final piece in pieces) {
      final line = lines.isEmpty ? null : lines.last.first.$1;
      if (line != null && piece.$1.center.dy < line.bottom) {
        lines.last.add(piece);
      } else {
        lines.add([piece]);
      }
    }
    return SelectedContent(
        plainText: lines
            .map((line) => (line
                  ..sort((a, b) => a.$1.left.compareTo(b.$1.left)))
                .map((piece) => piece.$2)
                .join(' '))
            .join('\n'));
  }
}

/// the normal page transitions, with each page's text selectable
PageTransitionsTheme selectablePages() => PageTransitionsTheme(builders: {
      for (final entry in const PageTransitionsTheme().builders.entries)
        entry.key: _SelectablePages(entry.value),
    });

class _SelectablePages extends PageTransitionsBuilder {
  const _SelectablePages(this.inner);

  final PageTransitionsBuilder inner;

  @override
  Duration get transitionDuration => inner.transitionDuration;

  @override
  Duration get reverseTransitionDuration => inner.reverseTransitionDuration;

  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      inner.delegatedTransition;

  @override
  Widget buildTransitions<T>(
          PageRoute<T> route,
          BuildContext context,
          Animation<double> animation,
          Animation<double> secondaryAnimation,
          Widget child) =>
      inner.buildTransitions(route, context, animation, secondaryAnimation,
          AppSelectionArea(child: child));
}

/// [showDialog], with the dialog's text selectable. Use this one everywhere.
Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) =>
    showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (context) => _DialogOnly(
          child: AppSelectionArea(child: Builder(builder: builder))),
    );

/// a dialog's widget fills the screen, and the selection area would take the
/// clicks around it that should close it. This lets them through.
class _DialogOnly extends SingleChildRenderObjectWidget {
  const _DialogOnly({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderDialogOnly();
}

class _RenderDialogOnly extends RenderProxyBox {
  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final trial = BoxHitTestResult();
    super.hitTest(trial, position: position);
    final onDialog = trial.path.any((entry) =>
        entry.target is RenderPhysicalShape ||
        entry.target is RenderPhysicalModel);
    return onDialog && super.hitTest(result, position: position);
  }
}

/// [showModalBottomSheet], with the sheet's text selectable
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool useSafeArea = false,
  bool? showDragHandle,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: isScrollControlled,
      useSafeArea: useSafeArea,
      showDragHandle: showDragHandle,
      builder: (context) => AppSelectionArea(child: Builder(builder: builder)),
    );
