import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';

import 'models.dart';

/// Pluggable core interface.
///
/// Two implementations:
///  * [MockCoreBridge] — demo data only. Used when no `libconcord.so` is
///    bundled. It does NOT forward any traffic.
///  * [ConcordCoreBridge] — talks to the real Concord core through its C ABI
///    (`concord_init_dart_api` / `concord_open` / `concord_send` /
///    `concord_close`, JSON-RPC 2.0 messages, see concord `schema/api.json`)
///    once `libconcord.so` (arm64-v8a) is placed in
///    `android/app/src/main/jniLibs/arm64-v8a/`.
///
/// RPC shapes verified against concord `schema/api.json` (2026-12-16):
///  * `delay.test` result is `{name, url, value}` — value is ms when
///    positive, -1 timeout, -2 failure. (An earlier build read `delay`/`ms`
///    and therefore never showed a result.)
///  * Stream methods (`traffic.watch`, `connection.watch`, `log.watch`)
///    answer `{sub, snapshot}` and then push `$/event` notifications whose
///    `params.data` is ALWAYS an array of events. Each batch consumes one
///    credit (default 4); the client must refill with `$/credit`
///    `{sub, n}` or the stream silently stops after 4 batches.
///  * Mode switching while running is `config.patch` `{mode}` with
///    mode ∈ rule/global/direct; re-applying the whole profile for a mode
///    change is unnecessary and error-prone.
abstract class CoreBridge {
  bool get isRealCore;
  String get coreLabel;

  /// True once an RPC session is open (real core) / mock is running.
  /// UI actions that need the core must check or ensure this first;
  /// calling RPC methods before [start] throws a readable [StateError]
  /// instead of a late-initialization crash.
  bool get sessionReady;

  /// Optional sink for non-fatal core diagnostics (watch failures etc.).
  void Function(String level, String message)? onLog;

  Future<void> start();
  Future<void> stop();

  /// Applies [rawYaml] (written to the core home as config.yaml) with the
  /// mode overlay and group [selection]s. When [startEngine] is false only
  /// the config is loaded (enough for delay tests / proxy selection before
  /// the user connects); the engine and stream watches start on connect.
  Future<void> applyProfile(
    String rawYaml, {
    required String mode,
    Map<String, String> selection = const {},
    bool startEngine = true,
  });

  /// Switches rule/global/direct on a running core via `config.patch`.
  Future<void> setMode(String mode);

  Future<void> selectProxy(String group, String proxy);

  /// Delay in ms, -1 timeout, -2 failure, null when unknown.
  Future<int?> delayTest(String proxy);

  Stream<TrafficSample> get traffic;
  Stream<List<ConnItem>> get connections;
  Stream<LogItem> get coreLogs;
}

class TrafficSample {
  TrafficSample(this.upRate, this.downRate, this.totalUp, this.totalDown);
  final int upRate;
  final int downRate;
  final int totalUp;
  final int totalDown;
}

// ---------------------------------------------------------------------------
// Pure RPC payload helpers (unit-tested in test/core_bridge_test.dart).
// ---------------------------------------------------------------------------

Map<String, dynamic> rpcRequest(int id, String method, Map<String, dynamic> params) => {
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    };

/// `delay.test` result `{name, url, value}` → ms / -1 / -2.
int? parseDelayValue(Map<String, dynamic> result) =>
    (result['value'] as num?)?.toInt();

TrafficSample? trafficFromJson(Object? json) {
  if (json is! Map) return null;
  final m = json.cast<String, dynamic>();
  if (!m.containsKey('totalUp') && !m.containsKey('up')) return null;
  return TrafficSample(
    (m['up'] as num?)?.toInt() ?? 0,
    (m['down'] as num?)?.toInt() ?? 0,
    (m['totalUp'] as num?)?.toInt() ?? 0,
    (m['totalDown'] as num?)?.toInt() ?? 0,
  );
}

/// `$/event` params → event list. `data` is always an array per the core
/// protocol; tolerate a bare object for robustness.
List<Map<String, dynamic>> eventDataList(Map<String, dynamic> params) {
  final data = params['data'];
  if (data is List) {
    return data
        .whereType<Map>()
        .map((e) => e.cast<String, dynamic>())
        .toList();
  }
  if (data is Map) return [data.cast<String, dynamic>()];
  return const [];
}

ConnItem? connectionFromJson(Object? json) {
  if (json is! Map) return null;
  final m = json.cast<String, dynamic>();
  final host = (m['host'] as String?) ??
      (m['sniffHost'] as String?) ??
      (m['destinationIp'] as String?) ??
      '';
  final port = (m['destinationPort'] as num?)?.toInt() ?? 0;
  final chains = (m['chains'] as List?)?.whereType<String>().toList() ?? const [];
  final startMs = (m['start'] as num?)?.toInt();
  return ConnItem(
    host.isEmpty ? ':$port' : '$host:$port',
    (m['rule'] as String?) ?? '',
    chains.isEmpty ? '' : chains.join(' → '),
    0,
    0,
    startMs == null
        ? DateTime.now()
        : DateTime.fromMillisecondsSinceEpoch(startMs),
    id: (m['id'] as num?)?.toInt() ?? 0,
  );
}

/// `core.init` params per concord `schema/api.json` CoreInitParams:
/// `home` (required) + `sdkInt` (optional, Android SDK level; the core
/// defaults it to 0 when absent, which disables SDK-gated behaviour, so
/// Android must pass the real level from Build.VERSION.SDK_INT).
Map<String, dynamic> coreInitParams(String home, int? sdkInt) => {
      'home': home,
      if (sdkInt != null && sdkInt > 0) 'sdkInt': sdkInt,
    };

/// Structured result of the platform-channel `startCore` call
/// (ConcordNative.startCoreChecked). Carries the concrete failure reason
/// -- original dlopen message / concord_start rc -- instead of a bare
/// bool, so the UI and log page can show why the core did not start.
class CoreStartResult {
  const CoreStartResult({
    required this.ok,
    required this.libPresent,
    required this.shimLoaded,
    this.loadError,
    this.startRc,
    this.sdkInt,
  });

  final bool ok;
  final bool libPresent;
  final bool shimLoaded;
  final String? loadError;
  final int? startRc;
  final int? sdkInt;

  factory CoreStartResult.fromChannel(Object? raw) {
    // Tolerate the pre-0.1.2 bare-bool reply.
    if (raw is bool) {
      return CoreStartResult(ok: raw, libPresent: raw, shimLoaded: raw);
    }
    final m = (raw as Map?)?.cast<String, dynamic>() ?? const {};
    return CoreStartResult(
      ok: m['ok'] == true,
      libPresent: m['libPresent'] == true,
      shimLoaded: m['shimLoaded'] == true,
      loadError: (m['loadError'] as String?)?.trim().isEmpty ?? true
          ? null
          : (m['loadError'] as String).trim(),
      startRc: (m['startRc'] as num?)?.toInt(),
      sdkInt: (m['sdkInt'] as num?)?.toInt(),
    );
  }

  /// User-readable failure reason with the concrete cause included.
  String describeFailure() {
    if (!libPresent) {
      return 'Concord 内核启动失败：libconcord.so 未集成或无法加载'
          '${loadError != null ? '（$loadError）' : ''}';
    }
    if (!shimLoaded) {
      return 'Concord 内核启动失败：JNI shim（libconcord_jni.so）加载失败'
          '${loadError != null ? '：$loadError' : ''}';
    }
    if (startRc != null && startRc != 0) {
      return 'Concord 内核启动失败：concord_start 返回 $startRc'
          '${loadError != null ? '（$loadError）' : ''}';
    }
    return 'Concord 内核启动失败'
        '${loadError != null ? '：$loadError' : '（原因未知）'}';
  }
}

String describeRpcError(Object? error) {
  if (error is Map) {
    final m = error.cast<String, dynamic>();
    final data = m['data'];
    final detail = data is Map
        ? (data['message'] ?? data['kind'] ?? '')
        : (data ?? '');
    final message = m['message'] ?? 'core error';
    return detail.toString().isEmpty ? '$message' : '$message（$detail）';
  }
  return '$error';
}

// ---------------------------------------------------------------------------
// Mock (demo) core.
// ---------------------------------------------------------------------------

class MockCoreBridge implements CoreBridge {
  final _traffic = StreamController<TrafficSample>.broadcast();
  final _connections = StreamController<List<ConnItem>>.broadcast();
  final _coreLogs = StreamController<LogItem>.broadcast();
  Timer? _timer;
  final _rnd = Random();
  int _totalUp = 0;
  int _totalDown = 0;
  bool _running = false;

  @override
  void Function(String level, String message)? onLog;
  @override
  bool get isRealCore => false;
  @override
  bool get sessionReady => _running;
  @override
  String get coreLabel => '演示内核（mock，不转发流量）';
  @override
  Stream<TrafficSample> get traffic => _traffic.stream;
  @override
  Stream<List<ConnItem>> get connections => _connections.stream;
  @override
  Stream<LogItem> get coreLogs => _coreLogs.stream;

  @override
  Future<void> start() async {
    if (_running) return;
    _running = true;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_running) return;
      final up = 8000 + _rnd.nextInt(120000);
      final down = 40000 + _rnd.nextInt(900000);
      _totalUp += up;
      _totalDown += down;
      _traffic.add(TrafficSample(up, down, _totalUp, _totalDown));
    });
  }

  @override
  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _traffic.add(TrafficSample(0, 0, _totalUp, _totalDown));
  }

  @override
  Future<void> applyProfile(String rawYaml,
      {required String mode,
      Map<String, String> selection = const {},
      bool startEngine = true}) async {}
  @override
  Future<void> setMode(String mode) async {}
  @override
  Future<void> selectProxy(String group, String proxy) async {}

  @override
  Future<int?> delayTest(String proxy) async {
    await Future<void>.delayed(Duration(milliseconds: 120 + _rnd.nextInt(300)));
    // Deterministic-ish fake latency so the UI is demonstrable offline.
    return 28 + (proxy.hashCode.abs() % 260);
  }
}

// ---------------------------------------------------------------------------
// Real Concord core over its Dart FFI session API.
// Message flow (from concord crates/ffi + bins/android):
//   concord_start(on_thread_start, context)      -- called from JNI shim
//   concord_set_platform_host(host)              -- called from JNI shim
//   concord_init_dart_api(NativeApi.initializeApiDLData)
//   session = concord_open(receivePort.nativePort)
//   concord_send(session, utf8(jsonRpc), len)    -- replies posted to port
//   handle = concord_adopt_fd(tunFd)             -- then RPC tun.start
// ---------------------------------------------------------------------------

typedef _InitDartApiC = Int32 Function(Pointer<Void>);
typedef _OpenC = Uint64 Function(Int64);
typedef _SendC = Int32 Function(Uint64, Pointer<Uint8>, IntPtr);
typedef _CloseC = Void Function(Uint64);

class ConcordCoreBridge implements CoreBridge {
  ConcordCoreBridge(this._homeDir, {this.sdkInt});

  final String _homeDir;

  /// Android SDK level for `core.init` (CoreInitParams.sdkInt), from
  /// Build.VERSION.SDK_INT via the platform channel. Mutable so a later
  /// coreStatus/startCore reply can fill it in before the session opens.
  int? sdkInt;
  final _traffic = StreamController<TrafficSample>.broadcast();
  final _connections = StreamController<List<ConnItem>>.broadcast();
  final _coreLogs = StreamController<LogItem>.broadcast();

  DynamicLibrary? _lib;
  int _session = 0;
  int _nextId = 1;
  ReceivePort? _port;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  bool _ffiReady = false;
  bool _engineStarted = false;
  int? _trafficSub;
  int? _connectionSub;
  int? _logSub;
  final _connById = <int, ConnItem>{};

  late final int Function(Pointer<Void>) _initDartApi;
  late final int Function(int) _open;
  late final int Function(int, Pointer<Uint8>, int) _send;
  late final void Function(int) _close;

  @override
  void Function(String level, String message)? onLog;
  @override
  bool get isRealCore => true;
  @override
  bool get sessionReady => _session != 0;
  @override
  String get coreLabel => 'Concord 内核（libconcord.so）';
  @override
  Stream<TrafficSample> get traffic => _traffic.stream;
  @override
  Stream<List<ConnItem>> get connections => _connections.stream;
  @override
  Stream<LogItem> get coreLogs => _coreLogs.stream;

  void _log(String level, String message) => onLog?.call(level, message);

  void _sendRaw(Map<String, dynamic> message) {
    if (_session == 0) {
      throw StateError('内核会话未打开（尚未连接或内核未启动）');
    }
    final payload = utf8.encode(jsonEncode(message));
    final buf = _allocBytes(payload);
    try {
      if (_send(_session, buf, payload.length) == 0) {
        throw StateError('向内核发送消息失败（concord_send 返回 0）');
      }
    } finally {
      _freeBytes(buf);
    }
  }

  Future<Map<String, dynamic>> _rpc(String method,
      [Map<String, dynamic>? params]) async {
    if (_session == 0) {
      throw StateError('内核会话未打开，无法执行 $method（请先连接，或等待内核启动）');
    }
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      _sendRaw(rpcRequest(id, method, params ?? <String, dynamic>{}));
    } catch (e) {
      _pending.remove(id);
      rethrow;
    }
    try {
      return await completer.future.timeout(const Duration(seconds: 20));
    } on TimeoutException {
      _pending.remove(id);
      throw StateError('内核调用 $method 超时（20 秒无响应）');
    }
  }

  // Minimal malloc/free via libc to avoid an ffi package dependency.
  static final DynamicLibrary _libc = DynamicLibrary.open('libc.so');
  static final Pointer<Uint8> Function(int) _malloc = _libc.lookupFunction<
      Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  static final void Function(Pointer<Uint8>) _free = _libc
      .lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>(
          'free');

  Pointer<Uint8> _allocBytes(List<int> bytes) {
    final p = _malloc(bytes.isEmpty ? 1 : bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    return p;
  }

  void _freeBytes(Pointer<Uint8> p) => _free(p);

  @override
  Future<void> start() async {
    if (_session != 0) return; // idempotent: session already open
    if (!_ffiReady) {
      _lib = DynamicLibrary.open('libconcord.so');
      _initDartApi = _lib!.lookupFunction<_InitDartApiC,
          int Function(Pointer<Void>)>('concord_init_dart_api');
      _open = _lib!.lookupFunction<_OpenC, int Function(int)>('concord_open');
      _send = _lib!.lookupFunction<_SendC,
          int Function(int, Pointer<Uint8>, int)>('concord_send');
      _close =
          _lib!.lookupFunction<_CloseC, void Function(int)>('concord_close');
      if (_initDartApi(NativeApi.initializeApiDLData) != 0) {
        throw StateError('concord_init_dart_api 失败');
      }
      _ffiReady = true;
    }
    _port = ReceivePort();
    _port!.listen(_onMessage);
    _session = _open(_port!.sendPort.nativePort);
    if (_session == 0) {
      _port?.close();
      _port = null;
      throw StateError('concord_open 失败（内核进程未启动）');
    }
    try {
      await _rpc('core.hello', {
        'protocol': {'min': 1, 'max': 1},
        'client': {'name': 'proxy-app', 'version': '0.1.2'},
      });
      await _rpc('core.init', coreInitParams(_homeDir, sdkInt));
    } catch (e) {
      await _closeSession();
      rethrow;
    }
  }

  Future<void> _closeSession() async {
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('内核会话已关闭'));
    }
    _pending.clear();
    if (_session != 0 && _ffiReady) _close(_session);
    _session = 0;
    _engineStarted = false;
    _trafficSub = null;
    _connectionSub = null;
    _logSub = null;
    _connById.clear();
    _port?.close();
    _port = null;
  }

  void _refillCredit(int sub) {
    try {
      _sendRaw({
        'jsonrpc': '2.0',
        'method': '\$/credit',
        'params': {'sub': sub, 'n': 1},
      });
    } catch (_) {
      // Session closing; nothing to refill.
    }
  }

  void _onMessage(dynamic msg) {
    try {
      final text = msg is String ? msg : utf8.decode((msg as List).cast<int>());
      final map = jsonDecode(text) as Map<String, dynamic>;
      final id = map['id'];
      if (id is int && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        if (map['error'] != null) {
          completer.completeError(
              StateError('内核报错：${describeRpcError(map['error'])}'));
        } else {
          completer.complete(
              (map['result'] as Map?)?.cast<String, dynamic>() ?? {});
        }
        return;
      }
      if (map['method'] == '\$/event') {
        final params = (map['params'] as Map?)?.cast<String, dynamic>() ?? {};
        final sub = (params['sub'] as num?)?.toInt();
        final events = eventDataList(params);
        if (sub != null && sub == _trafficSub) {
          for (final e in events) {
            final sample = trafficFromJson(e);
            if (sample != null) _traffic.add(sample);
          }
        } else if (sub != null && sub == _connectionSub) {
          for (final e in events) {
            _applyConnectionDelta(e);
          }
          _connections.add(_connById.values.toList()
            ..sort((a, b) => b.startedAt.compareTo(a.startedAt)));
        } else if (sub != null && sub == _logSub) {
          for (final e in events) {
            final level = switch (e['level']) {
              'warning' => 'warn',
              'error' => 'error',
              _ => 'info',
            };
            _coreLogs.add(LogItem(DateTime.now(), level,
                '内核：${e['text'] ?? ''}'));
          }
        }
        if (sub != null) _refillCredit(sub);
      }
    } catch (e) {
      _log('warn', '解析内核消息失败：$e');
    }
  }

  void _applyConnectionDelta(Map<String, dynamic> delta) {
    for (final raw in (delta['opened'] as List? ?? const [])) {
      final item = connectionFromJson(raw);
      if (item != null) _connById[item.id] = item;
    }
    for (final raw in (delta['counters'] as List? ?? const [])) {
      if (raw is! Map) continue;
      final m = raw.cast<String, dynamic>();
      final item = _connById[(m['id'] as num?)?.toInt()];
      if (item != null) {
        item.up = (m['upload'] as num?)?.toInt() ?? item.up;
        item.down = (m['download'] as num?)?.toInt() ?? item.down;
      }
    }
    for (final raw in (delta['closed'] as List? ?? const [])) {
      _connById.remove((raw as num?)?.toInt());
    }
  }

  Future<void> _ensureWatches() async {
    if (_trafficSub == null) {
      try {
        final r = await _rpc('traffic.watch', {'intervalMs': 1000});
        _trafficSub = (r['sub'] as num?)?.toInt();
        final sample = trafficFromJson(r['snapshot']);
        if (sample != null) _traffic.add(sample);
      } catch (e) {
        _log('warn', '流量订阅失败（不影响代理）：$e');
      }
    }
    if (_connectionSub == null) {
      try {
        final r = await _rpc('connection.watch', {'counters': true});
        _connectionSub = (r['sub'] as num?)?.toInt();
        final snapshot = (r['snapshot'] as Map?)?.cast<String, dynamic>();
        _connById.clear();
        for (final raw in (snapshot?['connections'] as List? ?? const [])) {
          final item = connectionFromJson(raw);
          if (item != null) _connById[item.id] = item;
        }
        _connections.add(_connById.values.toList());
      } catch (e) {
        _log('warn', '连接列表订阅失败（不影响代理）：$e');
      }
    }
    if (_logSub == null) {
      try {
        final r = await _rpc('log.watch', {'level': 'info'});
        _logSub = (r['sub'] as num?)?.toInt();
      } catch (e) {
        _log('warn', '内核日志订阅失败（不影响代理）：$e');
      }
    }
  }

  @override
  Future<void> applyProfile(
    String rawYaml, {
    required String mode,
    Map<String, String> selection = const {},
    bool startEngine = true,
  }) async {
    // The core reads config.yaml from its home directory when no profile ref
    // is given; write the subscription there verbatim.
    final file = File('$_homeDir/config.yaml');
    await file.parent.create(recursive: true);
    await file.writeAsString(rawYaml);
    await _rpc('config.apply', {
      'overlay': {'mode': mode},
      if (selection.isNotEmpty) 'selection': selection,
    });
    if (startEngine) {
      if (!_engineStarted) {
        await _rpc('engine.start');
        _engineStarted = true;
      }
      await _ensureWatches();
    }
  }

  @override
  Future<void> setMode(String mode) async {
    await _rpc('config.patch', {'mode': mode});
  }

  /// Called by the native layer flow after VpnService.establish(): the fd is
  /// adopted by the core and named in tun.start. Kept here so the sequence
  /// lives next to the other RPC calls.
  Future<void> startTunWithAdoptedHandle(int handle) async {
    await _rpc('tun.start', {
      'source': {'kind': 'inherited', 'handle': handle},
      'mtu': 1500,
    });
  }

  @override
  Future<void> selectProxy(String group, String proxy) async {
    await _rpc('proxy.select', {'group': group, 'proxy': proxy});
  }

  @override
  Future<int?> delayTest(String proxy) async {
    final r = await _rpc('delay.test', {
      'proxy': proxy,
      'url': 'https://www.gstatic.com/generate_204',
      'timeout': 5000,
    });
    return parseDelayValue(r);
  }

  @override
  Future<void> stop() async {
    if (_session == 0) return;
    try {
      await _rpc('tun.stop');
    } catch (e) {
      _log('warn', 'tun.stop 失败：$e');
    }
    try {
      await _rpc('engine.stop');
    } catch (e) {
      _log('warn', 'engine.stop 失败：$e');
    }
    await _closeSession();
  }
}

/// Thin wrapper over the Android platform channel implemented in Kotlin
/// (MainActivity / ProxyVpnService).
class NativeBridge {
  static const _channel = MethodChannel('proxyapp/core');

  static Future<String> storageDir() async =>
      await _channel.invokeMethod<String>('storageDir') ?? Directory.systemTemp.path;

  static Future<Map<String, dynamic>> coreStatus() async {
    final r = await _channel.invokeMapMethod<String, dynamic>('coreStatus');
    return r ?? {'libPresent': false};
  }

  /// Loads the JNI shim and starts the Concord core (once per process) so
  /// the RPC session can open. Structured result: on failure it carries
  /// shimLoaded / the original loadError / concord_start rc so callers
  /// can show the concrete reason. Demo builds report libPresent=false.
  static Future<CoreStartResult> startCore() async =>
      CoreStartResult.fromChannel(
          await _channel.invokeMethod<Object?>('startCore'));

  /// Returns true when the VPN service is running after this call.
  /// [mock] establishes the TUN without a default route so demo mode can
  /// never black-hole the device's traffic.
  static Future<bool> startVpn({required bool mock}) async =>
      await _channel.invokeMethod<bool>('startVpn', {'mock': mock}) ?? false;

  static Future<void> stopVpn() async => _channel.invokeMethod('stopVpn');

  static Future<bool> vpnRunning() async =>
      await _channel.invokeMethod<bool>('vpnRunning') ?? false;

  /// Opens the system document picker; returns file text or null.
  static Future<String?> pickTextFile() => _channel.invokeMethod<String>('pickTextFile');
}
