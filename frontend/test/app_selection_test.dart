import 'dart:ui' show PointerDeviceKind;

import 'package:anchor/core/theme/app_theme.dart';
import 'package:anchor/shared/widgets/app_selection.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String copied;
  late int taps;

  Future<void> pump(WidgetTester tester) async {
    copied = '';
    taps = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(
        body: Column(children: [
          const Row(children: [Text('INV-0042'), SizedBox(width: 20), Text('Paid')]),
          const Text('12 Maple St'),
          Builder(
            builder: (context) => TextButton(
                onPressed: () {
                  taps++;
                  showAppDialog<void>(
                      context: context,
                      builder: (_) => const AlertDialog(
                          title: Text('Delete it?'),
                          content: Text('Everything goes')));
                },
                child: const Text('Open')),
          ),
        ]),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> dragCopy(WidgetTester tester, Finder from, Finder to) async {
    final mouse = await tester.startGesture(
        tester.getTopLeft(from) + const Offset(1, 5),
        kind: PointerDeviceKind.mouse);
    await tester.pump();
    await mouse.moveTo(tester.getBottomRight(to) - const Offset(1, 5));
    await tester.pump();
    await mouse.up();
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }

  testWidgets('a page copies with its lines kept apart', (tester) async {
    await pump(tester);
    await dragCopy(tester, find.text('INV-0042'), find.text('12 Maple St'));
    expect(copied, 'INV-0042 Paid\n12 Maple St');
  });

  testWidgets('dialogs copy too, and still close with a click outside',
      (tester) async {
    await pump(tester);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(taps, 1);
    await dragCopy(tester, find.text('Everything goes'), find.text('Everything goes'));
    expect(copied, 'Everything goes');
    await tester.tapAt(const Offset(5, 5), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('Delete it?'), findsNothing);
  });

  testWidgets('press and hold selects on a phone', (tester) async {
    await pump(tester);
    await tester.longPress(find.text('Paid'));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(copied, 'Paid');
  });

  testWidgets('a scrolling list beside a menu copies line by line',
      (tester) async {
    await pump(tester);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(
        body: Row(children: [
          // as in AppScaffold: without this, text in the page won't highlight
          SelectionContainer.disabled(
            child: SizedBox(
              width: 180,
              child: Column(children: [
                Expanded(child: ListView(children: const [Text('Team')])),
                const Text('Settings'),
              ]),
            ),
          ),
          Expanded(
            child: ListView(children: const [
              Text('Estimates'),
              Row(children: [
                Expanded(child: Column(children: [Text('Mulch'), Text('3 yards')])),
                Expanded(child: Column(children: [Text('180.00'), Text('each 60')])),
              ]),
            ]),
          ),
        ]),
      ),
    ));
    await tester.pumpAndSettle();
    await dragCopy(tester, find.text('Estimates'), find.text('each 60'));
    expect(copied, 'Estimates\nMulch 180.00\n3 yards each 60');
  }, variant: const TargetPlatformVariant(
      {TargetPlatform.windows, TargetPlatform.android}));
}
