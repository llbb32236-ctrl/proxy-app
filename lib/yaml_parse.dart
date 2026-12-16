import 'models.dart';

/// Minimal Clash-profile YAML subset parser (original implementation).
///
/// Covers what the UI needs: top-level `mode`, the `proxies:` list
/// (name/type/server/port per item, block style and flow style) and the
/// `proxy-groups:` list (name/type/proxies, block or inline list).
/// It is intentionally not a full YAML parser; the raw profile text is kept
/// verbatim and handed to the core unchanged when a real core is present.
class ParsedProfile {
  ParsedProfile(this.nodes, this.groups, this.mode);
  final List<ProxyNode> nodes;
  final List<ProxyGroup> groups;
  final String? mode;
}

String _unquote(String v) {
  v = v.trim();
  if (v.length >= 2 &&
      ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'")))) {
    return v.substring(1, v.length - 1);
  }
  return v;
}

Map<String, String> _flowMap(String s) {
  final out = <String, String>{};
  final inner = s.trim().replaceFirst(RegExp(r'^\{'), '').replaceFirst(RegExp(r'\}$'), '');
  for (final part in inner.split(RegExp(r',\s*(?=[A-Za-z0-9_-]+\s*:)'))) {
    final i = part.indexOf(':');
    if (i > 0) out[part.substring(0, i).trim()] = _unquote(part.substring(i + 1));
  }
  return out;
}

List<String> _flowList(String s) {
  final inner = s.trim().replaceFirst(RegExp(r'^\['), '').replaceFirst(RegExp(r'\]$'), '');
  if (inner.trim().isEmpty) return [];
  return inner.split(',').map(_unquote).where((e) => e.isNotEmpty).toList();
}

ParsedProfile parseClashYaml(String text) {
  final nodes = <ProxyNode>[];
  final groups = <ProxyGroup>[];
  String? mode;

  String section = '';
  Map<String, String>? curNode;
  Map<String, String>? curGroup;
  List<String>? curMembers;
  var inMembers = false;

  void flushNode() {
    if (curNode != null && (curNode!['name'] ?? '').isNotEmpty) {
      nodes.add(ProxyNode(
        name: curNode!['name']!,
        type: curNode!['type'] ?? '',
        server: curNode!['server'] ?? '',
        port: int.tryParse(curNode!['port'] ?? '') ?? 0,
      ));
    }
    curNode = null;
  }

  void flushGroup() {
    if (curGroup != null && (curGroup!['name'] ?? '').isNotEmpty) {
      groups.add(ProxyGroup(
        name: curGroup!['name']!,
        type: curGroup!['type'] ?? 'select',
        members: curMembers ?? [],
      ));
    }
    curGroup = null;
    curMembers = null;
    inMembers = false;
  }

  for (final rawLine in text.split('\n')) {
    final line = rawLine.replaceAll('\t', '  ');
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
    final indent = line.length - line.trimLeft().length;

    if (indent == 0 && !trimmed.startsWith('-')) {
      flushNode();
      flushGroup();
      final i = trimmed.indexOf(':');
      if (i > 0) {
        final key = trimmed.substring(0, i).trim();
        final value = trimmed.substring(i + 1).trim();
        section = key;
        if (key == 'mode') mode = _unquote(value);
      }
      continue;
    }

    if (section == 'proxies') {
      if (trimmed.startsWith('-')) {
        flushNode();
        curNode = {};
        final rest = trimmed.substring(1).trim();
        if (rest.startsWith('{')) {
          curNode = _flowMap(rest);
          flushNode();
        } else if (rest.contains(':')) {
          final i = rest.indexOf(':');
          curNode![rest.substring(0, i).trim()] = _unquote(rest.substring(i + 1));
        }
      } else if (curNode != null && trimmed.contains(':')) {
        final i = trimmed.indexOf(':');
        final key = trimmed.substring(0, i).trim();
        if (const {'name', 'type', 'server', 'port'}.contains(key)) {
          curNode![key] = _unquote(trimmed.substring(i + 1));
        }
      }
    } else if (section == 'proxy-groups') {
      if (trimmed.startsWith('-') && indent <= 2) {
        flushGroup();
        curGroup = {};
        curMembers = [];
        final rest = trimmed.substring(1).trim();
        if (rest.contains(':')) {
          final i = rest.indexOf(':');
          curGroup![rest.substring(0, i).trim()] = _unquote(rest.substring(i + 1));
        }
        inMembers = false;
      } else if (curGroup != null) {
        if (trimmed.startsWith('-')) {
          if (inMembers) curMembers!.add(_unquote(trimmed.substring(1)));
        } else if (trimmed.contains(':')) {
          final i = trimmed.indexOf(':');
          final key = trimmed.substring(0, i).trim();
          final value = trimmed.substring(i + 1).trim();
          if (key == 'proxies') {
            if (value.startsWith('[')) {
              curMembers = _flowList(value);
              inMembers = false;
            } else {
              inMembers = true;
            }
          } else {
            inMembers = false;
            if (const {'name', 'type'}.contains(key)) curGroup![key] = _unquote(value);
          }
        }
      }
    }
  }
  flushNode();
  flushGroup();
  return ParsedProfile(nodes, groups, mode);
}
