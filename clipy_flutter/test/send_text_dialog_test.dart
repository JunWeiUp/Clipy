import 'package:clipy_flutter/features/devices/device_widgets.dart';
import 'package:clipy_flutter/sync_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const peer = DiscoveredPeer(
    peerId: 'mac-peer-1',
    displayName: 'MacBook Pro',
    host: '192.168.1.12',
    port: 5566,
  );

  void mockClipboard(Future<dynamic> Function(MethodCall call)? handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, handler);
  }

  tearDown(() {
    mockClipboard(null);
  });

  Future<void> pumpDialogTrigger(
    WidgetTester tester, {
    String? initialText,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSendTextToDeviceDialog(
                context,
                peer,
                initialText: initialText,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Android opens send text dialog with clipboard text prefilled',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      mockClipboard((call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'hello from clipboard'};
        }
        return null;
      });

      await pumpDialogTrigger(tester);

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller?.text, 'hello from clipboard');
      expect(
        field.controller?.selection,
        const TextSelection.collapsed(offset: 'hello from clipboard'.length),
      );
    },
  );

  testWidgets(
    'iOS opens send text dialog with clipboard text prefilled',
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    (tester) async {
      mockClipboard((call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'ios clip'};
        }
        return null;
      });

      await pumpDialogTrigger(tester);

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller?.text, 'ios clip');
    },
  );

  testWidgets(
    'Desktop does not auto-read clipboard when opening send text',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      var readCount = 0;
      mockClipboard((call) async {
        if (call.method == 'Clipboard.getData') {
          readCount++;
          return <String, dynamic>{'text': 'desktop clip'};
        }
        return null;
      });

      await pumpDialogTrigger(tester);

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(readCount, 0);
      expect(field.controller?.text, isEmpty);
    },
  );

  testWidgets(
    'Failed clipboard read leaves input empty',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      mockClipboard((call) async {
        if (call.method == 'Clipboard.getData') {
          throw PlatformException(code: 'denied');
        }
        return null;
      });

      await pumpDialogTrigger(tester);

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller?.text, isEmpty);
    },
  );

  testWidgets(
    'Explicit initialText takes precedence over clipboard',
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    (tester) async {
      mockClipboard((call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'clipboard text'};
        }
        return null;
      });

      await pumpDialogTrigger(tester, initialText: 'preset text');

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller?.text, 'preset text');
    },
  );
}
