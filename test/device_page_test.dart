import 'dart:async';

import 'package:dogcodes_app/app.dart';
import 'package:dogcodes_app/core/host_hub.dart';
import 'package:dogcodes_app/core/preferences.dart';
import 'package:dogcodes_app/features/tools/device_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' show FakeLink, fakeHub;

class DeviceHost extends FakeLink {
  DeviceHost({
    required this.supported,
    this.ready = false,
    this.streaming = false,
    this.deviceName = 'Pixel',
  }) : super('macbook-pro-host');

  final bool supported;
  final bool ready, streaming;
  final watched = <String>[];
  final ended = <String>[];
  final String deviceName;
  final deviceCalls = <Map<String, dynamic>>[];
  bool selected = false;
  int probes = 0;
  Completer<Map<String, dynamic>>? pendingFrame, pendingAction;
  static const device = {'platform': 'android', 'id': 'avd:Pixel'};
  static const png =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jKfkAAAAASUVORK5CYII=';

  @override
  Future<dynamic> call(String method, dynamic params) async {
    if (method == 'remote_capabilities') {
      probes++;
      return {
        'workspaceMethods': [if (supported) 'phone_use'],
        'workspaceStreams': [if (streaming) 'phone_watch'],
      };
    }
    if (method == 'phone_watch') {
      expect(params, ['conversation', device]);
      final id = 'watch-${watched.length}';
      watched.add(id);
      return {'subscriptionId': id};
    }
    if (method == 'unsubscribe') {
      ended.add(params as String);
      return null;
    }
    if (method != 'phone_use') return super.call(method, params);
    expect((params as List).first, 'conversation');
    final call = params[1] as Map<String, dynamic>;
    deviceCalls.add(call);
    final status = {
      'selected': selected ? device : null,
      'agentEnabled': false,
      'manual': false,
    };
    switch (call['type']) {
      case 'list':
        return {
          'session': status,
          'devices': [
            {...device, 'name': deviceName, 'ready': ready},
          ],
        };
      case 'select':
        selected = true;
        return {...status, 'selected': device};
      case 'boot':
        return status;
      case 'frame':
        return pendingFrame?.future ?? frame(deviceName);
      case 'act':
        return pendingAction?.future ?? status;
      default:
        fail('Unexpected request $call');
    }
  }

  static Map<String, dynamic> frame(String version, {bool image = true}) => {
    'device': device,
    'image': image ? png : null,
    'version': version,
    'width': 1,
    'height': 1,
  };
}

Future<HostHub> openDevice(WidgetTester tester, DeviceHost link) async {
  final hub = fakeHub();
  await hub.load(connect: false);
  final host = hub.hosts.single;
  await hub.attach(host, link);
  await tester.pumpWidget(
    AppScope(
      hub: hub,
      preferences: AppPreferences(),
      runtime: null,
      client: null,
      child: MaterialApp(
        home: DevicePage(host: host, taskId: 'conversation'),
      ),
    ),
  );
  return hub;
}

void main() {
  testWidgets('older desktop versions receive no simulator calls', (t) async {
    final host = DeviceHost(supported: false);
    final hub = await openDevice(t, host);
    await t.pumpAndSettle();
    expect(find.text('请更新电脑端以使用模拟器。'), findsOneWidget);
    expect(host.deviceCalls, isEmpty);
    await t.pumpWidget(const SizedBox());
    hub.dispose();
  });

  testWidgets('selects and boots a simulator on the paired host', (t) async {
    final host = DeviceHost(supported: true);
    final hub = await openDevice(t, host);
    await t.pumpAndSettle();
    await t.tap(find.byType(DropdownButton<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('Android · Pixel').last);
    await t.pumpAndSettle();
    await t.tap(find.text('启动模拟器'));
    await t.pumpAndSettle();
    expect(
      host.deviceCalls.map((call) => call['type']),
      containsAll(['list', 'select', 'boot']),
    );
    await t.pumpWidget(const SizedBox());
    final count = host.deviceCalls.length;
    await t.pump(const Duration(seconds: 3));
    expect(host.deviceCalls.length, count);
    hub.dispose();
  });

  testWidgets('subscribes, ignores unrelated frames and releases the stream', (
    t,
  ) async {
    final host = DeviceHost(supported: true, ready: true, streaming: true)
      ..selected = true;
    final hub = await openDevice(t, host);
    await t.pump();
    expect(host.watched, ['watch-0']);
    void send(String id) => host.notify({
      'type': 'notification',
      'method': 'phone_watch',
      'subscriptionId': id,
      'event': DeviceHost.frame('pushed'),
    });
    send('another');
    await t.pump();
    expect(find.byType(Image), findsNothing);
    send('watch-0');
    await t.pump();
    expect(find.byType(Image), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    expect(host.deviceCalls.any((call) => call['type'] == 'frame'), isFalse);
    await t.pumpWidget(const SizedBox());
    expect(host.ended, ['watch-0']);
    hub.dispose();
  });

  testWidgets('keeps the simulator page live across a replacement host link', (
    t,
  ) async {
    final first = DeviceHost(supported: true, ready: true)..selected = true;
    final hub = await openDevice(t, first);
    await t.pump();
    expect(find.byType(Image), findsOneWidget);

    first.pendingFrame = Completer();
    await t.pump(const Duration(milliseconds: 250));
    expect(first.deviceCalls.last['type'], 'frame');
    expect(first.deviceCalls.last['previous'], 'Pixel');

    final host = hub.hosts.single;
    await t.runAsync(() => hub.disconnect(host));
    await t.pump();
    expect(find.text('电脑离线，重新连接后再试。'), findsOneWidget);
    expect(find.byType(Image), findsNothing);

    final next =
        DeviceHost(supported: true, ready: true, deviceName: 'New Pixel')
          ..selected = true
          ..pendingFrame = Completer();
    await t.runAsync(() => hub.attach(host, next));
    await t.pump();
    expect(next.probes, greaterThanOrEqualTo(1));
    expect(next.deviceCalls.map((call) => call['type']), ['list', 'frame']);
    expect(next.deviceCalls.last['previous'], isNull);

    first.pendingFrame!.complete(DeviceHost.frame('stale'));
    await t.pump();
    expect(find.text('Android · New Pixel'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    next.pendingFrame!.complete(DeviceHost.frame('fresh'));
    await t.pump();
    expect(find.byType(Image), findsOneWidget);

    next.pendingAction = Completer();
    await t.tap(find.byTooltip('主屏幕'));
    await t.pump();
    expect(next.deviceCalls.last['type'], 'act');
    final last = DeviceHost(supported: true, deviceName: 'Replacement Pixel')
      ..selected = true;
    await t.runAsync(() => hub.attach(host, last));
    next.pendingAction!.complete({'selected': null});
    await t.pump();
    expect(find.text('Android · Replacement Pixel'), findsOneWidget);
    expect(
      t
          .widget<DropdownButton<String>>(find.byType(DropdownButton<String>))
          .value,
      'android:avd:Pixel',
    );
    expect(last.deviceCalls.map((call) => call['type']), ['list']);

    await t.pumpWidget(const SizedBox());
    hub.dispose();
  });
}
