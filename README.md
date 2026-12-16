# proxy-app（工作名）

自研安卓代理软件，第一期只做安卓，Windows 后续。UI 与外壳代码为原创设计
（深色石墨面板 + 信号绿强调色，扁平描边风格），不复制 FlClash / prism_ui
的界面与代码。代理内核使用 [Concord](https://github.com/concord-net/concord)
（Rust，读 Clash 配置，安卓形态为 `libconcord.so`，GPL-3.0）。

- 包名 `com.example.proxyapp` 为中性占位，正式定名后可改
  （`android/app/build.gradle.kts` 的 `applicationId` + Kotlin 包名）。
- **真内核由 GitHub Actions 编译并打包**（见下）。本地直接构建得到的是
  演示模式 APK：UI、订阅导入/解析、节点切换、VPN 授权流程可走通，
  但不转发流量，界面有黄色横幅明示。

## 功能（第一期）

- 主页：连接开关、当前节点、上下行速率与累计流量、规则/全局/直连模式
- 节点：按代理组展示、切换、单点/全部延迟测试、搜索
- 订阅：URL 导入与更新、本地文件导入、粘贴导入；支持 Clash YAML 与
  通用 base64 订阅（ss/vmess/trojan/vless/hysteria2/tuic 节点链接，
  自动转换成等价 Clash 配置：单 select 组 + MATCH 规则），也支持直接
  粘贴节点链接列表。Clash YAML 原始配置文本完整保留给内核；
  `proxy-providers` 远程节点集暂不支持抓取，会明确报错拒绝导入。
  下载订阅时使用 clash-verge 风格的 User-Agent：许多机场面板靠 UA
  识别客户端来决定下发 Clash YAML 还是通用格式，未知 UA 可能拿到
  网页或不可用格式，这是兼容性需要，并非冒充官方客户端功能
- 连接与日志：连接列表、运行日志
- 设置：模式、内核状态、数据目录
- 安卓原生层：`VpnService` + 前台通知 + 平台通道；真内核模式下注册
  platform host（`protect` / `resolveUid` / `resolvePackage` 回调），
  TUN fd detach 后由内核 adopt，Dart 侧以 RPC `tun.start` 引用 handle；
  演示模式建立 TUN 时**不加默认路由**，不会黑洞设备流量

## GitHub Actions 编译（真内核 + APK 一条龙）

流水线：[`.github/workflows/build.yml`](.github/workflows/build.yml) 是极简
stub（只做 checkout、装 Go/Java/Flutter、缓存、上传产物等 action 步骤），
全部构建逻辑在 [`ci/build.sh`](ci/build.sh)。stub 的源文件是
[`ci/build.yml`](ci/build.yml)：因为推送本仓库的连接器没有 workflows
权限，stub 需**手动同步一次**（把 `ci/build.yml` 内容复制到
`.github/workflows/build.yml` 并提交），之后所有流水线改动只改
`ci/build.sh` 即可自动生效，永不再手动同步。

触发方式：

- push 到 `main` 分支
- push `v*` 标签（额外自动发布 GitHub Release）
- GitHub 仓库页 Actions → `build-android` → Run workflow（可填 concord ref，
  留空用固定 commit）

流水线在 `ubuntu-latest` 上依次：checkout 本仓库 → `ci/build.sh prepare`
克隆 Concord（固定 commit，见 `ci/build.sh` 里 `CONCORD_SHA`）→
按 Concord 官方 CI 配方编
`libconcord.so`（NDK 28.2.13676358、API 24、Go 版本取自其
`crates/tsnet/go/go.mod`、固定哈希的 CA 证书包、fat LTO release，
不降档）→ 校验 .so 架构与关键导出符号 → 放进
`android/app/src/main/jniLibs/arm64-v8a/` → 装 Flutter 3.50.3 + JDK 17 →
`flutter analyze` + 单元测试 → 编 arm64 APK（debug 签名）→ 上传 artifact。

下载产物：仓库页 Actions → 对应运行 → Artifacts → `proxy-app-arm64`，
内含 APK、`SHA256SUMS`、`concord-commit.txt`（所用内核 commit）、
GPL-3.0 许可证文本。打 `v*` 标签时同一批文件也会出现在 Releases 页。

另一条流水线 `build-core.yml` 只手动编 `libconcord.so` 本身（不打包 App），
平时用不到，保留作单独取内核之用。

注意：APK 为 **debug 签名**，仅供自测；正式分发需生成自己的 release
keystore（升级必须同签名），切勿把 keystore 或密码提交进仓库
（`.gitignore` 已排除）。

## 内核接线（代码已就绪，待 CI 产物 + 真机验证）

Concord 安卓嵌入（源码 `bins/android` + `crates/ffi`）：

- C ABI：`concord_start(on_thread_start, ctx)` 启动内核；
  `concord_set_platform_host(host)` 注册 VpnService 回调；
  `concord_adopt_fd(fd)` 把 TUN fd 交给内核，随后 RPC `tun.start`
  以 `{"kind":"inherited","handle":…}` 引用。
- 控制面：JSON-RPC 2.0（`schema/api.json`）。Dart 侧经
  `concord_init_dart_api` + `concord_open(port)` + `concord_send` 会话通信，
  `lib/core_bridge.dart` 已实现
  `core.hello → core.init → config.apply → engine.start → tun.start`，
  以及 `proxy.select` / `delay.test` / `traffic.watch` / 停止流程。
- Kotlin↔C JNI shim：`android/app/src/main/cpp/concord_jni.c` +
  `ConcordNative.kt`。`build.gradle.kts` 仅在 `libconcord.so` 存在时才启用
  CMake 编 shim，所以无内核的 checkout 仍能编演示版。
- 连接顺序（真内核）：JNI `startCore` → Dart RPC 会话 → 应用配置 →
  建立 VPN（服务注册 platform host、内核 adopt TUN fd）→ RPC `tun.start`。

## 本地构建（演示模式）

```sh
flutter pub get
flutter build apk --debug --target-platform android-arm64
# 产物：build/app/outputs/flutter-apk/app-debug.apk（演示模式）
```

若把 CI 编出的 `libconcord.so` 放到
`android/app/src/main/jniLibs/arm64-v8a/` 再本地构建（需本机装 NDK
28.2.13676358），则得到真内核版，应用启动自动检测切换。

## 真机测试步骤

1. 从 Actions artifact 下载 APK，传到手机安装（允许未知来源），
   或 `adb install -r <apk>`。
2. 打开应用：真内核版主页**不应**有黄色演示横幅；设置页内核状态应显示
   Concord 内核已集成。
3. 「订阅」页导入你的 Clash 订阅（链接只填在软件里），确认节点与代理组
   解析正确。
4. 主页点电源：系统弹 VPN 授权框 → 同意后通知栏出现前台通知；
   打开浏览器验证流量走代理（如查出口 IP），「节点」页测速应为真实延迟。
5. 切换节点、切换规则/全局/直连，确认生效。
6. 通知栏点「断开」或主页再点电源，确认服务停止、网络恢复直连。

## 未验证清单（流水线首跑 + 真机验证前，不得声称已通）

- [ ] GitHub Actions 流水线首次完整跑通（内核编译、shim 链接、APK 打包）
- [ ] 真机安装、VPN 授权、前台通知、断开流程
- [ ] 真实订阅下载兼容性（各种机场 YAML 变体、流量信息头等）
- [ ] 真实节点连通与延迟（delay.test 经真内核）
- [ ] VPN 实际转发：TUN fd 交接、protect 回调、DNS、IPv6、断线重连
- [ ] Concord 内核实际加载（JNI shim + Dart FFI 会话）
- [ ] 长时间运行电量/内存、国产 ROM 后台限制、开机自启
- [ ] release 签名与分发合规（见下）

## 许可证

本工程以 **GPL-3.0** 发布（见 [LICENSE](LICENSE)）。外壳与 UI 代码为原创；
Concord、FlClash、prism_ui 均为 GPL-3.0。分发包含 `libconcord.so` 的
安装包时，必须随包提供对应源码（本仓库 + 记录 commit 处的 Concord 源码）
与 GPL-3.0 许可证文本，并保留版权声明；CI 产物已自动附带
`concord-commit.txt` 与许可证。订阅链接仅保存在本机应用私有目录，不上传。
