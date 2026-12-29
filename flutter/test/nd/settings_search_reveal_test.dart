import 'package:flutter/material.dart';
import 'package:flutter_hbb/desktop/pages/settings/settings_index.dart';
import 'package:flutter_hbb/desktop/pages/settings/settings_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

void main() {
  test('settingsEntryTargetKey maps select-option hits to their parent row', () {
    for (final e in kSettingsIndex) {
      final key = settingsEntryTargetKey(e);
      if (e.desc == 'nd-desc:nd-set-row-access') {
        expect(key, 'nd-set-row-access');
      } else if (e.desc == 'nd-desc:nd-set-row-how-someone-gets-in') {
        expect(key, 'nd-set-row-how-someone-gets-in');
      } else if (e.desc == 'nd-desc:nd-set-row-which-password-works') {
        expect(key, 'nd-set-row-which-password-works');
      } else {
        expect(key, e.label);
      }
    }
  });

  testWidgets('reveal scrolls an off-screen SettingsRow into view and flashes it',
      (tester) async {
    final highlight = SettingsHighlightController();
    final scroll = ScrollController();
    addTearDown(highlight.dispose);
    addTearDown(scroll.dispose);

    await pumpScreen(
      tester,
      SettingsHighlightScope(
        notifier: highlight,
        child: SettingsGroupPage(
          title: 'Security',
          lead: 'Control access',
          controller: scroll,
          children: [
            for (var i = 0; i < 20; i++)
              SettingsRow(label: 'Setting $i', description: 'Row $i'),
            const SettingsSection(
              title: 'Target section',
              targetKey: 'target-section',
              children: [
                SettingsRow(
                  label: 'Deep target',
                  targetKey: 'deep-target',
                ),
              ],
            ),
          ],
        ),
      ),
      size: const Size(800, 400),
    );

    expect(scroll.offset, 0);

    // Reveal the row by its target key.
    highlight.reveal('deep-target', label: 'Deep target');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(scroll.offset, greaterThan(0),
        reason: 'expected the page to scroll down to Deep target');

    // During the slow flash, the highlight DecoratedBox is painted on the target.
    final targetFinder = find.ancestor(
      of: find.text('Deep target'),
      matching: find.byType(SettingsHighlightTarget),
    );
    expect(targetFinder, findsWidgets);
    expect(
      find.descendant(
        of: find.byWidgetPredicate(
          (w) =>
              w is SettingsHighlightTarget &&
              w.targets.contains('deep-target'),
        ),
        matching: find.byType(DecoratedBox),
      ),
      findsWidgets,
    );
    expect(highlight.target, 'deep-target');

    // After the flash completes, the controller clears automatically.
    await tester.pumpAndSettle();
    expect(highlight.target, isNull);

    // Selecting the same target again replays the flash.
    highlight.reveal('deep-target', label: 'Deep target');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(highlight.target, 'deep-target');
    await tester.pumpAndSettle();
    expect(highlight.target, isNull);
  });

  testWidgets('reveal highlights a SettingsSection target', (tester) async {
    final highlight = SettingsHighlightController();
    final scroll = ScrollController();
    addTearDown(highlight.dispose);
    addTearDown(scroll.dispose);

    await pumpScreen(
      tester,
      SettingsHighlightScope(
        notifier: highlight,
        child: SettingsGroupPage(
          title: 'Advanced',
          lead: 'Session defaults',
          controller: scroll,
          children: [
            for (var i = 0; i < 15; i++) SettingsRow(label: 'Row $i'),
            const SettingsSection(
              title: 'Default View Style',
              targetKey: 'Default View Style',
              children: [SettingsRow(label: 'Scale adaptive')],
            ),
          ],
        ),
      ),
      size: const Size(800, 400),
    );

    highlight.reveal('Default View Style', label: 'Default View Style');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(scroll.offset, greaterThan(0));
    expect(highlight.target, 'Default View Style');
    await tester.pumpAndSettle();
    expect(highlight.target, isNull);
  });
}
