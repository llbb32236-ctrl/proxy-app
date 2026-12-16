import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:proxy_app/subscription.dart';
import 'package:proxy_app/yaml_parse.dart';

String b64(String s) => base64Encode(utf8.encode(s));

void main() {
  final ssUser = b64('aes-256-gcm:ss-password');
  final vmessJson = jsonEncode({
    'v': '2',
    'ps': 'VM 节点',
    'add': 'vm.example.com',
    'port': '443',
    'id': '11111111-2222-3333-4444-555555555555',
    'aid': '0',
    'scy': 'auto',
    'net': 'ws',
    'type': 'none',
    'host': 'cdn.example.com',
    'path': '/ws-path',
    'tls': 'tls',
    'sni': 'sni.example.com',
  });
  final uriLines = [
    'ss://$ssUser@ss.example.com:8388#SS%20%E8%8A%82%E7%82%B9',
    'vmess://${b64(vmessJson)}',
    'trojan://trojan-pass@tj.example.com:443?sni=tj.example.com&type=ws&path=%2Ftj&host=cdn.example.com#Trojan%20节点',
    'vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@vl.example.com:443?encryption=none&security=reality&sni=www.example.com&pbk=PUBKEY&sid=ab12&fp=chrome&type=tcp&flow=xtls-rprx-vision#VLESS%20节点',
    'hysteria2://hy-pass@hy.example.com:8443?sni=hy.example.com&insecure=1&obfs=salamander&obfs-password=obfs-pass#HY2%20节点',
    'tuic://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee:tuic-pass@tuic.example.com:443?congestion_control=bbr&sni=tuic.example.com&alpn=h3#TUIC%20节点',
  ];

  test('base64 generic subscription converts all node types', () {
    final sub = parseSubscription(b64(uriLines.join('\n')));
    expect(sub.nodes.length, 6);
    expect(sub.nodes.map((n) => n.type),
        ['ss', 'vmess', 'trojan', 'vless', 'hysteria2', 'tuic']);
    expect(sub.nodes[0].name, 'SS 节点');
    expect(sub.nodes[0].server, 'ss.example.com');
    expect(sub.nodes[0].port, 8388);
    expect(sub.groups.single.name, '节点选择');
    expect(sub.groups.single.members.length, 7); // 6 nodes + DIRECT
    // Synthesized YAML carries the mapped fields and re-parses cleanly.
    expect(sub.rawYaml, contains('cipher: "aes-256-gcm"'));
    expect(sub.rawYaml, contains('password: "ss-password"'));
    expect(sub.rawYaml, contains('uuid: "11111111-2222-3333-4444-555555555555"'));
    expect(sub.rawYaml, contains('ws-opts:'));
    expect(sub.rawYaml, contains('path: "/ws-path"'));
    expect(sub.rawYaml, contains('Host: "cdn.example.com"'));
    expect(sub.rawYaml, contains('servername: "sni.example.com"'));
    expect(sub.rawYaml, contains('reality-opts:'));
    expect(sub.rawYaml, contains('public-key: "PUBKEY"'));
    expect(sub.rawYaml, contains('flow: "xtls-rprx-vision"'));
    expect(sub.rawYaml, contains('obfs-password: "obfs-pass"'));
    expect(sub.rawYaml, contains('skip-cert-verify: true'));
    expect(sub.rawYaml, contains('congestion-controller: "bbr"'));
    expect(sub.rawYaml, contains('MATCH,节点选择'));
    final reparsed = parseClashYaml(sub.rawYaml);
    expect(reparsed.nodes.length, 6);
    expect(reparsed.groups.single.members, sub.groups.single.members);
  });

  test('base64 tolerates urlsafe alphabet, newlines and missing padding', () {
    var encoded = b64(uriLines.join('\n'))
        .replaceAll('+', '-')
        .replaceAll('/', '_')
        .replaceAll('=', '');
    encoded = '${encoded.substring(0, 40)}\n${encoded.substring(40)}';
    final sub = parseSubscription(encoded);
    expect(sub.nodes.length, 6);
  });

  test('plain URI list paste import works, bad lines skipped', () {
    final sub = parseSubscription('${uriLines.first}\nnot-a-node\n');
    expect(sub.nodes.length, 1);
    expect(sub.skippedLines, 1);
  });

  test('legacy ss URI (whole authority base64) parses', () {
    final sub = parseSubscription(
        'ss://${b64('chacha20-ietf-poly1305:pw@legacy.example.com:1080')}#Legacy');
    expect(sub.nodes.single.server, 'legacy.example.com');
    expect(sub.nodes.single.port, 1080);
    expect(sub.rawYaml, contains('cipher: "chacha20-ietf-poly1305"'));
  });

  test('clash YAML import keeps original text', () {
    const yaml = '''
mode: rule
proxies:
  - {name: HK 01, type: ss, server: hk.example.com, port: 8388, cipher: aes-128-gcm, password: pw}
proxy-groups:
  - name: 节点选择
    type: select
    proxies: [HK 01, DIRECT]
rules:
  - MATCH,节点选择
''';
    final sub = parseSubscription(yaml);
    expect(sub.format, 'Clash YAML');
    expect(sub.rawYaml, yaml.trim());
    expect(sub.nodes.single.name, 'HK 01');
  });

  test('BOM-prefixed clash YAML parses', () {
    const yaml = '\uFEFFproxies:\n'
        '  - {name: A, type: trojan, server: a.example.com, port: 443, password: pw}\n';
    final sub = parseSubscription(yaml);
    expect(sub.nodes.single.name, 'A');
    expect(sub.rawYaml.startsWith('\uFEFF'), isFalse);
  });

  test('proxy-providers only subscription is rejected with clear message', () {
    const yaml = '''
mode: rule
proxy-providers:
  airport:
    type: http
    url: "https://example.com/provider"
    interval: 3600
proxy-groups:
  - name: 节点选择
    type: select
    use: [airport]
rules:
  - MATCH,节点选择
''';
    expect(
      () => parseSubscription(yaml),
      throwsA(isA<SubscriptionException>()
          .having((e) => e.message, 'message', contains('proxy-providers'))),
    );
  });

  test('zero-node and unrecognized content are rejected', () {
    expect(() => parseSubscription('proxies: []\n'),
        throwsA(isA<SubscriptionException>()));
    expect(() => parseSubscription('<html>login page</html>'),
        throwsA(isA<SubscriptionException>()));
    expect(() => parseSubscription('   '),
        throwsA(isA<SubscriptionException>()));
    expect(() => parseSubscription(b64('hello world, no nodes here')),
        throwsA(isA<SubscriptionException>()));
  });

  test('duplicate node names are de-duplicated', () {
    final line = uriLines.first;
    final sub = parseSubscription('$line\n$line');
    expect(sub.nodes.map((n) => n.name), ['SS 节点', 'SS 节点 2']);
    expect(sub.groups.single.members.toSet().length, 3);
  });
}
