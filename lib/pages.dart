import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core_bridge.dart';
import 'models.dart';
import 'store.dart';
import 'theme.dart';


/// Visible feedback for every button: failures get a dialog that stays
/// until dismissed (and are in the log page), successes a SnackBar.
Future<void> showErrorDialog(BuildContext context, String title, String message) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: Palette.panelRaised,
      title: Text(title),
      content: Text('$message\n\n详情见「连接」页的日志。',
          style: const TextStyle(height: 1.5)),
      actions: [
        FilledButton(
            onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
      ],
    ),
  );
}

void showSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

// ---------------------------------------------------------------- home page

class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.store, this.onGoNodes});
  final AppStore store;
  final VoidCallback? onGoNodes;

  @override
  Widget build(BuildContext context) {
    final connected = store.connected;
    final t = store.traffic;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        if (!store.bridge.isRealCore)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Palette.warn.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Palette.warn.withValues(alpha: 0.5)),
            ),
            child: const Row(
              children: [
                Icon(Icons.science_outlined, size: 18, color: Palette.warn),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '演示模式：未集成 Concord 内核，不转发流量。VPN 授权流程可正常走通。',
                    style: TextStyle(fontSize: 12, color: Palette.warn),
                  ),
                ),
              ],
            ),
          ),
        if (store.bridge.isRealCore && !store.canConnect && !connected) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: Palette.danger.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Palette.danger.withValues(alpha: 0.5)),
            ),
            child: Row(
              children: [
                const Icon(Icons.cloud_off_outlined, size: 18, color: Palette.danger),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${store.connectBlockReason}。支持 Clash 订阅与通用（base64）订阅链接。',
                    style: const TextStyle(fontSize: 12, color: Palette.danger),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 28),
        Center(
          child: GestureDetector(
            onTap: store.connecting
                ? null
                : () async {
                    if (!connected && !store.canConnect) {
                      await showErrorDialog(context, '还不能连接',
                          '${store.connectBlockReason}。在「订阅」页粘贴订阅链接导入后，再回来点开关。');
                      return;
                    }
                    final err = await store.toggleConnection();
                    if (!context.mounted) return;
                    if (err != null) {
                      await showErrorDialog(
                          context, connected ? '断开失败' : '连接失败', err);
                    } else {
                      showSnack(context,
                          store.connected ? '已连接' : '已断开');
                    }
                  },
            child: Container(
              width: 168,
              height: 168,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: connected ? Palette.accentDim : Palette.panel,
                border: Border.all(
                  color: connected ? Palette.accent : Palette.border,
                  width: 2,
                ),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.power_settings_new,
                    size: 52,
                    color: connected ? Palette.accent : Palette.muted,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    store.connecting
                        ? '处理中…'
                        : (connected
                            ? '已连接'
                            : (store.canConnect ? '未连接' : '未导入订阅')),
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: connected ? Palette.accent : Palette.muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        Center(
          child: InkWell(
            onTap: onGoNodes,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    store.currentNodeName,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 4),
                  const Icon(Icons.chevron_right,
                      size: 18, color: Palette.muted),
                ],
              ),
            ),
          ),
        ),
        Center(
          child: Text(
            '${store.activeProfile?.name ?? '无配置'} · ${store.mode.label}模式',
            style: const TextStyle(fontSize: 12, color: Palette.muted),
          ),
        ),
        const SectionLabel('Traffic 流量'),
        Row(
          children: [
            Expanded(child: _RateCard(label: '↓ 下载', rate: t.downRate, total: t.totalDown)),
            const SizedBox(width: 10),
            Expanded(child: _RateCard(label: '↑ 上传', rate: t.upRate, total: t.totalUp)),
          ],
        ),
        const SectionLabel('Mode 模式'),
        _ModeSelector(store: store),
      ],
    );
  }
}

class _RateCard extends StatelessWidget {
  const _RateCard({required this.label, required this.rate, required this.total});
  final String label;
  final int rate;
  final int total;

  @override
  Widget build(BuildContext context) {
    return Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontSize: 12, color: Palette.muted)),
          const SizedBox(height: 6),
          Text(fmtRate(rate),
              style: monoStyle.copyWith(fontSize: 19, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text('累计 ${fmtBytes(total)}',
              style: const TextStyle(fontSize: 11, color: Palette.muted)),
        ],
      ),
    );
  }
}

class _ModeSelector extends StatelessWidget {
  const _ModeSelector({required this.store});
  final AppStore store;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: Palette.panel,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Palette.border),
      ),
      child: Row(
        children: ProxyMode.values.map((m) {
          final selected = store.mode == m;
          return Expanded(
            child: InkWell(
              borderRadius: BorderRadius.circular(9),
              onTap: () async {
                final err = await store.setMode(m);
                if (!context.mounted) return;
                if (err != null) {
                  await showErrorDialog(context, '模式切换失败', err);
                } else {
                  showSnack(context,
                      '已切换为${m.label}模式${store.connected ? '' : '（连接后生效）'}');
                }
              },
              child: Container(
                padding: const EdgeInsets.symmetric(vertical: 10),
                decoration: BoxDecoration(
                  color: selected ? Palette.accentDim : Colors.transparent,
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Text(
                  m.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: selected ? Palette.accent : Palette.muted,
                  ),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}

// --------------------------------------------------------------- nodes page

class NodesPage extends StatefulWidget {
  const NodesPage({super.key, required this.store});
  final AppStore store;

  @override
  State<NodesPage> createState() => _NodesPageState();
}

class _NodesPageState extends State<NodesPage> {
  String _query = '';

  Color _delayColor(int? ms) {
    if (ms == null) return Palette.muted;
    if (ms < 0) return Palette.danger;
    if (ms < 150) return Palette.accent;
    if (ms < 350) return Palette.warn;
    return Palette.danger;
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final profile = store.activeProfile;
    if (profile == null) {
      return const Center(child: Text('暂无配置，请先到「订阅」页导入'));
    }
    final groups = profile.groups.isEmpty
        ? [ProxyGroup(name: '全部节点', members: profile.nodes.map((n) => n.name).toList())]
        : profile.groups;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                decoration: const InputDecoration(
                  hintText: '搜索节点',
                  prefixIcon: Icon(Icons.search, size: 19),
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _query = v.trim()),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton.icon(
              onPressed: store.testingAll
                  ? null
                  : () async {
                      final summary = await store.testAllDelays();
                      if (context.mounted) showSnack(context, summary);
                    },
              icon: const Icon(Icons.speed, size: 17),
              label: Text(store.testingAll ? '测速中…' : '测速'),
            ),
          ],
        ),
        for (final group in groups) ...[
          SectionLabel('${group.name} · ${group.type}'),
          Panel(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                for (final member in group.members.where(
                    (m) => _query.isEmpty || m.toLowerCase().contains(_query.toLowerCase())))
                  _nodeRow(store, profile, group, member),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _nodeRow(AppStore store, Profile profile, ProxyGroup group, String member) {
    final node = profile.nodeByName(member);
    final selected = group.selected == member;
    return InkWell(
      onTap: () async {
        final err = await store.selectNode(group, member);
        if (!context.mounted) return;
        if (err != null) {
          await showErrorDialog(context, '切换节点失败', err);
        } else {
          showSnack(context, '${group.name} → $member');
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 19,
              color: selected ? Palette.accent : Palette.muted,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(member,
                      style: TextStyle(
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
                        color: selected ? Palette.accent : Palette.text,
                      )),
                  if (node != null && node.endpoint.isNotEmpty)
                    Text('${node.type} · ${node.endpoint}',
                        style: const TextStyle(fontSize: 11, color: Palette.muted)),
                ],
              ),
            ),
            if (node != null)
              InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: () async {
                  final err = await store.testDelay(node);
                  if (!context.mounted) return;
                  if (err != null) {
                    await showErrorDialog(context, '测速失败', err);
                  }
                },
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Text(
                    store.testingNodes.contains(node.name)
                        ? '测试中…'
                        : node.delayMs == null
                            ? '测速'
                            : node.delayMs == -1
                                ? '超时'
                                : node.delayMs! < 0
                                    ? '失败'
                                    : '${node.delayMs} ms',
                    style: monoStyle.copyWith(
                        fontSize: 12, color: _delayColor(node.delayMs)),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ profiles page

class ProfilesPage extends StatefulWidget {
  const ProfilesPage({super.key, required this.store});
  final AppStore store;

  @override
  State<ProfilesPage> createState() => _ProfilesPageState();
}

class _ProfilesPageState extends State<ProfilesPage> {
  final _urlCtrl = TextEditingController();
  bool _busy = false;

  Future<void> _run(Future<String?> Function() action) async {
    setState(() => _busy = true);
    final err = await action();
    if (!mounted) return;
    setState(() => _busy = false);
    if (err == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('完成')),
      );
    } else {
      // Failures stay on screen until dismissed (and are in the log page);
      // a transient SnackBar is too easy to miss.
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: Palette.panelRaised,
          title: const Text('导入失败'),
          content: Text(err, style: const TextStyle(height: 1.5)),
          actions: [
            FilledButton(
                onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
          ],
        ),
      );
    }
  }

  Future<void> _pasteImport() async {
    final nameCtrl = TextEditingController(text: '本地配置');
    final yamlCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Palette.panelRaised,
        title: const Text('粘贴订阅内容导入'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(controller: nameCtrl, decoration: const InputDecoration(labelText: '名称')),
              const SizedBox(height: 10),
              TextField(
                controller: yamlCtrl,
                maxLines: 8,
                decoration: const InputDecoration(hintText: 'Clash YAML / base64 通用订阅 / 节点链接（ss:// vmess:// …）'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('导入')),
        ],
      ),
    );
    if (ok == true) {
      await _run(() => widget.store.importSubscription(nameCtrl.text.trim(), yamlCtrl.text));
    }
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        const SectionLabel('Import 导入订阅'),
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _urlCtrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  hintText: '订阅链接 https://…',
                  prefixIcon: Icon(Icons.link, size: 19),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 10),
              FilledButton(
                onPressed: _busy ? null : () => _run(() => store.importFromUrl(_urlCtrl.text)),
                child: Text(_busy ? '处理中…' : '从链接导入'),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy
                          ? null
                          : () => _run(() async {
                                final text = await NativeBridge.pickTextFile();
                                if (text == null) return '未选择文件';
                                return store.importSubscription('本地文件配置', text);
                              }),
                      icon: const Icon(Icons.folder_open_outlined, size: 17),
                      label: const Text('本地文件'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : _pasteImport,
                      icon: const Icon(Icons.content_paste, size: 17),
                      label: const Text('粘贴导入'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SectionLabel('Profiles 配置列表'),
        if (store.profiles.isEmpty)
          const Panel(
            child: Text('暂无配置。导入订阅后节点会显示在这里。',
                style: TextStyle(fontSize: 12, color: Palette.muted)),
          ),
        for (var i = 0; i < store.profiles.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Panel(
              child: Row(
                children: [
                  Icon(
                    i == store.activeProfileIndex
                        ? Icons.check_circle
                        : Icons.circle_outlined,
                    color: i == store.activeProfileIndex ? Palette.accent : Palette.muted,
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(store.profiles[i].name,
                            style: const TextStyle(fontWeight: FontWeight.w600)),
                        Text(
                          '${store.profiles[i].nodes.length} 节点 · ${store.profiles[i].groups.length} 组'
                          '${store.profiles[i].updatedAt != null ? ' · 更新于 ${fmtTime(store.profiles[i].updatedAt!)}' : ''}',
                          style: const TextStyle(fontSize: 11, color: Palette.muted),
                        ),
                      ],
                    ),
                  ),
                  if (store.profiles[i].url.isNotEmpty)
                    IconButton(
                      tooltip: '更新订阅',
                      icon: const Icon(Icons.refresh, size: 19),
                      onPressed: _busy ? null : () => _run(() => store.updateProfile(store.profiles[i])),
                    ),
                  IconButton(
                    tooltip: '设为当前',
                    icon: const Icon(Icons.play_arrow_outlined, size: 19),
                    onPressed: () async {
                      await store.setActiveProfile(i);
                      if (context.mounted) {
                        showSnack(context,
                            '当前配置：${store.profiles[i].name}');
                      }
                    },
                  ),
                  IconButton(
                    tooltip: '删除',
                    icon: const Icon(Icons.delete_outline, size: 19, color: Palette.danger),
                    onPressed: () async {
                      final profile = store.profiles[i];
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          backgroundColor: Palette.panelRaised,
                          title: const Text('删除配置'),
                          content: Text(
                              '确定删除「${profile.name}」吗？${store.connected && identical(profile, store.activeProfile) ? '当前正在使用它，会先断开连接。' : ''}'),
                          actions: [
                            TextButton(
                                onPressed: () => Navigator.pop(ctx, false),
                                child: const Text('取消')),
                            FilledButton(
                                onPressed: () => Navigator.pop(ctx, true),
                                child: const Text('删除')),
                          ],
                        ),
                      );
                      if (ok == true) {
                        await store.removeProfile(profile);
                        if (context.mounted) {
                          showSnack(context, '已删除「${profile.name}」');
                        }
                      }
                    },
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

// ------------------------------------------------------- connections / logs

class ActivityPage extends StatelessWidget {
  const ActivityPage({super.key, required this.store});
  final AppStore store;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Column(
        children: [
          Row(
            children: [
              const Expanded(
                child: TabBar(
                  indicatorColor: Palette.accent,
                  labelColor: Palette.accent,
                  unselectedLabelColor: Palette.muted,
                  tabs: [Tab(text: '连接'), Tab(text: '日志')],
                ),
              ),
              IconButton(
                tooltip: '清空日志',
                icon: const Icon(Icons.delete_sweep_outlined, size: 19),
                onPressed: () {
                  store.clearLogs();
                  showSnack(context, '日志已清空');
                },
              ),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: [
                store.connections.isEmpty
                    ? Center(
                        child: Text(
                            store.connected
                                ? '暂无连接（有流量经过时会显示）'
                                : '暂无连接（连接后显示）',
                            style: const TextStyle(color: Palette.muted)))
                    : ListView.builder(
                        padding: const EdgeInsets.all(16),
                        itemCount: store.connections.length,
                        itemBuilder: (_, i) {
                          final c = store.connections[i];
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Panel(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(c.host, style: monoStyle.copyWith(fontSize: 13)),
                                        Text('${c.rule} → ${c.chain}',
                                            style: const TextStyle(
                                                fontSize: 11, color: Palette.muted)),
                                      ],
                                    ),
                                  ),
                                  Text('↓${fmtBytes(c.down)} ↑${fmtBytes(c.up)}',
                                      style: monoStyle.copyWith(
                                          fontSize: 11, color: Palette.muted)),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: store.logs.length,
                  itemBuilder: (_, i) {
                    final l = store.logs[i];
                    final color = switch (l.level) {
                      'warn' => Palette.warn,
                      'error' => Palette.danger,
                      _ => Palette.info,
                    };
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(fmtTime(l.time),
                              style: monoStyle.copyWith(fontSize: 11, color: Palette.muted)),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: color.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(l.level.toUpperCase(),
                                style: TextStyle(fontSize: 9, color: color)),
                          ),
                          const SizedBox(width: 8),
                          Expanded(child: Text(l.message, style: const TextStyle(fontSize: 12))),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------- settings

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.store});
  final AppStore store;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        const SectionLabel('Mode 代理模式'),
        _ModeSelector(store: store),
        const SectionLabel('Core 内核'),
        Panel(
          child: Column(
            children: [
              _kv('内核状态', store.bridge.coreLabel),
              _kv('libconcord.so', store.coreLibPresent ? '已集成' : '未集成（演示模式）'),
              _kv('JNI shim', store.coreShimLoaded ? '已加载' : '未加载'),
              if (store.coreLoadError != null)
                _kv('加载错误', store.coreLoadError!),
              _kv('数据目录', store.storageDirPath),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        await store.refreshCoreStatus();
                        if (context.mounted) {
                          showSnack(context, '内核状态已刷新，见日志页');
                        }
                      },
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('刷新内核状态'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final text = store.logs
                            .take(100)
                            .map((l) =>
                                '${fmtTime(l.time)} ${l.level.toUpperCase()} ${l.message}')
                            .join('\n');
                        await Clipboard.setData(ClipboardData(text: text));
                        if (context.mounted) {
                          showSnack(context, '最近日志已复制');
                        }
                      },
                      icon: const Icon(Icons.copy_outlined, size: 16),
                      label: const Text('复制最近日志'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SectionLabel('About 关于'),
        const Panel(
          child: Text(
            'proxy-app 0.1.2（工作名，包名 com.example.proxyapp 为占位，可改）\n\n'
            'UI 与外壳代码为原创实现。代理内核计划使用 Concord（GPL-3.0）：'
            '若分发包含 libconcord.so 的安装包，必须随包提供对应源码与 GPL-3.0 许可证文本。'
            '本应用不收集订阅链接，订阅仅保存在本机。',
            style: TextStyle(fontSize: 12, height: 1.6, color: Palette.muted),
          ),
        ),
      ],
    );
  }

  Widget _kv(String k, String v) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 104,
            child: Text(k, style: const TextStyle(fontSize: 12, color: Palette.muted)),
          ),
          Expanded(child: Text(v, style: const TextStyle(fontSize: 12))),
        ],
      ),
    );
  }
}
