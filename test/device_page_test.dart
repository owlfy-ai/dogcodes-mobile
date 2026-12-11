import 'package:dogcodes_app/core/host_api.dart';
import 'package:dogcodes_app/features/tools/device_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class DeviceHost implements HostApi {
  DeviceHost({required this.supported});

  final bool supported;
  final calls = <Map<String, dynamic>>[];
  bool selected = false;

  @override
  Future<dynamic> call(String method, dynamic params) async {
    if (method == 'remote_capabilities') {
      return {
        'workspaceMethods': [if (supported) 'phone_use'],
      };
    }
    expect(method, 'phone_use');
    expect((params as List).first, 'conversation');
    final call = params[1] as Map<String, dynamic>;
    calls.add(call);
    const device = {'platform': 'android', 'id': 'avd:Pixel'};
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
            {...device, 'name': 'Pixel', 'ready': false},
          ],
        };
      case 'select':
        selected = true;
        return {...status, 'selected': device};
      case 'boot':
        return status;
      default:
        fail('Unexpected request $call');
    }
  }
}

void main() {
  testWidgets('older desktop versions receive no simulator calls', (t) async {
    final host = DeviceHost(supported: false);
    await t.pumpWidget(
      MaterialApp(
        home: DevicePage(link: host, taskId: 'conversation'),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('请更新电脑端以使用模拟器。'), findsOneWidget);
    expect(host.calls, isEmpty);
  });

  testWidgets('selects and boots a simulator on the paired host', (t) async {
    final host = DeviceHost(supported: true);
    await t.pumpWidget(
      MaterialApp(
        home: DevicePage(link: host, taskId: 'conversation'),
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byType(DropdownButton<String>));
    await t.pumpAndSettle();
    await t.tap(find.text('Android · Pixel').last);
    await t.pumpAndSettle();
    await t.tap(find.text('启动模拟器'));
    await t.pumpAndSettle();
    expect(
      host.calls.map((call) => call['type']),
      containsAll(['list', 'select', 'boot']),
    );
    await t.pumpWidget(const SizedBox());
    final count = host.calls.length;
    await t.pump(const Duration(seconds: 3));
    expect(host.calls.length, count);
  });
}
