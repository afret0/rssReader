# rssReader 项目说明

Flutter RSS 阅读器（1.0.6 起 Miniflux 后端模式，2026-12-06 拍板）：**app ← Miniflux ← RSSHub**。家里 Miniflux 服务器是唯一权威（订阅/分组/已读都在服务器），App 拉取镜像存本地 SQLite（drift）供离线阅读与中文搜索；不再客户端直抓 feed。

家里采集端（Miniflux+RSSHub）的部署配置、订阅源接入方法与运维坑见 [docs/rss_setup.md](../../docs/rss_setup.md)；App 只需可达 Miniflux（frp 公网 18080），RSSHub 无需设备可达。

## 已确认的业务口径（用户拍板，不得自行更改）

- 平台：macOS / Android / Windows / Web 四端（Miniflux CORS `*`，web 直连）。
- v1 功能：订阅管理+分组、未读/已读、全文搜索、OPML 导入导出。无星标、无稍后读（后续版本再议）。
- 后端模式（2026-12-06 拍板）：在线+本地缓存，服务器权威；升级时**丢弃本地旧直抓文章库**（保留外观 settings）；RSSHub 管理页**并入订阅管理**；手动刷新**只拉服务器最新**、不触发服务器抓取（服务器自己每小时轮询）。
- S3/WebDAV 云同步已撤下（2026-12-06 拍板，1.0.6 删除）：多设备一致性由 Miniflux 服务器天然提供，两个权威会打架。旧实现留在 commit 1b9cf99（1.0.5）与本机 stash，需要考古去那里。
- 订阅管理页：独立页面，入口 = 设置 → 订阅管理 → 打开管理页；另一入口 = 阅读页日期行名字（显示 article.author，为空兜底 feedDisplayTitle=订阅标题、标题也空再兜底 URL——BBC 等源服务器 author 恒空，2026-12-06 拍板补名；hover 小手+青瓷色，点击 push `FeedManagePage(focusFeedId:)` 滚动定位+描边高亮该源；focus 模式 cacheExtent 加大全量构建保证 ensureVisible 可达，ListView(children:) 仍是惰性别用）；阅读页头「头像+源名」chip（key `reader-feed-chip`）点击 = 进该源文章列表：`setScope(feed)` 同侧栏点源语义，竖版先 pop 回列表、桌面中栏切源右栏回空态，hover 小手+青瓷色（2026-12-07 拍板）；能力 = 编辑（含 URL、标题）+删除+添加，全部**直接写服务器**（对所有设备生效）；抓取失败源带红色徽标（失败次数+最近错误）。页顶搜索框 = 渲染层即时过滤（2026-12-06 拍板：匹配标题+URL、大小写不敏感子串；计数 `命中 X / 共 N`；Esc 先清搜索再退页；样式沿用文章搜索框，无防抖）。URL 与其它订阅重复报 `feed already subscribed`（本地先查）；侧栏「编辑订阅」弹窗 URL 保持只读（共享 showFeedEditDialog，urlEditable 区分）。分组 = Miniflux 分类 1:1，重命名分组写服务器分类；标题 = 服务器 feed title（customTitle 概念已删）。RSSHub 源条数少先查路由默认 limit（readhub 默认 30、`?limit=50` 单页上限，详见 docs/rss_setup.md）。
- RSSHub 集成：纯贴完整 feed URL，不做路由映射/智能订阅。
- 刷新：启动 + 手动 + 应用运行中每 30 分钟 + 回到前台立即拉（2026-12-06 拍板，修手机读完 mac 最长滞后 30 分钟才显示已读）；无后台常驻服务。前台触发 = AppStore.init 挂 AppLifecycleListener.onResume（mac 激活/Android 回前台/web 标签可见），距上次拉取开始 <30 秒防抖跳过（foregroundPullMinGap），时间戳在 refreshAll 入口记录、手动/定时拉取同样重置防抖窗口。
- OPML 导入导出走服务器（`POST /v1/import` 重复 URL 自动跳过 / `GET /v1/export`），未配置服务器时按钮置灰。
- 保留策略：**本地缓存**按入库时间 fetchedAt（=服务器 created_at）保留 90 天，**未读也删**，只影响本地不动服务器；清理触发 = 每次拉取完成后。
- 桌面布局：三栏（源 | 列表 | 阅读），窄屏单栏导航。左栏可隐藏（1.0.17）：侧栏顶栏 menu_open 按钮收起、隐藏后列表头部 menu 按钮恢复（复用 ArticleListPane.leading），腾出宽度给阅读栏、列表宽不变；状态 settings 键 `pane.sidebarHidden`（'true'/'false'，init 读取、setSidebarHidden 写库+notify），重启保留；窄屏 Drawer 形态不受影响；测试在 test/ui_test.dart（宽屏 1400×900）。窄屏点文章直接进竖版全屏翻页（[lib/ui/vertical_reader.dart](../../lib/ui/vertical_reader.dart)，抖音式：每页整篇正文，滚到底再上滑翻下一篇，滑到即 openArticle 标已读）；竖版与桌面右栏都有悬浮 ↑↓ 翻页控件（[lib/ui/floating_pager.dart](../../lib/ui/floating_pager.dart)，竖版上下排列（stacked）、桌面并排，可拖、位置按比例存 settings 键 `pager.reader`/`pager.vertical`，Align 分数定位免测量闪烁；设置「阅读→悬浮翻页按钮」开关统管两处显隐，settings 键 `pager.enabled` 默认开，2026-12-06 拍板；按钮图标 28、真实热区 56×56，2026-12-07 拍板「点不到」加大——RssIconButton 默认 `VisualDensity.compact` 会把 minHit 缩 8px（44→36），大热区按钮必须显式传 `density: VisualDensity.standard`，守卫测试在 test/vertical_reader_test.dart）。
- 阅读：应用内渲染 HTML 正文，链接按全局规矩 Cmd/Ctrl+点击开原文。链接打开方式三档（2026-12-06 拍板，settings 键 `ui.linkOpenMode`=app/browser/inApp，默认 app）：app=优先目标应用（仅 Android 走 externalNonBrowserApplication，失败/未装回落系统默认；桌面 https 唤不起别家 app，=浏览器）、browser=系统默认、inApp=仅 Android Custom Tabs（inAppBrowserView），其余平台回落浏览器；web 恒新标签页且设置行隐藏。统一走 rss_widgets 的 openRssLink，别在 UI 里直接 launchUrl。标题=原文链接（Cmd/Ctrl+点击、长按/右键菜单）；触屏正文链接长按弹菜单，长按识别器必须按命中门槛化 addPointer（RawGestureDetector+自定义 recognizer），否则抢走 SelectionArea 的长按选词（test/ui_test.dart 锁定）。
- 品牌信号色：青瓷绿；中性底 + 暗色默认（全局外观惯例）。
- 小手光标：主题层已配 iconButton/filled/textButton + `popupMenuTheme.mouseCursor`（1.0.21 补，右键菜单项桌面默认是箭头）；`InkWell` 无主题入口，三处业务行显式 `WidgetStateMouseCursor.clickable`（sidebar `_rowCard`/`_groupHeader`、article_list `_ArticleCard`），新行组件照抄。hover 守卫测试用真鼠标手势 + `RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)`（test/ui_test.dart 先例）；`SwitchListTile` SDK 默认已 clickable 不用设。
- 应用显示名 `rssReader`；GitHub 仓库 `afret0/rssReader`（更新检查 + Release）。
- 版本号：pubspec 单一来源，纯 `X.Y.Z` 不带 +build（GaDou 形式）；Android versionCode 取 patch 数。
- 任务收尾（2026-12-06 拍板，已升全局 Flutter 规矩）：仅代码改动的任务结束**自动 commit+push+发新版+替换本机桌面 app+apk 到 ~/Downloads**（类别级授权，覆盖全局「commit 逐次确认」）；纯文档/instructions 改动只 commit+push；本仓 specifics 见下节。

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

## 任务收尾流水线（全局 Flutter 规矩，本仓 specifics）

按全局 `flutter-task-finish-pipeline.instructions.md` 执行（2026-12-06 拍板，所有 Flutter 应用生效）：仅代码改动的任务结束自动 bump+验证+commit push+替换桌面 app+apk 到 ~/Downloads；纯文档/instructions 改动只 commit+push（不 bump，push 不触发 release）；只读任务不触发。本仓 specifics：

- 版本：pubspec patch +1（Android versionCode 自动取 patch，无需手改）；commit message `X.Y.Z: 中文描述`，一个任务一个版本 commit；push main 且 pubspec 变化触发 release.yml（verify 门禁 analyze+test + 四端产物 `rssReader_<ver>.dmg/.apk/_windows.zip/_web.zip`）。CI 失败要查明报告，不阻塞本地替换。
- 桌面 app：`/Applications/rssReader.app`；本地 `flutter build macos --release` → kill（`pgrep -f '/Applications/rssReader.app/Contents/MacOS/rssReader'` 精确取 pid，别按名字广杀）→ `rm -rf /Applications/rssReader.app && cp -R build/macos/Build/Products/Release/rssReader.app /Applications/` → `open /Applications/rssReader.app`。退出→替换→重启沿用 lib/update 安装脚本先例；本地构建无 quarantine。
- apk：**取 CI 正式签名产物**（`gh run download <runId> -n android`，等 android job 完成），已是 `rssReader_<ver>.apk` 命名，覆盖到 ~/Downloads；本地 debug 签名包装不上真机（见下文真机坑），别用本地构建充当。

## 契约与坑

- DB v3 镜像表结构在 [lib/data/app_db.dart](../../lib/data/app_db.dart)：feeds / articles / settings(kv)。本地 id = `mf-<服务器id>`（`int.parse(id.substring(3))` 还原服务器 id）；feeds.serverId 唯一索引；articles 无 guid 列、加 changedAt。搜索列 `plainLower` = (标题+正文纯文本).toLowerCase()，写路径维护，查询用 `instr` 不用 LIKE（服务器 Postgres english 分词对中文无效，搜索必须本地）。article_reads/feed_tombstones 已随云同步删除；v1/v2 → v3 迁移**整表清空重建镜像**（settings 保留）。
- 拉取链路 [lib/data/miniflux_puller.dart](../../lib/data/miniflux_puller.dart)：先 flushReadOps 再拉（防旧服务器状态覆盖本地乐观已读）；`GET /v1/feeds` 全量对账（**上游无分页**，整表展示是既有分页契约的例外），服务器已删的源先删本地再 upsert（articles 外键无 CASCADE + url 唯一，顺序错了会撞约束）；entries 增量 `order=changed_at&direction=asc&changed_after=<秒>`，100/页 offset 翻页；游标 settings 键 `miniflux.cursorMs` = maxChanged−60s（changed_after 秒粒度边界回捞，幂等靠 upsert）。单源刷新 feedId 过滤、不推进全局游标。
- 已读写服务器：单条 `PUT /v1/entries`（204）、按源/分类/用户 `PUT .../mark-all-as-read`（204，user 路由 `/v1/users/<uid>/mark-all-as-read`）。离线失败进 settings 键 `miniflux.pendingReads` 的**有序** ReadOp 队列（entry/feed/category/user），补推只合并**相邻同 status** 的 entry（乱序合并会破坏「先标已读再取消」语义），每步成功后落盘剩余。store 的 `_serverLane` Future 链把所有服务器操作串行化，别在 lane 外直接调 client 写接口。
- Miniflux 配置存 settings 键 `miniflux.baseUrl/username/password`（保存前 `GET /v1/me` 验通才落库，明文不上云）；换服务器/账号 wipeMirror 清镜像重拉。API 坑（已实测）：PUT categories/feeds 返回 **201** 不是 200；entries 时间字段 published_at/created_at/changed_at（published 缺省回退 created）；`http://` 空 host 时 Dart Uri `hasAuthority` 仍为 true，判空用 `host.isEmpty`。服务器地址/账号见 docs/rss_setup.md。
- 列表分页：keyset `publishedAt DESC`，200/页（全局分页规矩的本地 SQL 形态），游标 = 上页末条 publishedAt，严格 `<`。
- 时间戳一律 Unix 毫秒；时长秒（全局规矩）。
- mac 原生闸与注入式编辑键从 onenote 移植（AppDelegate/MainMenu.xib），改动前先读全局 flutter-keyboard-shortcuts / flutter-clipboard-paste-copy 规矩；新增 ⌘ 键先 grep xib。
- mac 去沙箱（应用内更新替换 .app 需要，onenote/GaDou 先例）；entitlements 两份都要 network.client + files.user-selected.read-write。
- 更新链路 lib/update/ 从 onenote 移植：GitHub releases/latest，静默下载、手动安装（立即更新=退出→替换→重启）、跳过压版本；存储经注入的 read/write 回调走 settings 表，不直接碰 db。下载正文流带 `idleTimeout`（默认 30s 无数据即报错删半截文件，按钮恢复可重点；1.0.7 修「停在 99.9% 显示四舍五入满格→立即更新永久禁用」）。更新器测试坑：flutter_test 默认 mock 全部 HTTP 返回 400，真 socket 测试要 setUp 里 `HttpOverrides.global = null`；dart:io HttpServer 模拟停滞要 `response.bufferOutput = false`（默认 true 时 flush 也不发小 body，客户端 0 字节干等）；stub/web 导出分支的 downloadUpdate 签名要与 io 同步加参数。
- 主题背景（postBaby 移植）：[lib/state/bg_state.dart](../../lib/state/bg_state.dart) + [lib/ui/shell_background.dart](../../lib/ui/shell_background.dart)，settings 键 `bgTheme`/`bgRandomTheme`（随机参数只写不读）。默认随机、**每次启动重随**；固定主题/不使用重启保留（test/bg_state_test.dart 锁定）。装饰层只在表面间隙透出：sidebar/文章列表/空阅读态底色必须 `Colors.transparent`，阅读内容与设置页保持实色；混色暗底基准 = 本仓 paper `#131614`，全色相对比度测试在 test/shell_bg_test.dart。
- Miniflux 服务器订阅管理已并入订阅管理页（1.0.6）：[lib/data/miniflux_client.dart](../../lib/data/miniflux_client.dart) + [lib/ui/feed_manage_page.dart](../../lib/ui/feed_manage_page.dart)；删除 `DELETE /v1/feeds/<id>` 204=成功、404=已不存在（404 时仅删本地镜像）。测试用共享假服务器 [test/fake_miniflux_server.dart](../../test/fake_miniflux_server.dart)（MockClient 全路由内存实现，puller/store/管理页测试共用）；UI 测试必须 `await store.init()` 后再赋值配置字段（feeds/unread 内存列表靠 init 的 watch 流填充，不 init 管理页恒空态）。drift 导出 `isNull/isNotNull` 与 matcher 冲突，测试 import 要 `hide isNull, isNotNull`；旧版本迁移测试用 `NativeDatabase.memory(setup: (raw) {...})` 先建旧表 + `PRAGMA user_version = N`。
- 共享 checkout 多会话并行（1.0.16 真实教训：app_store.dart 混入另一会话的 sidebarHidden 状态 hunk 被一起提交）：`git add` 前逐文件 `git diff` 确认每个 hunk 都属于本轮；发现他人 hunk 混在同一文件 → 停下 ask_user，别整文件 add。提交用 `git commit -- <本轮路径>` 防卷入他人已暂存文件；收尾桌面构建用 `git worktree add --detach ../rssReader.worktrees/finish-<ver> <commit>` 在干净树构建（完事 `git worktree remove`），别把其它会话半成品打进 /Applications。
- Release workflow：push main 且 pubspec 版本变化触发；verify 门禁（analyze+test）先行；产物命名 `rssReader_<ver>.dmg/.apk/_windows.zip/_web.zip`；只保留最新 10 个 release。Android 签名 keystore 走 secrets，未配置则跳过 android 产物（不自造 keystore）；本机无 android/key.properties 时 gradle 自动回落 debug 签名（可装机、与旧 debug 签名包互升）。
- 字体：MiSans 默认（400/500/600/700）+ Inter + CascadiaCodePL + JetBrainsMono，许可文件随字体原样保留；中文 fallback 链显式声明。
- file_picker 13.x：静态 `FilePicker.pickFile(...)` / `FilePicker.saveFile(fileName:, bytes:)`，**没有** `.platform`、没有 `withData`； picked 文件用 `await file.readAsBytes()`；saveFile 自己写盘（含 web 下载），返回 `Uri?`，不要再 `File(path).writeAsBytes`。
- Flutter 3.47 API：MouseTracker 走 `RendererBinding.instance.mouseTracker`（无 `MouseTracker.instance`）；段落命中用 `RenderParagraph.getPositionForOffset`（无 getPositionForPoint）。
- drift 加列后 `.g.dart` 会过期：analyzer 报 Companion `undefined_named_parameter` 先跑 build_runner，别改业务代码。
- 桌面 ↑/↓ 方向键（home_shell `_onHomeKey`，挂在 `_globalFocus` 的 `Focus.onKeyEvent`）：先滚正文（0.85 视口/步），到底再按才翻篇，与竖版滑动同语义；悬浮 ↑↓ 按钮仍是直接切换。搜索框聚焦或带修饰键时返回 ignored 放行（CallbackShortcuts 会吞键，文本框场景必须用 onKeyEvent 返回 ignored）。ReaderPane 经 `onScrollController` 回调把内部 controller 交给 shell。
- 竖版翻页手势（vertical_reader.dart）：PageView 挂 `_PagerPhysics`（PageScrollPhysics 子类 `shouldAcceptUserOffset=false` → 不进手势竞技场）+ `allowImplicitScrolling: true` 预建邻页（把邻页 HTML 解析挪出滑动手势，缓存页在 finder 里是 offstage，断言要 `skipOffstage: false`）；外层 GestureDetector 只收 touch/trackpad（不抢鼠标选字），手动 `position.drag` 路由：页内 SingleChildScrollView(NeverScrollable) 先消费，到边且同向再 handoff 给 PageView。**合成 DragUpdateDetails 必须带 `primaryDelta`**（ScrollDragController.update 断言，漏了手势一更新就炸）。进竖版快照 store.items（已读不移出、可滑回），近尾部 store.loadMore 后按 id 合并新增。翻页判定（2026-12-06 拍板，防误触）：松手速度 ≥800px/s 或 page 拖过 1/4 屏才翻，否则回原页；吸附与弹回一律 `_snapTo`（end 零速后 `animateToPage` + `_SnapCurve`：前 80% 时间匀速、末 20% 二次刹车，duration=rate×距离/2600、rate=2/1.8 → 峰值恰 2600px/s，精确落位不蹭不弹）。**easeOut 族曲线被用户否掉**（1800+easeOutQuad 实测「太慢、结束慢慢蹭不停住」，尾段低速蹭动在 ARR 屏上就是拖影），要快滑+干脆停住就用匀速+短刹车。**也别用初速 clamp 限速**：欠阻尼 spring 先加速再衰减，峰值由位移主导——初速 clamp 1800 实测峰值仍 2556px/s（40.9px/帧）；也别靠 `_PagerPhysics.createBallisticSimulation` 子类覆写（PageView 在其上再插基类 `PageScrollPhysics`，fling snap 不向下委托，实测不生效）。合成 `DragEndDetails` 的 `primaryVelocity` 必须等于 `velocity.pixelsPerSecond` 对应轴分量（另一轴 0）否则断言炸。小米 ARR 屏 app 交互刷新封顶 90Hz（frameRateCategory high=90），`preferredDisplayModeId` 请求 120 无效（main_activity.kt 的高刷请求是其它真 120 屏的尽力而为）。
- ReaderPane（pagerMode 固定 item）store 通知不再无条件 setState：`_snapshotOf` 记录已渲染的 read/query/feedTitle/title/author/link/publishedAt，变了才重建——滑动翻页时 openArticle/已读落库/loadMore 每条通知都整栏重建 Text.rich（整篇重排版）是滑动掉帧发糊的主因之一；主题/字号走 ThemeExtension 依赖自动重建，不用进快照。
- widget 测试默认 800×600 视口 → 走窄屏分支；断言三栏布局先 `tester.view.physicalSize = Size(1400, 900)` + `devicePixelRatio = 1.0`（addTearDown view.reset）。`debugDefaultTargetPlatformOverride` 在 package:flutter/foundation.dart；模拟 ⌘+键用 sendKeyDownEvent(metaLeft) → sendKeyEvent(key) → sendKeyUpEvent(metaLeft)。
- logo 管线：源图 `assets/logo_source.png`（入 git 不 bundle），`tool/gen_icons.py`（onenote 移植，全程 NEAREST，mac 824/r185 透明 1024），用 `~/.copilot/tools/mongoenv/bin/python tool/gen_icons.py` 跑；产物 assets/logo.png + 四端图标；换 favicon 记得 bump web/index.html 的 `?v=N`。**源图 alpha 必须二值化（>0→255，脚本加载处已内置）**：AI 源图带半透明软边会让 macOS 27 形状识别失败、整个图标被垫在白色玻璃板上（清图标缓存/重启 Dock 无效，勿误判旧缓存）；修后 mac 1024 的 alpha 与理想 r185 遮罩逐像素 diff=0。
- widget 测试收尾顺序（否则 hang 或 invariant 失败）：`store.dispose()` → `await tester.pump(20ms)`（flush drift 关流的零时长 Timer）→ `await db.close()` **全部写在测试体内**；`db.close()` 放 addTearDown 会在 invariant 检查之后跑零时长 Timer 导致挂死。`debugDefaultTargetPlatformOverride` 同理必须在测试体内置回 null（teardown 太晚，报 "foundation debug variable changed"）。
- testWidgets 体内**禁止 await 依赖真实时钟的 Future**：`db.watchFeeds().first`（drift 流首帧走 Timer）和 `Future.delayed(Duration.zero)` 都在 fake-async 里等不到 pump 而**无限挂死**（--timeout 也救不了）；改用普通 `get()`/`feedById` 查询或 `tester.pump` 推进。`find.bySemanticsLabel` 需要先 `tester.ensureSemantics()`，没开语义树时静默 0 命中——定位图标按钮用行 key + `find.byIcon` 组合。页面测试注入 mock：`AppStore(db, httpClient: MockClient(...))` 构造器 seam + test/fake_miniflux_server.dart，store 配置字段直接赋值（init 会用 settings 覆盖字段，先 init 后赋值或不走 init）。
- widget 测试文本宽度按 Ahem 每字形 = fontSize 像素估算命中坐标；reader 链接命中 `_linkAt` 需从 GlobalKey 的 render object 向下找 `RenderParagraph`（外层可能包 RenderMouseRegion），见 `_findParagraph`。
- Android edge-to-edge：Scaffold body 默认画到状态栏下、顶栏按钮被系统触摸区吞掉；每个表面（home 窄/宽、reader 路由、设置、sidebar 竖向）都要自包 SafeArea（Drawer 只管左右）。测试模拟状态栏要同时设 `tester.view.padding` 与 `viewPadding`（SafeArea 读 padding，只设 viewPadding 无效）；启动刷新 spinner 会让 pumpAndSettle 超时，用固定时长 pump；按钮命中断言取 RssIconButton 外层 box（IconButton render box 不含 tap padding）。
- 弹窗 TextEditingController 必须由 StatefulWidget 持有、State.dispose 释放（feed_manage_page 的 _FeedDialog 先例）：`await showDialog` 返回后立刻 dispose 的老写法（home_shell._feedDialog）在 pop 动画期间弹窗重建会 use-after-dispose，别照抄。测试里 `http.Response(中文body)` 走 latin1 编码直接抛错，必须 `http.Response.bytes(utf8.encode(...))`。
- 真机装的是 CI 正式签名包；本地 `flutter build apk` 走 debug 签名，覆盖安装报 `INSTALL_FAILED_UPDATE_INCOMPATIBLE`，表象是「装了但界面没变化」。版本真相用 `adb shell dumpsys package com.afreto.rssReader | grep versionName`，别信安装器口头成功。真机验证装 CI 产物（`gh run download <runId>` 取 android artifact）；手机无线调试配对后 `adb mdns services` 拿 connect 地址直连。~/Downloads 的本地 apk 要替换成 CI 签名包才装得上。**INTERNET 权限必须写在 main/AndroidManifest.xml**（1.0.8 修）：Flutter 模板只放 debug/profile manifest，release 合并 main → CI 正式包无网权，所有请求 SocketException 被 miniflux_client 包成 `network error`（mac 无此闸故仅 Android 炸）；验包用 `build-tools/*/aapt2 dump permissions <apk>`。**装后启动只用 `am start -n com.afreto.rssReader/com.afreto.rss_reader.MainActivity`，禁 `adb shell monkey`**（2026-12-06 用户明令「安装完成后不要动我的旋转锁定」：HyperOS 的 MonkeyRotationEven#injectEvent 会把旋转锁定毫秒级解锁，1.0.20 装后 23:09:05 实证）；旋转设置 accelerometer_rotation/user_rotation 只读不写，细则见全局 flutter-android-release-pitfalls 规矩。