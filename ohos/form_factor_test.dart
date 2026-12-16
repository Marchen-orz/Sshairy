import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/platform/device_form_factor.dart';

void main() {
  // Upstream Flutter does not define the OHOS enum value.
  for (final platform in TargetPlatform.values.where((p) => p.name == 'ohos')) {
    testWidgets('HarmonyOS uses mobile layouts without Android-only capabilities', (tester) async {
      expect(isHarmonyPlatform, isTrue);
      expect(isDesktopPlatform, isFalse);
      expect(isAndroidPlatform, isFalse);
      for (final width in [390.0, 600.0]) {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(size: Size(width, 800)),
            child: Builder(
              builder: (context) {
                expect(isCompactWorkspace(context), isTrue);
                expect(isPhoneWorkspace(context), width < 600);
                expect(isTabletWorkspace(context), width >= 600);
                return const SizedBox();
              },
            ),
          ),
        );
      }
    }, variant: TargetPlatformVariant.only(platform));
  }
}
