import 'package:flutter_test/flutter_test.dart';
import 'package:proxy_app/yaml_parse.dart';

void main() {
  test('parses block proxies and groups', () {
    const yaml = '''
mode: rule
mixed-port: 7890
proxies:
  - name: "HK 01"
    type: ss
    server: hk.example.com
    port: 8388
  - {name: JP 01, type: vmess, server: jp.example.com, port: 443}
proxy-groups:
  - name: 节点选择
    type: select
    proxies:
      - "HK 01"
      - JP 01
  - name: 自动
    type: url-test
    proxies: [HK 01, JP 01]
rules:
  - MATCH,节点选择
''';
    final p = parseClashYaml(yaml);
    expect(p.mode, 'rule');
    expect(p.nodes.length, 2);
    expect(p.nodes[0].name, 'HK 01');
    expect(p.nodes[0].port, 8388);
    expect(p.nodes[1].server, 'jp.example.com');
    expect(p.groups.length, 2);
    expect(p.groups[0].members, ['HK 01', 'JP 01']);
    expect(p.groups[1].members, ['HK 01', 'JP 01']);
  });
}
