import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/widgets/show_dialog_disposing.dart';

class _TrackedController extends TextEditingController {
  bool isDisposed = false;

  @override
  void dispose() {
    isDisposed = true;
    super.dispose();
  }
}

void main() {
  testWidgets(
      'disposes controllers only after the exit animation, with no errors',
      (tester) async {
    final controller = _TrackedController();
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await showDialogDisposing<String>(
              context: context,
              disposables: [controller],
              builder: (context) => AlertDialog(
                content: TextField(controller: controller),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(controller.text),
                    child: const Text('Save'),
                  ),
                ],
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'hello');
    expect(controller.isDisposed, isFalse);

    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(result, 'hello');
    expect(controller.isDisposed, isFalse);

    await tester.pumpAndSettle();
    expect(controller.isDisposed, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposes when the dialog is dismissed with the barrier',
      (tester) async {
    final controller = _TrackedController();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialogDisposing<void>(
              context: context,
              disposables: [controller],
              builder: (context) => AlertDialog(
                content: TextField(controller: controller),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    expect(controller.isDisposed, isTrue);
    expect(tester.takeException(), isNull);
  });
}
