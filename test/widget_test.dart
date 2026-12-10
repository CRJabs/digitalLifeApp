import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:digital_life_app/core/security_service.dart';
import 'package:digital_life_app/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('LifeApp renders desktop mobile-advisory gate cleanly', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(const LifeApp());

    expect(
      find.textContaining('made primarily for mobile use'),
      findsOneWidget,
    );
  });

  test('SecurityService safely ignores malformed timestamps and enforces cooldowns', () async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SharedPreferences.setMockInitialValues({
      'sec_reset_timestamps': ['corrupt-entry', '$nowMs'],
    });

    final sec = SecurityService();
    expect(await sec.canRequestPasswordReset(), isTrue);
    expect(await sec.getRemainingResetRequests(), equals(4));

    await sec.clearCooldown();
    for (int i = 0; i < 5; i++) {
      await sec.recordLoginAttempt(false);
    }
    expect(await sec.getLoginFailedAttempts(), equals(5));
    expect(await sec.getLoginCooldownRemaining(), greaterThan(0));

    await sec.recordLoginAttempt(true);
    expect(await sec.getLoginFailedAttempts(), equals(0));
    expect(await sec.getLoginCooldownRemaining(), equals(0));
  });
}
