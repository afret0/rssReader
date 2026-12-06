# rssReader 项目说明

Flutter RSS 阅读器：客户端直抓原生 RSS/Atom + 用户自建 RSSHub 的 feed URL，数据存本地 SQLite（drift），无服务端。

家里自建采集端（Miniflux+RSSHub）的部署配置、订阅源接入方法与运维坑见 [docs/rss_setup.md](../../docs/rss_setup.md)；App 直抓的 RSSHub feed URL 必须设备可达（服务器当前仅监听回环，暴露方式见该文档）。

## 已确认的业务口径（用户拍板，不得自行更改）

- 平台：macOS / Android / Windows / Web 四端。
- v1 功能：订阅管理+分组、未读/已读、全文搜索、OPML 导入导出。无星标、无稍后读（后续版本再议）。
- 订阅管理页（2026-12-06 拍板）：独立页面，入口 = 设置 → 订阅管理 → 打开管理页；能力 = 编辑（含 URL）+删除+添加。改 URL 保留已入库文章并立即增量抓取、重置 etag/lastModified；URL 与其它订阅重复报 `feed already subscribed`；侧栏「编辑订阅」弹窗 URL 保持只读。RSSHub 源条数少先查路由默认 limit（readhub 默认 30、`?limit=50` 单页上限，详见 docs/rss_setup.md）。
- RSSHub 集成：纯贴完整 feed URL，不做路由映射/智能订阅。
- 刷新：启动 + 手动 + 应用运行中每 30 分钟；无后台常驻服务。
- 云同步（2026-12-06 拍板）：S3 兼容（path-style，endpoint/region/bucket/AK/SK 可配）+ WebDAV 二选一；同步订阅（含自定义标题/分组）+已读状态，**不同步文章全文与外观设置**；逐条 LWW 后改的赢；触发 = 启动+每次刷新完成后+设置页手动；首次启用并集合并、删除留墓碑；云端已读记录留 90 天、墓碑 30 天；web 不做（入口隐藏）；凭据明文存本地 settings 不上云。
- 保留策略：文章按**入库时间 fetchedAt** 保留 90 天，**未读也删**；清理触发 = 启动 + 每次刷新完成后。
- 桌面布局：三栏（源 | 列表 | 阅读），窄屏单栏导航。
- 阅读：应用内渲染 HTML 正文，链接按全局规矩 Cmd/Ctrl+点击开原文。
- 品牌信号色：青瓷绿；中性底 + 暗色默认（全局外观惯例）。
- 应用显示名 `rssReader`；GitHub 仓库 `afret0/rssReader`（更新检查 + Release）。
- 版本号：pubspec 单一来源，纯 `X.Y.Z` 不带 +build（GaDou 形式）；Android versionCode 取 patch 数。

## 命令

```bash
flutter pub get
dart run build_runner build --delete-conflicting-outputs   # drift 代码生成（改 lib/data/app_db.dart 后必跑）
flutter analyze && flutter test
flutter build macos --release
flutter build apk --release
flutter build web --release --no-web-resources-cdn
flutter build windows --release   # 仅 Windows 宿主/CI
```

## 契约与坑

- DB 表结构在 [lib/data/app_db.dart](../../lib/data/app_db.dart)：feeds / articles / settings(kv)。文章唯一键 `(feedId, guid)`；搜索列 `plainLower` = (标题+正文纯文本).toLowerCase()，写路径维护，查询用 `instr` 不用 LIKE。
- 列表分页：keyset `publishedAt DESC`，200/页（全局分页规矩的本地 SQL 形态），游标 = 上页末条 publishedAt，严格 `<`。
- 时间戳一律 Unix 毫秒；时长秒（全局规矩）。
- mac 原生闸与注入式编辑键从 onenote 移植（AppDelegate/MainMenu.xib），改动前先读全局 flutter-keyboard-shortcuts / flutter-clipboard-paste-copy 规矩；新增 ⌘ 键先 grep xib。
- mac 去沙箱（应用内更新替换 .app 需要，onenote/GaDou 先例）；entitlements 两份都要 network.client + files.user-selected.read-write。
- 更新链路 lib/update/ 从 onenote 移植：GitHub releases/latest，静默下载、手动安装、跳过压版本；存储经注入的 read/write 回调走 settings 表，不直接碰 db。
- 主题背景（postBaby 移植）：[lib/state/bg_state.dart](../../lib/state/bg_state.dart) + [lib/ui/shell_background.dart](../../lib/ui/shell_background.dart)，settings 键 `bgTheme`/`bgRandomTheme`（随机参数只写不读）。默认随机、**每次启动重随**；固定主题/不使用重启保留（test/bg_state_test.dart 锁定）。装饰层只在表面间隙透出：sidebar/文章列表/空阅读态底色必须 `Colors.transparent`，阅读内容与设置页保持实色；混色暗底基准 = 本仓 paper `#131614`，全色相对比度测试在 test/shell_bg_test.dart。
- Miniflux 服务器订阅管理（RSSHub 管理页）：[lib/data/miniflux_client.dart](../../lib/data/miniflux_client.dart) + [lib/ui/miniflux_page.dart](../../lib/ui/miniflux_page.dart)；配置存 settings 键 `miniflux.baseUrl/username/password`（保存前走 `GET /v1/me` 验通才落库）。服务器地址/账号见 docs/rss_setup.md。`GET /v1/feeds` **上游无分页、全量返回**（已读 miniflux/v2 源码确认），管理页整表展示是既有契约的例外；删除 `DELETE /v1/feeds/<id>` 204=成功、404=已不存在。App 未订阅标记按 `feedMatchKey` URL 归一匹配，`127.0.0.1:1200` ↔ `121.40.66.234:11200` 视为同一 RSSHub（docs 先例）；Dart `Uri` 已归一默认端口/小写 host，但 `http://` 空 host 时 `hasAuthority` 仍为 true，判空要用 `host.isEmpty`。
- 云同步链路：[lib/data/sync_model.dart](../../lib/data/sync_model.dart)（快照契约）+ [lib/data/sync_client.dart](../../lib/data/sync_client.dart)（手写 SigV4 path-style / WebDAV）+ [lib/data/sync_engine.dart](../../lib/data/sync_engine.dart)（LWW 合并）+ [lib/state/sync_state.dart](../../lib/state/sync_state.dart)（`sync.*` settings 键，注入 read/write 回调先例）。云端单文件 `rssReader_sync.json`（S3 bucket 根 / WebDAV 配置目录下），全量拉取、逐条按 (updateAt, device) 合并、规范化比较**忽略 device 字段**有差异才上传。DB v2：feeds.updateAt + article_reads(feedUrl,guid) + feed_tombstones，写路径 setRead/markAllRead/deleteFeed/renameGroup 维护时间戳与墓碑；同 URL 重复订阅保留 createAt 小者，改 URL 保留 id 与文章、已读记录随迁。**时序坑：新设备先合并已读记录后抓文章，fetch 后必须再补一遍 applyArticleRead**（sync_engine 已内置，别删）。main 里 SyncState 必须在 `store.init()` 之前挂到 store，否则 0 订阅新设备启动刷新瞬时完成会跳过启动同步。S3 签名测试用独立 python hmac 算出的签名对照（test/sync_client_test.dart）；WebDAV PUT 409/404 → MKCOL 链后重试。drift 导出 `isNull/isNotNull` 与 matcher 冲突，测试 import 要 `hide isNull, isNotNull`；v1 迁移测试用 `NativeDatabase.memory(setup: (raw) {...})` 先建 v1 表 + `PRAGMA user_version = 1`。
- Release workflow：push main 且 pubspec 版本变化触发；verify 门禁（analyze+test）先行；产物命名 `rssReader_<ver>.dmg/.apk/_windows.zip/_web.zip`；只保留最新 10 个 release。Android 签名 keystore 走 secrets，未配置则跳过 android 产物（不自造 keystore）；本机无 android/key.properties 时 gradle 自动回落 debug 签名（可装机、与旧 debug 签名包互升）。
- 字体：MiSans 默认（400/500/600/700）+ Inter + CascadiaCodePL + JetBrainsMono，许可文件随字体原样保留；中文 fallback 链显式声明。
- file_picker 13.x：静态 `FilePicker.pickFile(...)` / `FilePicker.saveFile(fileName:, bytes:)`，**没有** `.platform`、没有 `withData`； picked 文件用 `await file.readAsBytes()`；saveFile 自己写盘（含 web 下载），返回 `Uri?`，不要再 `File(path).writeAsBytes`。
- Flutter 3.47 API：MouseTracker 走 `RendererBinding.instance.mouseTracker`（无 `MouseTracker.instance`）；段落命中用 `RenderParagraph.getPositionForOffset`（无 getPositionForPoint）。
- drift 加列后 `.g.dart` 会过期：analyzer 报 Companion `undefined_named_parameter` 先跑 build_runner，别改业务代码。
- widget 测试默认 800×600 视口 → 走窄屏分支；断言三栏布局先 `tester.view.physicalSize = Size(1400, 900)` + `devicePixelRatio = 1.0`（addTearDown view.reset）。`debugDefaultTargetPlatformOverride` 在 package:flutter/foundation.dart；模拟 ⌘+键用 sendKeyDownEvent(metaLeft) → sendKeyEvent(key) → sendKeyUpEvent(metaLeft)。
- logo 管线：源图 `assets/logo_source.png`（入 git 不 bundle），`tool/gen_icons.py`（onenote 移植，全程 NEAREST，mac 824/r185 透明 1024），用 `~/.copilot/tools/mongoenv/bin/python tool/gen_icons.py` 跑；产物 assets/logo.png + 四端图标；换 favicon 记得 bump web/index.html 的 `?v=N`。**源图 alpha 必须二值化（>0→255，脚本加载处已内置）**：AI 源图带半透明软边会让 macOS 27 形状识别失败、整个图标被垫在白色玻璃板上（清图标缓存/重启 Dock 无效，勿误判旧缓存）；修后 mac 1024 的 alpha 与理想 r185 遮罩逐像素 diff=0。
- widget 测试收尾顺序（否则 hang 或 invariant 失败）：`store.dispose()` → `await tester.pump(20ms)`（flush drift 关流的零时长 Timer）→ `await db.close()` **全部写在测试体内**；`db.close()` 放 addTearDown 会在 invariant 检查之后跑零时长 Timer 导致挂死。`debugDefaultTargetPlatformOverride` 同理必须在测试体内置回 null（teardown 太晚，报 "foundation debug variable changed"）。
- testWidgets 体内**禁止 await 依赖真实时钟的 Future**：`db.watchFeeds().first`（drift 流首帧走 Timer）和 `Future.delayed(Duration.zero)` 都在 fake-async 里等不到 pump 而**无限挂死**（--timeout 也救不了）；改用普通 `get()`/`feedById` 查询或 `tester.pump` 推进。`find.bySemanticsLabel` 需要先 `tester.ensureSemantics()`，没开语义树时静默 0 命中——定位图标按钮用行 key + `find.byIcon` 组合。页面测试注入 mock：`MinifluxPage(store:, client:)` / `FeedFetcher(db, client:)` 构造器 seam，store 配置字段直接赋值（不走 init，避免启动刷新网络）。
- widget 测试文本宽度按 Ahem 每字形 = fontSize 像素估算命中坐标；reader 链接命中 `_linkAt` 需从 GlobalKey 的 render object 向下找 `RenderParagraph`（外层可能包 RenderMouseRegion），见 `_findParagraph`。
- Android edge-to-edge：Scaffold body 默认画到状态栏下、顶栏按钮被系统触摸区吞掉；每个表面（home 窄/宽、reader 路由、设置、sidebar 竖向）都要自包 SafeArea（Drawer 只管左右）。测试模拟状态栏要同时设 `tester.view.padding` 与 `viewPadding`（SafeArea 读 padding，只设 viewPadding 无效）；启动刷新 spinner 会让 pumpAndSettle 超时，用固定时长 pump；按钮命中断言取 RssIconButton 外层 box（IconButton render box 不含 tap padding）。
- 弹窗 TextEditingController 必须由 StatefulWidget 持有、State.dispose 释放（feed_manage_page 的 _FeedDialog 先例）：`await showDialog` 返回后立刻 dispose 的老写法（home_shell._feedDialog）在 pop 动画期间弹窗重建会 use-after-dispose，别照抄。测试里 `http.Response(中文body)` 走 latin1 编码直接抛错，必须 `http.Response.bytes(utf8.encode(...))`。
- 真机装的是 CI 正式签名包；本地 `flutter build apk` 走 debug 签名，覆盖安装报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，表象是「装了但界面没变化」。版本真相用 `adb shell dumpsys package com.afreto.rssReader | grep versionName`，别信安装器口头成功。真机验证装 CI 产物（`gh run download <runId>` 取 android artifact）；手机无线调试配对后 `adb mdns services` 拿 connect 地址直连。~/Downloads 的本地 apk 要替换成 CI 签名包才装得上。