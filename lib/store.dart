import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'core_bridge.dart';
import 'models.dart';
import 'yaml_parse.dart';

class AppStore extends ChangeNotifier {
  AppStore(this.bridge);

  CoreBridge bridge;
  bool coreLibPresent = false;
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
  Timer? _connTimer;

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
    if (coreLibPresent && bridge is MockCoreBridge) {
      bridge = ConcordCoreBridge('$storageDirPath/core-home');
    }
    await _loadPersisted();
    if (profiles.isEmpty) {
      profiles.add(_demoProfile());
      log('warn', '当前为内置演示配置（假节点），请在「订阅」页导入你的订阅');
    }
    if (!bridge.isRealCore) {
      log('warn', '未检测到 libconcord.so，运行在演示模式：不转发任何流量');
    }
    _trafficSub = bridge.traffic.listen((t) {
      traffic = t;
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
      name: '演示配置（假数据）',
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
        final parsed = parseClashYaml(yaml);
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

  Future<void> toggleConnection() async {
    if (connecting) return;
    if (connected) {
      connecting = true;
      notifyListeners();
      try {
        await bridge.stop();
        await NativeBridge.stopVpn();
      } catch (e) {
        log('error', '断开时出错：$e');
      }
      connected = false;
      connectedSince = null;
      connections.clear();
      _connTimer?.cancel();
      traffic = TrafficSample(0, 0, traffic.totalUp, traffic.totalDown);
      log('info', '已断开');
      connecting = false;
      notifyListeners();
      return;
    }

    connecting = true;
    notifyListeners();
    try {
      if (bridge.isRealCore) {
        // Real-core order: start core (JNI) -> RPC session -> apply config
        // -> establish VPN (service registers platform host, core adopts
        // the TUN fd) -> tun.start naming the adopted handle.
        if (!await NativeBridge.startCore()) {
          throw StateError('Concord 内核启动失败（libconcord.so/shim 不可用）');
        }
        await bridge.start();
        final p = activeProfile;
        if (p != null) {
          await bridge.applyProfile(p.rawYaml, mode: mode.clashValue);
        }
        final ok = await NativeBridge.startVpn(mock: false);
        if (!ok) {
          throw StateError('VPN 授权未通过或 TUN 交接失败');
        }
        final status = await NativeBridge.coreStatus();
        final handle = (status['tunHandle'] as num?)?.toInt() ?? 0;
        if (handle == 0) {
          throw StateError('内核未取得 TUN fd（tunHandle=0）');
        }
        await (bridge as ConcordCoreBridge).startTunWithAdoptedHandle(handle);
      } else {
        final ok = await NativeBridge.startVpn(mock: true);
        if (!ok) {
          log('warn', 'VPN 授权未通过或服务启动失败');
          connecting = false;
          notifyListeners();
          return;
        }
        await bridge.start();
        final p = activeProfile;
        if (p != null) {
          await bridge.applyProfile(p.rawYaml, mode: mode.clashValue);
        }
      }
      connected = true;
      connectedSince = DateTime.now();
      log('info', bridge.isRealCore ? '已连接（Concord 内核）' : '已连接（演示模式，不转发流量）');
      _startMockConnections();
    } catch (e) {
      log('error', '连接失败：$e');
      await NativeBridge.stopVpn();
    }
    connecting = false;
    notifyListeners();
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

  Future<void> selectNode(ProxyGroup group, String nodeName) async {
    group.selected = nodeName;
    notifyListeners();
    await persist();
    try {
      await bridge.selectProxy(group.name, nodeName);
      log('info', '${group.name} → $nodeName');
    } catch (e) {
      log('error', '切换节点失败：$e');
    }
  }

  Future<void> testDelay(ProxyNode node) async {
    node.delayMs = null;
    notifyListeners();
    try {
      node.delayMs = await bridge.delayTest(node.name);
    } catch (_) {
      node.delayMs = -1;
    }
    notifyListeners();
  }

  Future<void> testAllDelays() async {
    final p = activeProfile;
    if (p == null) return;
    await Future.wait(p.nodes.map(testDelay));
    log('info', bridge.isRealCore ? '延迟测试完成' : '延迟测试完成（演示数据）');
  }

  void setMode(ProxyMode m) {
    mode = m;
    notifyListeners();
    persist();
    log('info', '模式切换为${m.label}');
    if (connected && activeProfile != null) {
      bridge.applyProfile(activeProfile!.rawYaml, mode: m.clashValue);
    }
  }

  /// Imports a profile from raw YAML text. Returns an error string or null.
  Future<String?> importYaml(String name, String yaml, {String url = ''}) async {
    final parsed = parseClashYaml(yaml);
    if (parsed.nodes.isEmpty && parsed.groups.isEmpty) {
      return '没有解析到节点，请确认是 Clash 格式的订阅/YAML';
    }
    final p = Profile(
      name: name,
      url: url,
      rawYaml: yaml,
      updatedAt: DateTime.now(),
      nodes: parsed.nodes,
      groups: parsed.groups,
    );
    for (final g in p.groups) {
      if (g.members.isNotEmpty) g.selected = g.members.first;
    }
    profiles.add(p);
    activeProfileIndex = profiles.length - 1;
    await persist();
    log('info', '已导入配置「$name」：${p.nodes.length} 个节点、${p.groups.length} 个代理组');
    notifyListeners();
    return null;
  }

  Future<String?> importFromUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      return '订阅链接格式不正确';
    }
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'proxy-app/0.1.0 (Clash compatible)');
      final resp = await req.close().timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) return '订阅下载失败：HTTP ${resp.statusCode}';
      final text = await resp.transform(utf8.decoder).join();
      client.close();
      final name = uri.host.isEmpty ? '订阅' : '订阅 · ${uri.host}';
      return await importYaml(name, text, url: url.trim());
    } catch (e) {
      return '订阅下载失败：$e';
    }
  }

  Future<String?> updateProfile(Profile p) async {
    if (p.url.isEmpty) return '该配置没有订阅链接，无法在线更新';
    final uri = Uri.parse(p.url);
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, 'proxy-app/0.1.0 (Clash compatible)');
      final resp = await req.close().timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) return '更新失败：HTTP ${resp.statusCode}';
      final text = await resp.transform(utf8.decoder).join();
      client.close();
      final parsed = parseClashYaml(text);
      if (parsed.nodes.isEmpty) return '更新内容没有解析到节点，已保留旧配置';
      p.rawYaml = text;
      p.nodes = parsed.nodes;
      p.groups = parsed.groups;
      p.updatedAt = DateTime.now();
      await persist();
      log('info', '配置「${p.name}」已更新：${p.nodes.length} 个节点');
      notifyListeners();
      return null;
    } catch (e) {
      return '更新失败：$e';
    }
  }

  Future<void> removeProfile(Profile p) async {
    profiles.remove(p);
    if (activeProfileIndex >= profiles.length) {
      activeProfileIndex = profiles.isEmpty ? 0 : profiles.length - 1;
    }
    await persist();
    notifyListeners();
  }

  @override
  void dispose() {
    _trafficSub?.cancel();
    _connTimer?.cancel();
    super.dispose();
  }
}
