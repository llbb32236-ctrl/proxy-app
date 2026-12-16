/// Data models for proxy-app. Original code, no third-party UI/state packages.

enum ProxyMode { rule, global, direct }

extension ProxyModeLabel on ProxyMode {
  String get label => switch (this) {
        ProxyMode.rule => '规则',
        ProxyMode.global => '全局',
        ProxyMode.direct => '直连',
      };
  String get clashValue => switch (this) {
        ProxyMode.rule => 'rule',
        ProxyMode.global => 'global',
        ProxyMode.direct => 'direct',
      };
}

class ProxyNode {
  ProxyNode({
    required this.name,
    this.type = '',
    this.server = '',
    this.port = 0,
    this.delayMs,
  });

  final String name;
  final String type;
  final String server;
  final int port;
  int? delayMs;

  String get endpoint => server.isEmpty ? type : '$server${port > 0 ? ':$port' : ''}';
}

class ProxyGroup {
  ProxyGroup({required this.name, this.type = 'select', required this.members, this.selected});

  final String name;
  final String type;
  final List<String> members;
  String? selected;
}

class Profile {
  Profile({
    required this.name,
    this.url = '',
    this.rawYaml = '',
    this.updatedAt,
    List<ProxyNode>? nodes,
    List<ProxyGroup>? groups,
  })  : nodes = nodes ?? [],
        groups = groups ?? [];

  String name;
  String url;
  String rawYaml;
  DateTime? updatedAt;
  List<ProxyNode> nodes;
  List<ProxyGroup> groups;

  ProxyNode? nodeByName(String name) {
    for (final n in nodes) {
      if (n.name == name) return n;
    }
    return null;
  }
}

class ConnItem {
  ConnItem(this.host, this.rule, this.chain, this.up, this.down, this.startedAt,
      {this.id = 0});
  final int id;
  final String host;
  final String rule;
  final String chain;
  int up;
  int down;
  final DateTime startedAt;
}

class LogItem {
  LogItem(this.time, this.level, this.message);
  final DateTime time;
  final String level; // info / warn / error
  final String message;
}

String fmtBytes(num bytes) {
  if (bytes < 1024) return '${bytes.toStringAsFixed(0)} B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String fmtRate(num bytesPerSec) => '${fmtBytes(bytesPerSec)}/s';

String fmtTime(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
