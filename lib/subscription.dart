import 'dart:convert';

import 'models.dart';
import 'yaml_parse.dart';

/// Subscription import: format sniffing + conversion to a Clash profile.
///
/// Airports serve two families of subscriptions:
///  * Clash YAML (contains `proxies:`), handed to the core verbatim.
///  * Generic base64 subscriptions: the whole body is base64 of one node
///    URI per line (`ss://`, `vmess://`, `trojan://`, `vless://`,
///    `hysteria2://`, `tuic://`). These are converted here into an
///    equivalent Clash YAML (nodes + one select group + MATCH rule) which
///    becomes the stored profile text.
/// Plain (unencoded) URI lists are also accepted, for paste import.
///
/// All failures throw [SubscriptionException] with a user-readable Chinese
/// message that never echoes subscription content.
class SubscriptionException implements Exception {
  SubscriptionException(this.message);
  final String message;
  @override
  String toString() => message;
}

class ImportedSubscription {
  ImportedSubscription({
    required this.rawYaml,
    required this.nodes,
    required this.groups,
    required this.format,
    this.mode,
    this.skippedLines = 0,
  });

  /// Profile text to store and hand to the core (original YAML for Clash
  /// subscriptions, synthesized YAML for URI-list subscriptions).
  final String rawYaml;
  final List<ProxyNode> nodes;
  final List<ProxyGroup> groups;

  /// 'Clash YAML' or '通用订阅（base64 节点列表）' etc., for logs.
  final String format;
  final String? mode;

  /// URI lines that could not be parsed and were skipped.
  final int skippedLines;
}

const _uriSchemes = ['ss://', 'vmess://', 'trojan://', 'vless://', 'hysteria2://', 'hy2://', 'tuic://'];

bool _looksLikeYaml(String text) {
  // Top-level Clash keys at line start. `proxy-providers:` alone counts so
  // we can give the specific "providers not fetched yet" message.
  return RegExp(
    r'^(proxies|proxy-groups|proxy-providers|mode|mixed-port|port|socks-port|rules|dns|tun)\s*:',
    multiLine: true,
  ).hasMatch(text);
}

bool _looksLikeUriList(String text) {
  for (final line in text.split('\n')) {
    final t = line.trim().toLowerCase();
    if (_uriSchemes.any(t.startsWith)) return true;
  }
  return false;
}

/// Tolerant base64 decode: ignores whitespace, accepts urlsafe alphabet and
/// missing padding. Returns null when the text is not base64/UTF-8.
String? tryDecodeBase64Text(String text) {
  var s = text.replaceAll(RegExp(r'\s+'), '');
  if (s.isEmpty || s.length % 4 == 1) return null;
  if (!RegExp(r'^[A-Za-z0-9+/=_-]+$').hasMatch(s)) return null;
  s = s.replaceAll('-', '+').replaceAll('_', '/');
  final rem = s.length % 4;
  if (rem != 0) s = s.padRight(s.length + (4 - rem), '=');
  try {
    return utf8.decode(base64Decode(s));
  } catch (_) {
    return null;
  }
}

/// Parses any supported subscription body. Throws [SubscriptionException]
/// when nothing usable is found (including zero-node results).
ImportedSubscription parseSubscription(String content) {
  final text = stripBom(content).trim();
  if (text.isEmpty) {
    throw SubscriptionException('内容为空，没有可导入的节点');
  }

  if (_looksLikeYaml(text)) {
    return _fromClashYaml(text);
  }
  if (_looksLikeUriList(text)) {
    return _fromUriList(text, '节点链接列表');
  }
  final decoded = tryDecodeBase64Text(text);
  if (decoded != null) {
    final inner = stripBom(decoded).trim();
    if (_looksLikeUriList(inner)) {
      return _fromUriList(inner, '通用订阅（base64 节点列表）');
    }
    if (_looksLikeYaml(inner)) {
      return _fromClashYaml(inner);
    }
  }
  throw SubscriptionException(
    '无法识别的订阅格式：既不是 Clash YAML，也不是 base64 通用订阅。'
    '请确认链接是订阅地址（不是机场主页），或在机场面板复制 Clash/通用订阅链接重试',
  );
}

ImportedSubscription _fromClashYaml(String text) {
  ParsedProfile parsed;
  try {
    parsed = parseClashYaml(text);
  } on FormatException catch (e) {
    throw SubscriptionException(e.message);
  }
  if (parsed.nodes.isEmpty) {
    if (parsed.hasProxyProviders) {
      throw SubscriptionException(
        '该订阅使用 proxy-providers 远程节点集，本版本暂不支持抓取 provider，'
        '请在机场面板改用包含完整 proxies 的 Clash 订阅，或通用订阅链接',
      );
    }
    throw SubscriptionException('Clash YAML 里没有解析到任何节点（proxies 为空），已拒绝导入');
  }
  return ImportedSubscription(
    rawYaml: text,
    nodes: parsed.nodes,
    groups: parsed.groups,
    format: 'Clash YAML',
    mode: parsed.mode,
  );
}

ImportedSubscription _fromUriList(String text, String format) {
  final maps = <Map<String, Object?>>[];
  final usedNames = <String>{};
  var skipped = 0;
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    Map<String, Object?>? node;
    try {
      node = parseNodeUri(line);
    } catch (_) {
      node = null;
    }
    if (node == null) {
      skipped++;
      continue;
    }
    var name = (node['name'] as String).trim();
    if (name.isEmpty) name = '${node['type']} ${node['server']}';
    var unique = name;
    var n = 2;
    while (usedNames.contains(unique)) {
      unique = '$name ${n++}';
    }
    usedNames.add(unique);
    node['name'] = unique;
    maps.add(node);
  }
  if (maps.isEmpty) {
    throw SubscriptionException(
      '订阅里没有可识别的节点链接（共跳过 $skipped 行），'
      '支持 ss/vmess/trojan/vless/hysteria2/tuic，已拒绝导入',
    );
  }
  final yaml = synthesizeClashYaml(maps);
  final parsed = parseClashYaml(yaml);
  return ImportedSubscription(
    rawYaml: yaml,
    nodes: parsed.nodes,
    groups: parsed.groups,
    format: format,
    mode: 'rule',
    skippedLines: skipped,
  );
}

/// Builds a minimal Clash profile from node maps: all nodes in one select
/// group, everything else matched to that group.
String synthesizeClashYaml(List<Map<String, Object?>> nodes) {
  final names = nodes.map((n) => n['name'] as String).toList();
  final root = <String, Object?>{
    'mode': 'rule',
    'mixed-port': 7890,
    'allow-lan': false,
    'log-level': 'info',
    'proxies': nodes,
    'proxy-groups': [
      {
        'name': '节点选择',
        'type': 'select',
        'proxies': [...names, 'DIRECT'],
      },
    ],
    'rules': ['MATCH,节点选择'],
  };
  return '${emitYaml(root)}\n';
}

/// Minimal YAML emitter for the maps/lists/scalars we synthesize. Strings
/// are emitted as JSON double-quoted scalars, which are valid YAML.
String emitYaml(Object? value, [int indent = 0]) {
  final pad = '  ' * indent;
  if (value is Map) {
    final lines = <String>[];
    value.forEach((k, v) {
      if (v == null) return;
      if (v is Map || (v is List && v.isNotEmpty && v.first is Map)) {
        lines.add('$pad$k:');
        lines.add(emitYaml(v, indent + 1));
      } else if (v is List) {
        lines.add('$pad$k:');
        for (final item in v) {
          lines.add('$pad  - ${_scalar(item)}');
        }
      } else {
        lines.add('$pad$k: ${_scalar(v)}');
      }
    });
    return lines.join('\n');
  }
  if (value is List) {
    final lines = <String>[];
    for (final item in value) {
      if (item is Map) {
        final body = emitYaml(item, indent + 1).split('\n');
        lines.add('$pad- ${body.first.trimLeft()}');
        lines.addAll(body.skip(1));
      } else {
        lines.add('$pad- ${_scalar(item)}');
      }
    }
    return lines.join('\n');
  }
  return '$pad${_scalar(value)}';
}

String _scalar(Object? v) {
  if (v is bool || v is num) return v.toString();
  return jsonEncode(v.toString());
}

// ---------------------------------------------------------------------------
// Node URI parsers. Each returns a Clash proxy map or null when unusable.
// ---------------------------------------------------------------------------

Map<String, Object?>? parseNodeUri(String line) {
  final lower = line.toLowerCase();
  if (lower.startsWith('ss://')) return _parseSs(line);
  if (lower.startsWith('vmess://')) return _parseVmess(line);
  if (lower.startsWith('trojan://')) return _parseTrojan(line);
  if (lower.startsWith('vless://')) return _parseVless(line);
  if (lower.startsWith('hysteria2://') || lower.startsWith('hy2://')) {
    return _parseHysteria2(line);
  }
  if (lower.startsWith('tuic://')) return _parseTuic(line);
  return null;
}

String _fragName(Uri uri, String fallback) {
  final f = uri.fragment;
  if (f.isEmpty) return fallback;
  try {
    return Uri.decodeComponent(f);
  } catch (_) {
    return f;
  }
}

bool _truthy(String? v) => v == '1' || v?.toLowerCase() == 'true';

List<String>? _alpn(Map<String, String> q) {
  final raw = q['alpn'];
  if (raw == null || raw.isEmpty) return null;
  return raw.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
}

/// ws/grpc/h2 transport options shared by vmess/vless/trojan.
void _applyTransport(Map<String, Object?> node, Map<String, String> q,
    {String? host, String? path}) {
  final type = (q['type'] ?? q['network'] ?? '').toLowerCase();
  final effectiveHost = host ?? q['host'] ?? '';
  final effectivePath = path ?? q['path'] ?? '';
  switch (type) {
    case 'ws':
      node['network'] = 'ws';
      node['ws-opts'] = {
        'path': effectivePath.isEmpty ? '/' : effectivePath,
        if (effectiveHost.isNotEmpty) 'headers': {'Host': effectiveHost},
      };
    case 'grpc':
      node['network'] = 'grpc';
      node['grpc-opts'] = {
        'grpc-service-name': q['serviceName'] ?? effectivePath,
      };
    case 'h2':
    case 'http':
      node['network'] = 'h2';
      node['h2-opts'] = {
        'path': effectivePath.isEmpty ? '/' : effectivePath,
        if (effectiveHost.isNotEmpty) 'host': [effectiveHost],
      };
    case '':
    case 'tcp':
    case 'raw':
      break;
    default:
      node['network'] = type;
  }
}

Map<String, Object?>? _parseSs(String line) {
  var rest = line.substring('ss://'.length);
  var name = '';
  final hash = rest.indexOf('#');
  if (hash >= 0) {
    name = Uri.decodeComponent(rest.substring(hash + 1));
    rest = rest.substring(0, hash);
  }
  var query = <String, String>{};
  final qMark = rest.indexOf('?');
  if (qMark >= 0) {
    query = Uri.splitQueryString(rest.substring(qMark + 1));
    rest = rest.substring(0, qMark);
  }

  String method, password, host;
  int port;
  if (rest.contains('@')) {
    // SIP002: base64(method:password)@host:port
    final at = rest.lastIndexOf('@');
    final userinfo = tryDecodeBase64Text(Uri.decodeComponent(rest.substring(0, at))) ??
        Uri.decodeComponent(rest.substring(0, at));
    final colon = userinfo.indexOf(':');
    if (colon <= 0) return null;
    method = userinfo.substring(0, colon);
    password = userinfo.substring(colon + 1);
    final hp = _splitHostPort(rest.substring(at + 1));
    if (hp == null) return null;
    (host, port) = hp;
  } else {
    // Legacy: base64(method:password@host:port)
    final decoded = tryDecodeBase64Text(rest);
    if (decoded == null) return null;
    final at = decoded.lastIndexOf('@');
    if (at <= 0) return null;
    final colon = decoded.indexOf(':');
    if (colon <= 0 || colon > at) return null;
    method = decoded.substring(0, colon);
    password = decoded.substring(colon + 1, at);
    final hp = _splitHostPort(decoded.substring(at + 1));
    if (hp == null) return null;
    (host, port) = hp;
  }
  if (host.isEmpty || port <= 0) return null;
  final node = <String, Object?>{
    'name': name.isEmpty ? 'SS $host' : name,
    'type': 'ss',
    'server': host,
    'port': port,
    'cipher': method,
    'password': password,
    'udp': true,
  };
  final plugin = query['plugin'] ?? '';
  if (plugin.contains('obfs')) {
    final opts = <String, Object?>{};
    for (final part in plugin.split(';').skip(1)) {
      final kv = part.split('=');
      if (kv.length == 2) opts[kv[0] == 'obfs' ? 'mode' : kv[0]] = kv[1];
    }
    node['plugin'] = 'obfs';
    if (opts.isNotEmpty) node['plugin-opts'] = opts;
  }
  return node;
}

(String, int)? _splitHostPort(String s) {
  s = s.trim();
  if (s.startsWith('[')) {
    final close = s.indexOf(']');
    if (close < 0 || close + 1 >= s.length || s[close + 1] != ':') return null;
    final port = int.tryParse(s.substring(close + 2));
    if (port == null) return null;
    return (s.substring(1, close), port);
  }
  final colon = s.lastIndexOf(':');
  if (colon <= 0) return null;
  final port = int.tryParse(s.substring(colon + 1));
  if (port == null) return null;
  return (s.substring(0, colon), port);
}

Map<String, Object?>? _parseVmess(String line) {
  final decoded = tryDecodeBase64Text(line.substring('vmess://'.length).trim());
  if (decoded == null) return null;
  Object? json;
  try {
    json = jsonDecode(decoded);
  } catch (_) {
    return null;
  }
  if (json is! Map) return null;
  final m = json.cast<String, dynamic>();
  final server = (m['add'] ?? '').toString();
  final port = int.tryParse((m['port'] ?? '').toString()) ?? 0;
  final uuid = (m['id'] ?? '').toString();
  if (server.isEmpty || port <= 0 || uuid.isEmpty) return null;
  final tls = (m['tls'] ?? '').toString().toLowerCase() == 'tls';
  final node = <String, Object?>{
    'name': (m['ps'] ?? '').toString().isEmpty ? 'VMess $server' : m['ps'].toString(),
    'type': 'vmess',
    'server': server,
    'port': port,
    'uuid': uuid,
    'alterId': int.tryParse((m['aid'] ?? '0').toString()) ?? 0,
    'cipher': (m['scy'] ?? '').toString().isEmpty ? 'auto' : m['scy'].toString(),
    'udp': true,
    'tls': tls,
  };
  final sni = (m['sni'] ?? '').toString();
  if (tls && sni.isNotEmpty) node['servername'] = sni;
  final alpn = (m['alpn'] ?? '').toString();
  if (alpn.isNotEmpty) node['alpn'] = alpn.split(',');
  final fp = (m['fp'] ?? '').toString();
  if (fp.isNotEmpty) node['client-fingerprint'] = fp;
  _applyTransport(
    node,
    {'type': (m['net'] ?? 'tcp').toString()},
    host: (m['host'] ?? '').toString(),
    path: (m['path'] ?? '').toString(),
  );
  return node;
}

Map<String, Object?>? _parseTrojan(String line) {
  final uri = Uri.tryParse(line);
  if (uri == null || uri.host.isEmpty || uri.port <= 0) return null;
  final password = Uri.decodeComponent(uri.userInfo);
  if (password.isEmpty) return null;
  final q = uri.queryParameters;
  final node = <String, Object?>{
    'name': _fragName(uri, 'Trojan ${uri.host}'),
    'type': 'trojan',
    'server': uri.host,
    'port': uri.port,
    'password': password,
    'udp': true,
  };
  final sni = q['sni'] ?? q['peer'] ?? '';
  if (sni.isNotEmpty) node['sni'] = sni;
  if (_truthy(q['allowInsecure']) || _truthy(q['insecure'])) {
    node['skip-cert-verify'] = true;
  }
  final alpn = _alpn(q);
  if (alpn != null) node['alpn'] = alpn;
  final fp = q['fp'] ?? '';
  if (fp.isNotEmpty) node['client-fingerprint'] = fp;
  _applyTransport(node, q);
  return node;
}

Map<String, Object?>? _parseVless(String line) {
  final uri = Uri.tryParse(line);
  if (uri == null || uri.host.isEmpty || uri.port <= 0) return null;
  final uuid = Uri.decodeComponent(uri.userInfo);
  if (uuid.isEmpty) return null;
  final q = uri.queryParameters;
  final security = (q['security'] ?? '').toLowerCase();
  final node = <String, Object?>{
    'name': _fragName(uri, 'VLESS ${uri.host}'),
    'type': 'vless',
    'server': uri.host,
    'port': uri.port,
    'uuid': uuid,
    'udp': true,
    'tls': security == 'tls' || security == 'reality',
  };
  final sni = q['sni'] ?? '';
  if (sni.isNotEmpty) node['servername'] = sni;
  if (_truthy(q['allowInsecure']) || _truthy(q['insecure'])) {
    node['skip-cert-verify'] = true;
  }
  final flow = q['flow'] ?? '';
  if (flow.isNotEmpty) node['flow'] = flow;
  final fp = q['fp'] ?? '';
  if (fp.isNotEmpty) node['client-fingerprint'] = fp;
  final alpn = _alpn(q);
  if (alpn != null) node['alpn'] = alpn;
  if (security == 'reality') {
    node['reality-opts'] = {
      'public-key': q['pbk'] ?? '',
      if ((q['sid'] ?? '').isNotEmpty) 'short-id': q['sid'],
    };
  }
  _applyTransport(node, q);
  return node;
}

Map<String, Object?>? _parseHysteria2(String line) {
  final normalized = line.toLowerCase().startsWith('hy2://')
      ? 'hysteria2://${line.substring('hy2://'.length)}'
      : line;
  final uri = Uri.tryParse(normalized);
  if (uri == null || uri.host.isEmpty || uri.port <= 0) return null;
  final password = Uri.decodeComponent(uri.userInfo);
  if (password.isEmpty) return null;
  final q = uri.queryParameters;
  final node = <String, Object?>{
    'name': _fragName(uri, 'Hysteria2 ${uri.host}'),
    'type': 'hysteria2',
    'server': uri.host,
    'port': uri.port,
    'password': password,
  };
  final sni = q['sni'] ?? '';
  if (sni.isNotEmpty) node['sni'] = sni;
  if (_truthy(q['insecure']) || _truthy(q['allowInsecure'])) {
    node['skip-cert-verify'] = true;
  }
  final obfs = q['obfs'] ?? '';
  if (obfs.isNotEmpty) {
    node['obfs'] = obfs;
    if ((q['obfs-password'] ?? '').isNotEmpty) {
      node['obfs-password'] = q['obfs-password'];
    }
  }
  if ((q['up'] ?? '').isNotEmpty) node['up'] = q['up'];
  if ((q['down'] ?? '').isNotEmpty) node['down'] = q['down'];
  final alpn = _alpn(q);
  if (alpn != null) node['alpn'] = alpn;
  return node;
}

Map<String, Object?>? _parseTuic(String line) {
  final uri = Uri.tryParse(line);
  if (uri == null || uri.host.isEmpty || uri.port <= 0) return null;
  final userInfo = Uri.decodeComponent(uri.userInfo);
  final colon = userInfo.indexOf(':');
  if (colon <= 0) return null;
  final q = uri.queryParameters;
  final node = <String, Object?>{
    'name': _fragName(uri, 'TUIC ${uri.host}'),
    'type': 'tuic',
    'server': uri.host,
    'port': uri.port,
    'uuid': userInfo.substring(0, colon),
    'password': userInfo.substring(colon + 1),
  };
  final sni = q['sni'] ?? '';
  if (sni.isNotEmpty) node['sni'] = sni;
  if (_truthy(q['allow_insecure']) || _truthy(q['insecure'])) {
    node['skip-cert-verify'] = true;
  }
  final cc = q['congestion_control'] ?? q['congestion-controller'] ?? '';
  if (cc.isNotEmpty) node['congestion-controller'] = cc;
  final relay = q['udp_relay_mode'] ?? q['udp-relay-mode'] ?? '';
  if (relay.isNotEmpty) node['udp-relay-mode'] = relay;
  final alpn = _alpn(q);
  if (alpn != null) node['alpn'] = alpn;
  return node;
}
