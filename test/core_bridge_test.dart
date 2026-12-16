import 'package:flutter_test/flutter_test.dart';
import 'package:proxy_app/core_bridge.dart';
import 'package:proxy_app/models.dart';
import 'package:proxy_app/store.dart';

void main() {
  group('RPC payload helpers (concord schema/api.json)', () {
    test('delay.test result reads value, not delay/ms', () {
      expect(parseDelayValue({'name': 'a', 'url': 'u', 'value': 123}), 123);
      expect(parseDelayValue({'name': 'a', 'url': 'u', 'value': -1}), -1);
      expect(parseDelayValue({'name': 'a', 'url': 'u', 'value': -2}), -2);
      expect(parseDelayValue({'delay': 5}), isNull);
    });

    test('traffic snapshot/event parsing', () {
      final s = trafficFromJson(
          {'up': 10, 'down': 20, 'totalUp': 100, 'totalDown': 200})!;
      expect(s.upRate, 10);
      expect(s.totalDown, 200);
      expect(trafficFromJson({'foo': 1}), isNull);
    });

    test('event data is an array of events', () {
      final events = eventDataList({
        'sub': 1,
        'seq': 2,
        'data': [
          {'up': 5, 'down': 6, 'totalUp': 7, 'totalDown': 8},
        ],
      });
      expect(events, hasLength(1));
      expect(trafficFromJson(events.single)!.upRate, 5);
      expect(eventDataList({'sub': 1}), isEmpty);
    });

    test('connection info parsing', () {
      final c = connectionFromJson({
        'id': 42,
        'host': 'example.com',
        'destinationPort': 443,
        'rule': 'DOMAIN-SUFFIX',
        'chains': ['节点A', '组'],
        'start': 1700000000000,
      })!;
      expect(c.id, 42);
      expect(c.host, 'example.com:443');
      expect(c.chain, '节点A → 组');
    });

    test('rpc request envelope + error description', () {
      final r = rpcRequest(7, 'config.patch', {'mode': 'global'});
      expect(r['jsonrpc'], '2.0');
      expect(r['id'], 7);
      expect(r['method'], 'config.patch');
      expect(
          describeRpcError({
            'code': -32000,
            'message': 'bad config',
            'data': {'kind': 'invalid', 'message': 'unknown proxy'}
          }),
          contains('unknown proxy'));
    });
  });

  group('AppStore with mock core (button state machine)', () {
    AppStore storeWithProfile() {
      final store = AppStore(MockCoreBridge());
      final node = ProxyNode(name: '节点A', type: 'ss');
      store.profiles.add(Profile(
        name: '测试配置',
        rawYaml: 'proxies: []',
        nodes: [node],
        groups: [
          ProxyGroup(name: '节点选择', members: ['节点A'], selected: '节点A')
        ],
      ));
      return store;
    }

    test('mode switch persists in state and reports success', () async {
      final store = storeWithProfile();
      expect(await store.setMode(ProxyMode.global), isNull);
      expect(store.mode, ProxyMode.global);
      expect(await store.setMode(ProxyMode.direct), isNull);
      expect(store.mode, ProxyMode.direct);
    });

    test('node select + delay test work before connecting', () async {
      final store = storeWithProfile();
      final group = store.activeProfile!.groups.first;
      expect(await store.selectNode(group, '节点A'), isNull);
      expect(group.selected, '节点A');
      final node = store.activeProfile!.nodes.first;
      expect(await store.testDelay(node), isNull);
      expect(node.delayMs, isNotNull);
      expect(node.delayMs!, greaterThanOrEqualTo(0));
      final summary = await store.testAllDelays();
      expect(summary, contains('测速完成'));
      expect(store.testingAll, isFalse);
    });

    test('connect blocked without profile returns readable error', () async {
      final store = AppStore(MockCoreBridge());
      final err = await store.toggleConnection();
      expect(err, isNotNull);
      expect(store.connected, isFalse);
      expect(store.connecting, isFalse);
    });
  });
}
