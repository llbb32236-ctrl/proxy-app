import 'package:yaml/yaml.dart';

import 'models.dart';

/// Clash-profile YAML parsing for what the UI needs: top-level `mode`, the
/// `proxies:` list (name/type/server/port per item) and the `proxy-groups:`
/// list (name/type/proxies). Uses the real `yaml` package so airport
/// variants (flow style, anchors, quoted scalars, BOM) parse correctly.
/// The raw profile text is kept verbatim and handed to the core unchanged
/// when a real core is present.
class ParsedProfile {
  ParsedProfile(this.nodes, this.groups, this.mode, {this.hasProxyProviders = false});
  final List<ProxyNode> nodes;
  final List<ProxyGroup> groups;
  final String? mode;

  /// True when the profile defines `proxy-providers:` (nodes live in remote
  /// provider files, not inline). We do not fetch providers yet.
  final bool hasProxyProviders;
}

/// Strips a leading UTF-8 BOM, which some panels prepend and YAML parsers
/// (and the core) may reject.
String stripBom(String text) =>
    text.startsWith('\uFEFF') ? text.substring(1) : text;

String _str(Object? v) => v == null ? '' : v.toString();

int _int(Object? v) {
  if (v is num) return v.toInt();
  return int.tryParse(_str(v).trim()) ?? 0;
}

/// Parses Clash YAML. Throws [FormatException] with a readable message when
/// the text is not valid YAML or not a mapping at the top level.
ParsedProfile parseClashYaml(String text) {
  Object? doc;
  try {
    doc = loadYaml(stripBom(text));
  } on YamlException catch (e) {
    throw FormatException('YAML 格式错误：${e.message}');
  }
  if (doc == null) return ParsedProfile([], [], null);
  if (doc is! Map) {
    throw const FormatException('YAML 顶层不是配置映射（缺少 proxies 等字段）');
  }
  final root = doc;

  final nodes = <ProxyNode>[];
  final proxies = root['proxies'];
  if (proxies is List) {
    for (final item in proxies) {
      if (item is! Map) continue;
      final name = _str(item['name']).trim();
      if (name.isEmpty) continue;
      nodes.add(ProxyNode(
        name: name,
        type: _str(item['type']),
        server: _str(item['server']),
        port: _int(item['port']),
      ));
    }
  }

  final groups = <ProxyGroup>[];
  final rawGroups = root['proxy-groups'];
  if (rawGroups is List) {
    for (final item in rawGroups) {
      if (item is! Map) continue;
      final name = _str(item['name']).trim();
      if (name.isEmpty) continue;
      final members = <String>[];
      final rawMembers = item['proxies'];
      if (rawMembers is List) {
        for (final m in rawMembers) {
          final s = _str(m).trim();
          if (s.isNotEmpty) members.add(s);
        }
      }
      groups.add(ProxyGroup(
        name: name,
        type: _str(item['type']).isEmpty ? 'select' : _str(item['type']),
        members: members,
      ));
    }
  }

  final modeRaw = _str(root['mode']).trim();
  final providers = root['proxy-providers'];
  return ParsedProfile(
    nodes,
    groups,
    modeRaw.isEmpty ? null : modeRaw,
    hasProxyProviders: providers is Map && providers.isNotEmpty,
  );
}
