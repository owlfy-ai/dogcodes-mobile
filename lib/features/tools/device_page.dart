import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dogcodes_app/l10n/strings.dart';
import 'package:flutter/material.dart';

import '../../core/host_hub.dart';
import '../../core/pc_api.dart' show uuid;
import '../../ui/widgets.dart';
import 'workspace_connection.dart';

typedef Json = Map<String, dynamic>;

class DevicePage extends StatefulWidget {
  const DevicePage({super.key, required this.host, required this.taskId});

  final HostState host;
  final String taskId;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage>
    with WidgetsBindingObserver, WorkspaceConnection<DevicePage> {
  final List<Json> _devices = [];
  final _controlOwner = uuid();
  HostLink? _link;
  Json? _selected;
  Uint8List? _image;
  String? _version, _error, _pollError;
  int _width = 1, _height = 1, _epoch = 0;
  bool _loading = true, _supported = true, _busy = false, _active = true;
  bool _agentEnabled = false, _manual = false, _controlBlocked = false;
  bool _claimedControl = false;
  Future<void>? _controlRequest;
  Object? _pollToken;
  bool _watchAvailable = false;
  Object? _watchToken;
  String? _watchId;
  StreamSubscription<Json>? _watchEvents;
  int? _pointer;
  Offset? _start;
  DateTime? _nextList;
  Timer? _timer;

  String _key(dynamic device) =>
      device is Map ? '${device['platform']}:${device['id']}' : '';

  Json? get _device =>
      _devices.where((item) => _key(item) == _key(_selected)).firstOrNull;
  bool get _canInput => !_controlBlocked && (!_agentEnabled || _manual);

  Future<dynamic> _call(HostLink link, String type, [Json values = const {}]) =>
      link.call('phone_use', [
        widget.taskId,
        {'type': type, ...values},
      ]);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  HostState get workspaceHost => widget.host;

  @override
  void didChangeDependencies() {
    final previousHub = workspaceHub;
    super.didChangeDependencies();
    if (previousHub != workspaceHub) onWorkspaceConnectionChanged();
  }

  @override
  void onWorkspaceConnectionChanged() {
    final link = workspaceHost.online ? workspaceHost.link : null;
    final epoch = ++_epoch;
    _stopPreview();
    _watchAvailable = false;
    _link = link;
    _timer?.cancel();
    _pollToken = null;
    _nextList = null;
    _devices.clear();
    _session(const {});
    _width = _height = 1;
    _error = _pollError = null;
    _busy = false;
    _loading = link != null;
    _supported = false;
    if (link != null) unawaited(_connect(link, epoch));
  }

  @override
  void dispose() {
    _stopPreview();
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    final link = _link;
    final request = _controlRequest;
    if (link != null && (_claimedControl || request != null)) {
      unawaited(_release(link, widget.taskId, request));
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _active = state == AppLifecycleState.resumed;
    if (!_active) {
      _stopPreview();
      _timer?.cancel();
    } else if (_supported && !_loading) {
      unawaited(_poll());
    }
  }

  Future<void> _release(
    HostLink link,
    String taskId,
    Future<void>? request,
  ) async {
    try {
      await request;
      await link.call('phone_use', [
        taskId,
        {'type': 'manual', 'enabled': false, 'owner': _controlOwner},
      ]);
    } catch (_) {
      // The user can return control to the agent after reconnecting.
    }
  }

  bool _current(int epoch) => mounted && epoch == _epoch;

  Future<void> _connect(HostLink link, int epoch) async {
    try {
      final caps = await link.call('remote_capabilities', null);
      if (!_current(epoch)) return;
      setState(() {
        _watchAvailable =
            caps is Map &&
            caps['workspaceStreams'] is List &&
            (caps['workspaceStreams'] as List).contains('phone_watch');
        _supported =
            caps is Map &&
            caps['workspaceMethods'] is List &&
            (caps['workspaceMethods'] as List).contains('phone_use');
        _loading = false;
      });
      if (_supported) await _poll();
    } catch (_) {
      if (_current(epoch)) {
        setState(() {
          _error = tr("连接超时，请检查网络后重试。");
          _loading = false;
        });
      }
    }
  }

  void _session(dynamic state) {
    if (state is! Map) return;
    if (state['selected'] == null ||
        _key(_selected) != _key(state['selected'])) {
      _stopPreview();
      _image = null;
      _version = null;
      _pointer = null;
      _start = null;
    }
    _selected = state['selected'] is Map
        ? Map<String, dynamic>.from(state['selected'] as Map)
        : null;
    _agentEnabled = state['agentEnabled'] == true;
    _manual = state['manual'] == true;
    _controlBlocked = state['controlBlocked'] == true;
  }

  void _acceptFrame(Map frame) {
    if (_key(frame['device']) != _key(_selected) || frame['image'] is! String) {
      return;
    }
    final bytes = base64Decode(frame['image'] as String);
    setState(() {
      _image = bytes;
      _version = frame['version'] as String?;
      _width = frame['width'] as int;
      _height = frame['height'] as int;
      _pollError = null;
    });
  }

  Future<void> _unsubscribe(HostLink link, String id) async {
    try {
      await link.call('unsubscribe', id);
    } catch (_) {
      /* Closed transport. */
    }
  }

  void _stopPreview() {
    _watchToken = null;
    unawaited(_watchEvents?.cancel());
    _watchEvents = null;
    final link = _link, id = _watchId;
    _watchId = null;
    if (link != null && id != null) unawaited(_unsubscribe(link, id));
  }

  Future<void> _startPreview(HostLink link) async {
    final token = _watchToken = Object();
    final task = widget.taskId;
    final early = <String, Json>{};
    void event(Json message) {
      if (!mounted || !identical(token, _watchToken)) return;
      if (message['method'] != 'phone_watch' &&
          message['type'] != 'subscription_ended') {
        return;
      }
      if (_watchId == null) {
        final id = message['subscriptionId'];
        if (id is String) {
          if (early.length >= 4 && !early.containsKey(id)) {
            early.remove(early.keys.first);
          }
          early[id] = message;
        }
        return;
      }
      if (message['subscriptionId'] != _watchId) return;
      if (message['type'] == 'subscription_ended') {
        _stopPreview();
        _watchAvailable = false;
      } else if (message['event'] case final Map frame) {
        if (frame['error'] != null) {
          setState(() => _pollError = tr("模拟器未能完成操作。"));
        } else {
          _acceptFrame(frame);
        }
      }
    }

    _watchEvents = link.events.listen(event);
    try {
      final reply = await link.call('phone_watch', [task, _selected]);
      final id = reply['subscriptionId'] as String;
      if (!mounted || !identical(token, _watchToken)) {
        await _unsubscribe(link, id);
        return;
      }
      _watchId = id;
      final buffered = early.remove(id);
      early.clear();
      if (buffered != null) event(buffered);
    } catch (_) {
      if (identical(token, _watchToken)) {
        _stopPreview();
        _watchAvailable = false;
      }
    }
  }

  Future<void> _poll() async {
    final link = _link;
    if (!mounted ||
        !_active ||
        !_supported ||
        link == null ||
        _pollToken != null) {
      return;
    }
    final token = _pollToken = Object();
    final epoch = _epoch;
    try {
      final now = DateTime.now();
      if (!_busy && (_nextList == null || !_nextList!.isAfter(now))) {
        final inventory = await _call(link, 'list') as Map;
        if (!_current(epoch)) return;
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
        if (_watchAvailable) {
          if (_watchToken == null) unawaited(_startPreview(link));
        } else {
          final frame =
              await _call(link, 'frame', {
                    'previous': _version,
                    'preview': true,
                  })
                  as Map;
          if (_current(epoch)) _acceptFrame(frame);
        }
      }
      if (_current(epoch) && !_watchAvailable && _pollError != null) {
        setState(() => _pollError = null);
      }
    } catch (_) {
      if (_current(epoch)) {
        setState(() => _pollError = tr("模拟器未能完成操作。"));
      }
    } finally {
      if (identical(_pollToken, token)) {
        _pollToken = null;
        if (mounted && _active) {
          _timer?.cancel();
          _timer = Timer(
            Duration(milliseconds: _watchAvailable ? 900 : 240),
            _poll,
          );
        }
      }
    }
  }

  Future<void> _operate(String type, [Json data = const {}]) async {
    final link = _link;
    if (_busy || !_supported || link == null) return;
    final epoch = ++_epoch;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await _call(link, type, data);
      if (!_current(epoch)) return;
      setState(() {
        _session(result);
        if (type == 'manual' && result is! Map) {
          _manual = data['enabled'] == true;
        }
      });
    } catch (_) {
      if (_current(epoch)) {
        setState(() => _error = tr("模拟器未能完成操作。"));
      }
    } finally {
      if (_current(epoch)) {
        setState(() => _busy = false);
        _nextList = null;
        unawaited(_poll());
      }
    }
  }

  Future<void> _toggleControl() async {
    final enabled = !_manual;
    if (enabled) _claimedControl = true;
    final request = _operate('manual', {
      'enabled': enabled,
      if (enabled) 'owner': _controlOwner,
    });
    _controlRequest = request;
    await request;
    if (identical(_controlRequest, request)) _controlRequest = null;
  }

  Future<void> _act(Json action) async {
    if (!_canInput || _device?['ready'] != true) return;
    await _operate('act', {'action': action, 'device': _selected});
  }

  Future<void> _typeText() async {
    final epoch = _epoch;
    final device = _key(_selected);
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
    if (_current(epoch) &&
        device == _key(_selected) &&
        value != null &&
        value.isNotEmpty) {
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
        child: _link == null
            ? Center(child: Text(tr("电脑离线，重新连接后再试。")))
            : _loading
            ? const Center(child: CircularProgressIndicator())
            : !_supported && _error != null
            ? Center(child: InlineNotice(_error!, danger: true))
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
                    if (_controlBlocked)
                      InlineNotice(tr("另一个会话正在操作此模拟器。"))
                    else if (_agentEnabled || _manual)
                      TextButton(
                        onPressed: _busy || _selected == null
                            ? null
                            : _toggleControl,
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
