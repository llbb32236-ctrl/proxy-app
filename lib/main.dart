import 'package:flutter/material.dart';

import 'core_bridge.dart';
import 'pages.dart';
import 'store.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProxyApp());
}

class ProxyApp extends StatefulWidget {
  const ProxyApp({super.key});

  @override
  State<ProxyApp> createState() => _ProxyAppState();
}

class _ProxyAppState extends State<ProxyApp> {
  final AppStore _store = AppStore(MockCoreBridge());
  int _index = 0;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _store.init().then((_) {
      if (mounted) setState(() => _ready = true);
    }).catchError((Object e) {
      _store.log('error', '初始化失败：$e');
      if (mounted) setState(() => _ready = true);
    });
  }

  @override
  void dispose() {
    _store.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pages = [
      HomePage(store: _store, onGoNodes: () => setState(() => _index = 1)),
      NodesPage(store: _store),
      ProfilesPage(store: _store),
      ActivityPage(store: _store),
      SettingsPage(store: _store),
    ];
    return MaterialApp(
      title: 'proxy-app',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      home: Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: _store.connected ? Palette.accent : Palette.muted,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 10),
              const Text('PROXY-APP',
                  style: TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w800, letterSpacing: 1.6)),
              const SizedBox(width: 8),
              Text(
                _store.bridge.isRealCore ? 'CONCORD' : 'DEMO',
                style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 1.4,
                  color: _store.bridge.isRealCore ? Palette.accent : Palette.warn,
                ),
              ),
            ],
          ),
        ),
        body: !_ready
            ? const Center(child: CircularProgressIndicator(color: Palette.accent))
            : ListenableBuilder(
                listenable: _store,
                builder: (_, _) => IndexedStack(index: _index, children: pages),
              ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: _index,
          onDestinationSelected: (i) => setState(() => _index = i),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.home_outlined), label: '主页'),
            NavigationDestination(icon: Icon(Icons.hub_outlined), label: '节点'),
            NavigationDestination(icon: Icon(Icons.rss_feed_outlined), label: '订阅'),
            NavigationDestination(icon: Icon(Icons.list_alt_outlined), label: '连接'),
            NavigationDestination(icon: Icon(Icons.settings_outlined), label: '设置'),
          ],
        ),
      ),
    );
  }
}
