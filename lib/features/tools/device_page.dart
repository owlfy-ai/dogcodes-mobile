import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dogcodes_app/l10n/strings.dart';
import 'package:flutter/material.dart';

import '../../core/host_api.dart';
import '../../ui/widgets.dart';

typedef Json = Map<String, dynamic>;

class DevicePage extends StatefulWidget {
  const DevicePage({super.key, required this.link, required this.taskId});

  final HostApi link;
  final String taskId;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> with WidgetsBindingObserver {
  final List<Json> _devices = [];
  Json? _selected;
  Uint8List? _image;
  String? _version, _error, _pollError;
  int _width = 1, _height = 1, _epoch = 0;
  bool _loading = true, _supported = true, _busy = false, _active = true;
  bool _agentEnabled = false, _manual = false, _tookControl = false;
  int? _pointer;
  Offset? _start;
  DateTime? _nextList;
  Timer? _timer;

  String _key(dynamic device) =>
      device is Map ? '${device['platform']}:${device['id']}' : '';

  Json? get _device =>
      _devices.where((item) => _key(item) == _key(_selected)).firstOrNull;
  bool get _canInput => !_agentEnabled || _manual;

  Future<dynamic> _call(String type, [Json values = const {}]) =>
      widget.link.call('phone_use', [
        widget.taskId,
        {'type': type, ...values},
      ]);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_connect());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    if (_tookControl) unawaited(_release());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    if (!_active) {
      _timer?.cancel();
    } else if (_supported && !_loading) {
      unawaited(_poll());
    }
  }

  Future<void> _release() async {
    try {
      await _call('manual', {'enabled': false});
    } catch (_) {
      // The user can return control to the agent after reconnecting.
    }
  }

  Future<void> _connect() async {
    try {
      final caps = await widget.link.call('remote_capabilities', null);
      if (!mounted) return;
      _supported =
          caps is Map &&
          caps['workspaceMethods'] is List &&
          (caps['workspaceMethods'] as List).contains('phone_use');
      setState(() => _loading = false);
      if (_supported) await _poll();
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = tr("连接超时，请检查网络后重试。");
          _loading = false;
        });
      }
    }
  }

  void _session(dynamic state) {
    if (state is! Map) return;
    if (_key(_selected) != _key(state['selected'])) {
      _image = null;
      _version = null;
    }
    _selected = state['selected'] is Map
        ? Map<String, dynamic>.from(state['selected'] as Map)
        : null;
    _agentEnabled = state['agentEnabled'] == true;
    _manual = state['manual'] == true;
  }

  bool _polling = false;
  Future<void> _poll() async {
    if (!mounted || !_active || _polling) return;
    _polling = true;
    final epoch = _epoch;
    try {
      final now = DateTime.now();
      if (!_busy && (_nextList == null || !_nextList!.isAfter(now))) {
        final inventory = await _call('list') as Map;
        if (!mounted || epoch != _epoch) return;
        setState(() {
          _devices
            ..clear()
            ..addAll(
              (inventory['devices'] as List).whereType<Map>().map(
                Map<String, dynamic>.from,
              ),
            );
          _session(inventory['session']);
        });
        _nextList = now.add(const Duration(seconds: 2));
      }
      if (!_busy && _device?['ready'] == true && _active) {
        final frame =
            await _call('frame', {'previous': _version, 'preview': true})
                as Map;
        if (!mounted || epoch != _epoch) return;
        if (_key(frame['device']) == _key(_selected) &&
            frame['image'] is String) {
          final bytes = base64Decode(frame['image'] as String);
          setState(() {
            _image = bytes;
            _version = frame['version'] as String?;
            _width = frame['width'] as int;
            _height = frame['height'] as int;
          });
        }
      }
      if (mounted && epoch == _epoch && _pollError != null) {
        setState(() => _pollError = null);
      }
    } catch (_) {
      if (mounted && epoch == _epoch) {
        setState(() => _pollError = tr("模拟器未能完成操作。"));
      }
    } finally {
      _polling = false;
      if (mounted && _active) {
        _timer?.cancel();
        _timer = Timer(const Duration(milliseconds: 240), _poll);
      }
    }
  }

  Future<void> _operate(String type, [Json data = const {}]) async {
    if (_busy) return;
    ++_epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await _call(type, data);
      if (!mounted) return;
      setState(() {
        _session(result);
        if (type == 'manual') {
          _manual = data['enabled'] == true;
          _tookControl = _manual;
        }
      });
    } catch (_) {
      if (mounted) setState(() => _error = tr("模拟器未能完成操作。"));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _nextList = null;
        unawaited(_poll());
      }
    }
  }

  Future<void> _act(Json action) async {
    if (!_canInput || _device?['ready'] != true) return;
    await _operate('act', {'action': action, 'device': _selected});
  }

  Future<void> _typeText() async {
    var text = "";
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(tr("输入文字")),
        content: TextField(
          onChanged: (value) => text = value,
          autofocus: true,
          onSubmitted: (value) => Navigator.pop(context, value),
          maxLength: 512,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(tr("取消")),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, text),
            child: Text(tr("发送")),
          ),
        ],
      ),
    );
    if (mounted && value != null && value.isNotEmpty) {
      await _act({'type': 'text', 'text': value});
    }
  }

  Json _coordinate(Offset offset, Size size) => {
    'x': (offset.dx / size.width).clamp(0, 1),
    'y': (offset.dy / size.height).clamp(0, 1),
  };

  Widget _screen() {
    final bytes = _image;
    if (bytes == null) {
      if ((_device?['ready'] == true || _device?['starting'] == true) &&
          _error == null &&
          _pollError == null) {
        return const Center(child: CircularProgressIndicator());
      }
      return Center(child: Text(tr("选择模拟器")));
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final aspect = _width / _height;
        final bounds = constraints.biggest;
        final size = bounds.aspectRatio > aspect
            ? Size(bounds.height * aspect, bounds.height)
            : Size(bounds.width, bounds.width / aspect);
        return Center(
          child: SizedBox.fromSize(
            size: size,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: _busy || !_canInput
                  ? null
                  : (event) {
                      if (_pointer != null) return;
                      _pointer = event.pointer;
                      _start = event.localPosition;
                    },
              onPointerCancel: (event) {
                if (event.pointer == _pointer) {
                  _pointer = null;
                  _start = null;
                }
              },
              onPointerUp: (event) {
                if (event.pointer != _pointer) return;
                final start = _start;
                _start = null;
                _pointer = null;
                if (start != null) {
                  unawaited(
                    _act({
                      'type': 'gesture',
                      'start': _coordinate(start, size),
                      'end': _coordinate(event.localPosition, size),
                    }),
                  );
                }
              },
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.memory(
                  bytes,
                  fit: BoxFit.fill,
                  cacheWidth:
                      (size.width * MediaQuery.devicePixelRatioOf(context))
                          .round()
                          .clamp(1, _width),
                  gaplessPlayback: true,
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final ready = _device?['ready'] == true;
    final available = ready && _canInput && !_busy;
    Widget control(IconData icon, String label, String key) => IconButton(
      icon: Icon(icon),
      tooltip: tr(label),
      onPressed: available ? () => _act({'type': 'key', 'key': key}) : null,
    );
    return Scaffold(
      appBar: DetailBar(title: tr("模拟器")),
      body: SafeArea(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : !_supported
            ? Center(child: Text(tr("请更新电脑端以使用模拟器。")))
            : Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButton<String>(
                            value: _device == null ? null : _key(_device),
                            isExpanded: true,
                            hint: Text(tr("选择模拟器")),
                            items: [
                              for (final device in _devices)
                                DropdownMenuItem(
                                  value: _key(device),
                                  child: Text(
                                    '${device['platform'] == 'ios' ? 'iOS' : 'Android'} · ${device['name']}',
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            onChanged: _busy
                                ? null
                                : (key) {
                                    final device = _devices.firstWhere(
                                      (item) => _key(item) == key,
                                    );
                                    unawaited(
                                      _operate('select', {
                                        'device': {
                                          'platform': device['platform'],
                                          'id': device['id'],
                                        },
                                      }),
                                    );
                                  },
                          ),
                        ),
                        if (_device != null && !ready)
                          TextButton(
                            onPressed:
                                _busy ||
                                    !_canInput ||
                                    _device?['starting'] == true
                                ? null
                                : () => _operate('boot', {'device': _selected}),
                            child: Text(tr("启动模拟器")),
                          ),
                      ],
                    ),
                    if (_agentEnabled)
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _operate('manual', {'enabled': !_manual}),
                        child: Text(tr(_manual ? "交还给 Agent" : "接管模拟器")),
                      ),
                    if ((_error ?? _pollError) case final error?)
                      InlineNotice(error, danger: true),
                    Expanded(child: _screen()),
                    if (ready)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          control(Icons.arrow_back, "返回", 'back'),
                          control(Icons.home_outlined, "主屏幕", 'home'),
                          control(Icons.layers_outlined, "最近使用的应用", 'recents'),
                          IconButton(
                            icon: const Icon(Icons.screen_rotation_outlined),
                            tooltip: tr("旋转屏幕"),
                            onPressed: available
                                ? () => _act({
                                    'type': 'rotate',
                                    'orientation': _width > _height
                                        ? 'portrait'
                                        : 'landscape',
                                  })
                                : null,
                          ),
                          IconButton(
                            icon: const Icon(Icons.keyboard_outlined),
                            tooltip: tr("输入文字"),
                            onPressed: available ? _typeText : null,
                          ),
                        ],
                      ),
                  ],
                ),
              ),
      ),
    );
  }
}
