import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/services.dart';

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
abstract class CoreBridge {
  bool get isRealCore;
  String get coreLabel;
  Future<void> start();
  Future<void> stop();
  Future<void> applyProfile(String rawYaml, {required String mode});
  Future<void> selectProxy(String group, String proxy);
  Future<int?> delayTest(String proxy);
  Stream<TrafficSample> get traffic;
}

class TrafficSample {
  TrafficSample(this.upRate, this.downRate, this.totalUp, this.totalDown);
  final int upRate;
  final int downRate;
  final int totalUp;
  final int totalDown;
}

class MockCoreBridge implements CoreBridge {
  final _traffic = StreamController<TrafficSample>.broadcast();
  Timer? _timer;
  final _rnd = Random();
  int _totalUp = 0;
  int _totalDown = 0;
  bool _running = false;

  @override
  bool get isRealCore => false;
  @override
  String get coreLabel => '演示内核（mock，不转发流量）';
  @override
  Stream<TrafficSample> get traffic => _traffic.stream;

  @override
  Future<void> start() async {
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
  Future<void> applyProfile(String rawYaml, {required String mode}) async {}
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
// RPC methods used here: core.hello, core.init, config.apply, engine.start,
// tun.start, tun.stop, engine.stop, proxy.select, delay.test, traffic.watch.
// ---------------------------------------------------------------------------

typedef _InitDartApiC = Int32 Function(Pointer<Void>);
typedef _OpenC = Uint64 Function(Int64);
typedef _SendC = Int32 Function(Uint64, Pointer<Uint8>, IntPtr);
typedef _CloseC = Void Function(Uint64);

class ConcordCoreBridge implements CoreBridge {
  ConcordCoreBridge(this._homeDir);

  final String _homeDir;
  final _traffic = StreamController<TrafficSample>.broadcast();
  DynamicLibrary? _lib;
  int _session = 0;
  int _nextId = 1;
  ReceivePort? _port;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  late final int Function(Pointer<Void>) _initDartApi;
  late final int Function(int) _open;
  late final int Function(int, Pointer<Uint8>, int) _send;
  late final void Function(int) _close;

  @override
  bool get isRealCore => true;
  @override
  String get coreLabel => 'Concord 内核（libconcord.so）';
  @override
  Stream<TrafficSample> get traffic => _traffic.stream;

  Future<Map<String, dynamic>> _rpc(String method, [Map<String, dynamic>? params]) {
    final id = _nextId++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    final payload = utf8.encode(jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params ?? <String, dynamic>{},
    }));
    final buf = _allocBytes(payload);
    try {
      final ok = _send(_session, buf, payload.length);
      if (ok == 0) {
        _pending.remove(id);
        completer.completeError(StateError('concord_send failed for $method'));
      }
    } finally {
      _freeBytes(buf);
    }
    return completer.future.timeout(const Duration(seconds: 20));
  }

  // Minimal malloc/free via libc to avoid an ffi package dependency.
  static final DynamicLibrary _libc = DynamicLibrary.open('libc.so');
  static final Pointer<Uint8> Function(int) _malloc =
      _libc.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  static final void Function(Pointer<Uint8>) _free =
      _libc.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');

  Pointer<Uint8> _allocBytes(List<int> bytes) {
    final p = _malloc(bytes.isEmpty ? 1 : bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    return p;
  }

  void _freeBytes(Pointer<Uint8> p) => _free(p);

  @override
  Future<void> start() async {
    _lib = DynamicLibrary.open('libconcord.so');
    _initDartApi = _lib!.lookupFunction<_InitDartApiC, int Function(Pointer<Void>)>(
        'concord_init_dart_api');
    _open = _lib!.lookupFunction<_OpenC, int Function(int)>('concord_open');
    _send = _lib!
        .lookupFunction<_SendC, int Function(int, Pointer<Uint8>, int)>('concord_send');
    _close = _lib!.lookupFunction<_CloseC, void Function(int)>('concord_close');

    if (_initDartApi(NativeApi.initializeApiDLData) != 0) {
      throw StateError('concord_init_dart_api failed');
    }
    _port = ReceivePort();
    _port!.listen(_onMessage);
    _session = _open(_port!.sendPort.nativePort);
    if (_session == 0) throw StateError('concord_open failed (core not started?)');
    await _rpc('core.hello', {
      'protocol': {'min': 1, 'max': 1},
      'client': {'name': 'proxy-app', 'version': '0.1.0'},
    });
    await _rpc('core.init', {'home': _homeDir});
  }

  void _onMessage(dynamic msg) {
    try {
      final text = msg is String ? msg : utf8.decode((msg as List).cast<int>());
      final map = jsonDecode(text) as Map<String, dynamic>;
      final id = map['id'];
      if (id is int && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        if (map['error'] != null) {
          completer.completeError(StateError('core error: ${map['error']}'));
        } else {
          completer.complete((map['result'] as Map?)?.cast<String, dynamic>() ?? {});
        }
        return;
      }
      // Stream events arrive as $/event notifications.
      if (map['method'] == '\$/event') {
        final params = (map['params'] as Map?)?.cast<String, dynamic>() ?? {};
        final data = (params['data'] as Map?)?.cast<String, dynamic>() ?? params;
        if (data.containsKey('totalUp')) {
          _traffic.add(TrafficSample(
            (data['up'] as num?)?.toInt() ?? 0,
            (data['down'] as num?)?.toInt() ?? 0,
            (data['totalUp'] as num?)?.toInt() ?? 0,
            (data['totalDown'] as num?)?.toInt() ?? 0,
          ));
        }
      }
    } catch (_) {
      // Ignore malformed frames; the core also logs to logcat.
    }
  }

  @override
  Future<void> applyProfile(String rawYaml, {required String mode}) async {
    // The core reads config.yaml from its home directory when no profile ref
    // is given; write the subscription there verbatim.
    final file = File('$_homeDir/config.yaml');
    await file.parent.create(recursive: true);
    await file.writeAsString(rawYaml);
    await _rpc('config.apply', {
      'overlay': {'mode': mode},
    });
    await _rpc('engine.start');
    await _rpc('traffic.watch', {'intervalMs': 1000});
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
    final r = await _rpc('delay.test', {'proxy': proxy, 'timeout': 5000});
    return (r['delay'] as num?)?.toInt() ?? (r['ms'] as num?)?.toInt();
  }

  @override
  Future<void> stop() async {
    try {
      await _rpc('tun.stop');
    } catch (_) {}
    try {
      await _rpc('engine.stop');
    } catch (_) {}
    if (_session != 0) _close(_session);
    _session = 0;
    _port?.close();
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
  /// the RPC session can open. False in demo builds without libconcord.so.
  static Future<bool> startCore() async =>
      await _channel.invokeMethod<bool>('startCore') ?? false;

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
