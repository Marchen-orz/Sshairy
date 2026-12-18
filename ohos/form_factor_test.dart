import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshairy/platform/device_form_factor.dart';
import 'package:sshairy/platform/mobile_platform.dart';

void main() {
  // Upstream Flutter does not define the OHOS enum value.
  for (final platform in TargetPlatform.values.where((p) => p.name == 'ohos')) {
    testWidgets('HarmonyOS requests QR and background delay and rejects failed authentication', (tester) async {
      const channel = MethodChannel('dev.sshairy.sshairy/mobile_platform');
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'scanQr' => 'pairing-code',
          'canAuthenticateBiometric' || 'startKeepAlive' => true,
          'authenticateBiometric' => throw PlatformException(code: 'cancelled'),
          _ => null,
        };
      });
      expect(await MobilePlatform.scanQr(), 'pairing-code');
      expect(await MobilePlatform.canAuthenticateBiometric(), isTrue);
      expect(await MobilePlatform.authenticateBiometric(title: 'Unlock'), isFalse);
      expect(await MobilePlatform.startKeepAlive(title: 'SSH', subtitle: ''), isTrue);
      await MobilePlatform.stopKeepAlive();
      expect(calls, ['scanQr', 'canAuthenticateBiometric', 'authenticateBiometric', 'startKeepAlive', 'stopKeepAlive']);
    }, variant: TargetPlatformVariant.only(platform));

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
