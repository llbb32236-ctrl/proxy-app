import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'models.dart';
import 'subscription.dart';
import 'yaml_parse.dart';

/// Subscription download User-Agent. Many airport panels decide the
/// subscription format (Clash YAML vs generic base64) by sniffing the UA
/// for a known Clash client; an unknown UA often gets an HTML page or a
/// format we cannot use. We therefore identify with a clash-verge style UA
/// for compatibility (see README).
const subscriptionUserAgent = 'clash-verge/2.4.0';

/// Name/raw markers of the built-in demo profile shipped in early builds.
const demoProfileName = '演示配置（假数据）';

bool isDemoProfile(Profile p) =>
    p.name == demoProfileName ||
    (p.rawYaml.contains('DEMO ·') && p.rawYaml.contains('.example.com'));

class AppStore extends ChangeNotifier {
  AppStore(this.bridge);

  CoreBridge bridge;
  bool coreLibPresent = false;

  /// JNI shim (libconcord_jni.so) loaded in the native layer; shown in
  /// settings / core-status log so a shim load failure is distinguishable
  /// from a missing core.
  bool coreShimLoaded = false;

  /// Original native load-failure message, when any.
  String? coreLoadError;
  String storageDirPath = '';

  bool connected = false;
  bool connecting = false;
  ProxyMode mode = ProxyMode.rule;
  TrafficSample traffic = TrafficSample(0, 0, 0, 0);
  DateTime? connectedSince;

  final List<Profile> profiles = [];
  int activeProfileIndex = 0;
  final List<LogItem> logs = [];
  final List<ConnItem> connections = [];

  StreamSubscription<TrafficSample>? _trafficSub;
  StreamSubscription<List<ConnItem>>? _connSub;
  StreamSubscription<LogItem>? _coreLogSub;
  Timer? _connTimer;

  /// Node names with a delay test in flight (UI shows 测试中…).
  final Set<String> testingNodes = {};
  bool testingAll = false;

  Profile? get activeProfile =>
      profiles.isEmpty ? null : profiles[activeProfileIndex.clamp(0, profiles.length - 1)];

  String get currentNodeName {
    final p = activeProfile;
    if (p == null) return '未选择';
    for (final g in p.groups) {
      if (g.selected != null && g.selected!.isNotEmpty) return g.selected!;
    }
    return p.nodes.isEmpty ? '无节点' : p.nodes.first.name;
  }

  void log(String level, String message) {
    logs.insert(0, LogItem(DateTime.now(), level, message));
    if (logs.length > 300) logs.removeLast();
    notifyListeners();
  }

  Future<void> init() async {
    storageDirPath = await NativeBridge.storageDir();
    final status = await NativeBridge.coreStatus();
    coreLibPresent = status['libPresent'] == true;
    coreShimLoaded = status['shimLoaded'] == true;
    coreLoadError = status['loadError'] as String?;
    if (coreLibPresent && bridge is MockCoreBridge) {
      bridge = ConcordCoreBridge('$storageDirPath/core-home',
          sdkInt: (status['sdkInt'] as num?)?.toInt());
    }
    await _loadPersisted();
    if (bridge.isRealCore) {
      // Migration: early builds persisted the demo profile even with a real
      // core, so users saw fake nodes. Remove it; never re-add in real mode.
      final before = profiles.length;
      profiles.removeWhere(isDemoProfile);
      if (profiles.length != before) {
        if (activeProfileIndex >= profiles.length) {
          activeProfileIndex = profiles.isEmpty ? 0 : profiles.length - 1;
        }
        await persist();
        log('info', '已清除旧版本留下的演示配置（假节点）');
      }
      if (profiles.isEmpty) {
        log('warn', '尚未导入订阅，请在「订阅」页导入后才能连接');
      }
    } else if (profiles.isEmpty) {
      profiles.add(_demoProfile());
      log('warn', '当前为内置演示配置（假节点），请在「订阅」页导入你的订阅');
    }
    if (!bridge.isRealCore) {
      log('warn', '未检测到 libconcord.so，运行在演示模式：不转发任何流量');
    }
    bridge.onLog = log;
    _trafficSub = bridge.traffic.listen((t) {
      traffic = t;
      notifyListeners();
    });
    _connSub = bridge.connections.listen((items) {
      if (!bridge.isRealCore) return;
      connections
        ..clear()
        ..addAll(items);
      notifyListeners();
    });
    _coreLogSub = bridge.coreLogs.listen((item) {
      logs.insert(0, item);
      if (logs.length > 300) logs.removeLast();
      notifyListeners();
    });
    notifyListeners();
  }

  Profile _demoProfile() {
    const yaml = '''
mode: rule
proxies:
  - name: "DEMO · 香港 01"
    type: ss
    server: hk1.example.com
    port: 8388
  - name: "DEMO · 日本 01"
    type: vmess
    server: jp1.example.com
    port: 443
  - name: "DEMO · 新加坡 01"
    type: trojan
    server: sg1.example.com
    port: 443
  - name: "DEMO · 美国 01"
    type: vless
    server: us1.example.com
    port: 443
proxy-groups:
  - name: 节点选择
    type: select
    proxies:
      - "DEMO · 香港 01"
      - "DEMO · 日本 01"
      - "DEMO · 新加坡 01"
      - "DEMO · 美国 01"
  - name: 自动选择
    type: url-test
    proxies: ["DEMO · 香港 01", "DEMO · 日本 01", "DEMO · 新加坡 01"]
''';
    final parsed = parseClashYaml(yaml);
    final p = Profile(
      name: demoProfileName,
      rawYaml: yaml,
      updatedAt: DateTime.now(),
      nodes: parsed.nodes,
      groups: parsed.groups,
    );
    if (p.groups.isNotEmpty && p.nodes.isNotEmpty) {
      p.groups.first.selected = p.nodes.first.name;
    }
    return p;
  }

  File get _stateFile => File('$storageDirPath/proxy-app-state.json');

  Future<void> _loadPersisted() async {
    try {
      if (!await _stateFile.exists()) return;
      final map = jsonDecode(await _stateFile.readAsString()) as Map<String, dynamic>;
      mode = ProxyMode.values.firstWhere(
        (m) => m.clashValue == map['mode'],
        orElse: () => ProxyMode.rule,
      );
      for (final item in (map['profiles'] as List? ?? [])) {
        final m = (item as Map).cast<String, dynamic>();
        final yaml = m['rawYaml'] as String? ?? '';
        ParsedProfile parsed;
        try {
          parsed = parseClashYaml(yaml);
        } catch (_) {
          parsed = ParsedProfile([], [], null);
        }
        final p = Profile(
          name: m['name'] as String? ?? '未命名',
          url: m['url'] as String? ?? '',
          rawYaml: yaml,
          updatedAt: DateTime.tryParse(m['updatedAt'] as String? ?? ''),
          nodes: parsed.nodes,
          groups: parsed.groups,
        );
        final selections = (m['selections'] as Map?)?.cast<String, dynamic>() ?? {};
        for (final g in p.groups) {
          g.selected = selections[g.name] as String?;
        }
        profiles.add(p);
      }
      activeProfileIndex = (map['activeProfileIndex'] as num?)?.toInt() ?? 0;
    } catch (e) {
      log('error', '读取本地状态失败：$e');
    }
  }

  Future<void> persist() async {
    try {
      final map = {
        'mode': mode.clashValue,
        'activeProfileIndex': activeProfileIndex,
        'profiles': profiles
            .map((p) => {
                  'name': p.name,
                  'url': p.url,
                  'rawYaml': p.rawYaml,
                  'updatedAt': p.updatedAt?.toIso8601String(),
                  'selections': {for (final g in p.groups) g.name: g.selected},
                })
            .toList(),
      };
      await _stateFile.writeAsString(jsonEncode(map));
    } catch (_) {}
  }

  /// Whether connecting makes sense: a real profile with nodes must be
  /// active. In real-core mode the demo profile never counts.
  bool get canConnect {
    final p = activeProfile;
    if (p == null || p.nodes.isEmpty) return false;
    if (bridge.isRealCore && isDemoProfile(p)) return false;
    return true;
  }

  String get connectBlockReason {
    if (activeProfile == null) return '尚未导入订阅，请先到「订阅」页导入';
    if (bridge.isRealCore && isDemoProfile(activeProfile!)) {
      return '当前是演示配置（假节点），请先到「订阅」页导入真实订阅';
    }
    return '当前配置没有可用节点，请重新导入订阅';
  }

  Map<String, String> get _selectionMap {
    final p = activeProfile;
    if (p == null) return const {};
    return {
      for (final g in p.groups)
        if (g.selected != null && g.selected!.isNotEmpty) g.name: g.selected!,
    };
  }

  /// Opens the core RPC session (and loads the active profile into the
  /// core) without connecting the VPN, so delay tests and node selection
  /// work before the user taps connect. Previously those buttons called
  /// RPC on a session that only existed while connected and failed
  /// silently. Throws a readable error on failure.
  Future<void> ensureCoreSession({bool applyConfig = true}) async {
    if (!bridge.isRealCore) {
      if (!bridge.sessionReady) await bridge.start();
      return;
    }
    if (!bridge.sessionReady) {
      log('info', '正在启动内核…');
      final result = await NativeBridge.startCore();
      coreLibPresent = result.libPresent;
      coreShimLoaded = result.shimLoaded;
      coreLoadError = result.loadError;
      if (bridge is ConcordCoreBridge) {
        (bridge as ConcordCoreBridge).sdkInt = result.sdkInt;
      }
      if (!result.ok) {
        // Concrete reason (dlopen message / concord_start rc) in both
        // the log page and the error the caller surfaces.
        final reason = result.describeFailure();
        log('error', reason);
        notifyListeners();
        throw StateError(reason);
      }
      await bridge.start();
      log('info', '内核会话已打开（shim 已加载，concord_start 返回 ${result.startRc ?? 0}）');
    }
    final p = activeProfile;
    if (applyConfig && p != null && !connected) {
      await bridge.applyProfile(p.rawYaml,
          mode: mode.clashValue,
          selection: _selectionMap,
          startEngine: false);
    }
  }

  Future<void> refreshCoreStatus() async {
    final status = await NativeBridge.coreStatus();
    coreLibPresent = status['libPresent'] == true;
    coreShimLoaded = status['shimLoaded'] == true;
    coreLoadError = status['loadError'] as String?;
    log(coreLoadError != null && coreLibPresent ? 'error' : 'info',
        '内核状态：${bridge.coreLabel}；libconcord.so ${coreLibPresent ? '已集成' : '未集成'}；'
        'shim ${coreShimLoaded ? '已加载' : '未加载'}；'
        '会话${bridge.sessionReady ? '已打开' : '未打开'}；'
        'VPN ${status['vpnRunning'] == true ? '运行中' : '未运行'}'
        '${status['sdkInt'] != null ? '；sdkInt=${status['sdkInt']}' : ''}'
        '${coreLoadError != null ? '；加载错误：$coreLoadError' : ''}');
    notifyListeners();
  }

  /// Returns null on success or a user-readable error (also logged).
  Future<String?> toggleConnection() async {
    if (connecting) return null;
    if (!connected && !canConnect) {
      log('warn', connectBlockReason);
      notifyListeners();
      return connectBlockReason;
    }
    connecting = true;
    notifyListeners();
    try {
      if (connected) {
        await bridge.stop();
        await NativeBridge.stopVpn();
        connected = false;
        connectedSince = null;
        connections.clear();
        _connTimer?.cancel();
        traffic = TrafficSample(0, 0, traffic.totalUp, traffic.totalDown);
        log('info', '已断开');
        return null;
      }
      if (bridge.isRealCore) {
        // Real-core order: start core (JNI) -> RPC session -> apply config
        // + engine.start -> establish VPN (service registers platform
        // host, core adopts the TUN fd) -> tun.start naming the handle.
        // Every step logs so a failure is visible in the log page and in
        // the dialog the home page shows with the returned error.
        await ensureCoreSession(applyConfig: false);
        final p = activeProfile!;
        log('info', '正在把配置「${p.name}」下发内核（${mode.label}模式）…');
        await bridge.applyProfile(p.rawYaml,
            mode: mode.clashValue, selection: _selectionMap);
        log('info', '配置已生效，正在请求 VPN 授权…');
        final ok = await NativeBridge.startVpn(mock: false);
        if (!ok) {
          throw StateError('VPN 授权未通过或 TUN 交接失败（请在系统弹窗中允许 VPN）');
        }
        final status = await NativeBridge.coreStatus();
        final handle = (status['tunHandle'] as num?)?.toInt() ?? 0;
        if (handle == 0) {
          throw StateError('内核未取得 TUN fd（tunHandle=0），TUN 交接失败');
        }
        log('info', 'VPN 已建立，正在启动 TUN 转发…');
        await (bridge as ConcordCoreBridge).startTunWithAdoptedHandle(handle);
      } else {
        final ok = await NativeBridge.startVpn(mock: true);
        if (!ok) {
          throw StateError('VPN 授权未通过或服务启动失败');
        }
        await bridge.start();
        final p = activeProfile;
        if (p != null) {
          await bridge.applyProfile(p.rawYaml, mode: mode.clashValue);
        }
      }
      connected = true;
      connectedSince = DateTime.now();
      log('info',
          bridge.isRealCore ? '已连接（Concord 内核，${mode.label}模式）' : '已连接（演示模式，不转发流量）');
      _startMockConnections();
      return null;
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      log('error', '连接/断开失败：$message');
      // Roll back partial state so the next tap starts clean.
      try {
        await bridge.stop();
      } catch (_) {}
      try {
        await NativeBridge.stopVpn();
      } catch (_) {}
      connected = false;
      connectedSince = null;
      return message;
    } finally {
      connecting = false;
      notifyListeners();
    }
  }

  void _startMockConnections() {
    if (bridge.isRealCore) return; // real connection list comes from core RPC
    const hosts = [
      'example.com:443',
      'api.example.org:443',
      'cdn.example.net:443',
      'news.example.com:80',
    ];
    var i = 0;
    _connTimer?.cancel();
    _connTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!connected) return;
      connections.insert(
        0,
        ConnItem(hosts[i++ % hosts.length], 'DOMAIN-SUFFIX', currentNodeName,
            1024 * (i * 7 % 90 + 3), 1024 * (i * 31 % 700 + 20), DateTime.now()),
      );
      if (connections.length > 60) connections.removeLast();
      notifyListeners();
    });
  }

  /// Returns null on success or a user-readable error (also logged).
  Future<String?> selectNode(ProxyGroup group, String nodeName) async {
    group.selected = nodeName;
    notifyListeners();
    await persist();
    try {
      await ensureCoreSession();
      await bridge.selectProxy(group.name, nodeName);
      log('info', '已切换：${group.name} → $nodeName');
      return null;
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      log('error', '切换节点失败（${group.name} → $nodeName）：$message');
      return message;
    }
  }

  /// Returns null on success or a user-readable error (also logged).
  /// Result lands in [ProxyNode.delayMs]: ms, -1 timeout, -2 failure.
  Future<String?> testDelay(ProxyNode node) async {
    if (testingNodes.contains(node.name)) return null;
    testingNodes.add(node.name);
    node.delayMs = null;
    notifyListeners();
    try {
      await ensureCoreSession();
      node.delayMs = await bridge.delayTest(node.name) ?? -2;
      if (node.delayMs! < 0) {
        log('warn',
            '节点「${node.name}」测速${node.delayMs == -1 ? '超时' : '失败'}');
      }
      return null;
    } catch (e) {
      node.delayMs = -2;
      final message = e is StateError ? e.message : '$e';
      log('error', '节点「${node.name}」测速失败：$message');
      return message;
    } finally {
      testingNodes.remove(node.name);
      notifyListeners();
    }
  }

  /// Tests every node with bounded concurrency; returns a summary line.
  Future<String> testAllDelays() async {
    final p = activeProfile;
    if (p == null || p.nodes.isEmpty) return '暂无节点可测速，请先导入订阅';
    if (testingAll) return '正在测速中…';
    testingAll = true;
    notifyListeners();
    log('info', '开始测速：${p.nodes.length} 个节点…');
    var ok = 0;
    var failed = 0;
    String? firstError;
    final queue = List<ProxyNode>.of(p.nodes);
    Future<void> worker() async {
      while (queue.isNotEmpty) {
        final node = queue.removeAt(0);
        final err = await testDelay(node);
        if (err != null) firstError ??= err;
        if ((node.delayMs ?? -2) >= 0) {
          ok++;
        } else {
          failed++;
        }
      }
    }

    try {
      await Future.wait(List.generate(8, (_) => worker()));
    } finally {
      testingAll = false;
      notifyListeners();
    }
    final summary =
        '测速完成：$ok 个可用，$failed 个超时/失败${bridge.isRealCore ? '' : '（演示数据）'}'
        '${firstError != null ? '。首个错误：$firstError' : ''}';
    log(failed == p.nodes.length ? 'error' : 'info', summary);
    return summary;
  }

  /// Returns null on success or a user-readable error (also logged).
  /// While connected the core is patched live via `config.patch`;
  /// while disconnected the mode is persisted and applied on connect.
  Future<String?> setMode(ProxyMode m) async {
    if (mode == m) return null;
    mode = m;
    notifyListeners();
    await persist();
    log('info', '模式切换为${m.label}${connected ? '' : '（连接后生效）'}');
    if (!connected) return null;
    try {
      await bridge.setMode(m.clashValue);
      log('info', '内核已切换为${m.label}模式');
      return null;
    } catch (e) {
      final message = e is StateError ? e.message : '$e';
      log('error', '模式下发内核失败：$message');
      return message;
    }
  }

  Future<void> setActiveProfile(int index) async {
    if (index < 0 || index >= profiles.length) return;
    activeProfileIndex = index;
    await persist();
    log('info', '当前配置：${profiles[index].name}');
    notifyListeners();
    if (connected) {
      final p = activeProfile!;
      try {
        await bridge.applyProfile(p.rawYaml,
            mode: mode.clashValue, selection: _selectionMap);
        log('info', '新配置已下发内核');
      } catch (e) {
        log('error', '新配置下发内核失败：$e');
      }
    }
  }

  void clearLogs() {
    logs.clear();
    notifyListeners();
  }

  String _fail(String message) {
    log('error', message);
    return message;
  }

  /// Imports a profile from subscription content of any supported format
  /// (Clash YAML / base64 generic subscription / plain URI list).
  /// Returns an error string or null. Failures are also written to logs.
  Future<String?> importSubscription(String name, String content,
      {String url = '', int? byteCount}) async {
    ImportedSubscription imported;
    try {
      imported = parseSubscription(content);
    } on SubscriptionException catch (e) {
      final size = byteCount ?? utf8.encode(content).length;
      return _fail('订阅解析失败：${e.message}（内容 $size 字节）');
    }
    final p = Profile(
      name: name.isEmpty ? '订阅' : name,
      url: url,
      rawYaml: imported.rawYaml,
      updatedAt: DateTime.now(),
      nodes: imported.nodes,
      groups: imported.groups,
    );
    for (final g in p.groups) {
      if (g.members.isNotEmpty) g.selected = g.members.first;
    }
    profiles.add(p);
    activeProfileIndex = profiles.length - 1;
    await persist();
    log('info',
        '已导入配置「${p.name}」（${imported.format}）：${p.nodes.length} 个节点、${p.groups.length} 个代理组'
        '${imported.skippedLines > 0 ? '，跳过 ${imported.skippedLines} 行无法识别的内容' : ''}');
    notifyListeners();
    return null;
  }

  /// Downloads a subscription body. Throws a readable [StateError] that
  /// distinguishes download-stage failures (HTTP status / network) from
  /// parse-stage failures handled by callers. Never includes the body.
  Future<(String, int)> _downloadSubscription(Uri uri) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, subscriptionUserAgent);
      req.headers.set(HttpHeaders.acceptHeader, '*/*');
      final resp = await req.close().timeout(const Duration(seconds: 30));
      final bytes = await resp
          .fold<List<int>>([], (acc, chunk) => acc..addAll(chunk))
          .timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200) {
        throw StateError(
            '订阅下载失败：服务器返回 HTTP ${resp.statusCode}（收到 ${bytes.length} 字节）。'
            '请确认链接未过期、流量未用完');
      }
      return (utf8.decode(bytes, allowMalformed: true), bytes.length);
    } on StateError {
      rethrow;
    } catch (e) {
      throw StateError('订阅下载失败：网络错误（$e）。请检查网络后重试');
    } finally {
      client.close();
    }
  }

  Future<String?> importFromUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      return _fail('订阅链接格式不正确：应以 http:// 或 https:// 开头');
    }
    try {
      final (text, byteCount) = await _downloadSubscription(uri);
      final name = uri.host.isEmpty ? '订阅' : '订阅 · ${uri.host}';
      return await importSubscription(name, text,
          url: url.trim(), byteCount: byteCount);
    } on StateError catch (e) {
      return _fail(e.message);
    }
  }

  Future<String?> updateProfile(Profile p) async {
    if (p.url.isEmpty) return _fail('该配置没有订阅链接，无法在线更新');
    final uri = Uri.tryParse(p.url);
    if (uri == null) return _fail('该配置的订阅链接已损坏，无法更新');
    try {
      final (text, byteCount) = await _downloadSubscription(uri);
      ImportedSubscription imported;
      try {
        imported = parseSubscription(text);
      } on SubscriptionException catch (e) {
        return _fail('订阅更新解析失败：${e.message}（内容 $byteCount 字节），已保留旧配置');
      }
      final oldSelections = {for (final g in p.groups) g.name: g.selected};
      p.rawYaml = imported.rawYaml;
      p.nodes = imported.nodes;
      p.groups = imported.groups;
      for (final g in p.groups) {
        final prev = oldSelections[g.name];
        g.selected = (prev != null && g.members.contains(prev))
            ? prev
            : (g.members.isEmpty ? null : g.members.first);
      }
      p.updatedAt = DateTime.now();
      await persist();
      if (connected && identical(p, activeProfile)) {
        try {
          await bridge.applyProfile(p.rawYaml,
              mode: mode.clashValue, selection: _selectionMap);
          log('info', '更新后的配置已下发内核');
        } catch (e) {
          log('error', '更新后的配置下发内核失败：$e');
        }
      }
      log('info',
          '配置「${p.name}」已更新（${imported.format}）：${p.nodes.length} 个节点');
      notifyListeners();
      return null;
    } on StateError catch (e) {
      return _fail(e.message);
    }
  }

  Future<void> removeProfile(Profile p) async {
    if (connected && identical(p, activeProfile)) {
      await toggleConnection();
    }
    profiles.remove(p);
    log('info', '已删除配置「${p.name}」');
    if (activeProfileIndex >= profiles.length) {
      activeProfileIndex = profiles.isEmpty ? 0 : profiles.length - 1;
    }
    await persist();
    notifyListeners();
  }

  @override
  void dispose() {
    _trafficSub?.cancel();
    _connSub?.cancel();
    _coreLogSub?.cancel();
    _connTimer?.cancel();
    super.dispose();
  }
}
