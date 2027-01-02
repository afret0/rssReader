# rssReader 项目说明

Flutter RSS 阅读器（1.0.6 起 Miniflux 后端模式，2026-12-06 拍板）：**app ← Miniflux ← RSSHub**。家里 Miniflux 服务器是唯一权威（订阅/分组/已读都在服务器），App 拉取镜像存本地 SQLite（drift）供离线阅读与中文搜索；不再客户端直抓 feed。

家里采集端（Miniflux+RSSHub）的部署配置、订阅源接入方法与运维坑见 [docs/rss_setup.md](../docs/rss_setup.md)；App 只需可达 Miniflux（frp 公网 18080），RSSHub 无需设备可达。

## 先读哪份（改代码前必做）

细则按主题放在 `docs/rules/`，**不会自动加载**。动到下面任一范围，先读对应文件再改；跨主题就都读。排查 bug 先按现象关键词 `grep -rn 关键词 docs/rules`，很多症状已有定论。`video_play.md`、`video_fullscreen.md` 较长，先用 `grep -n "^- " <文件> | cut -c1-90` 看目录，再读相关条目。

| 改动范围 | 先读 |
|---|---|
| Miniflux 拉取/已读/收藏/全文/去重/标题过滤、云同步、DB 表结构与迁移 | [server_sync.md](../docs/rules/server_sync.md) |
| 侧栏、文章列表、订阅/分组管理页、设置页、排序分页、未读保留、主题背景、光标 | [pages_list.md](../docs/rules/pages_list.md) |
| 正文布局、文末留白、工具栏、链接打开、微博转发链、已读判定、重建缓存 | [reader.md](../docs/rules/reader.md) |
| 方向键、滚轮、触摸板、竖版翻页、横滑、惯性、右滑返回、竞技场坑 | [gesture.md](../docs/rules/gesture.md) |
| 轮播、画廊、分档与竞速、Referer、服务器图片缓存 | [image.md](../docs/rules/image.md) |
| 起播/失速/完播、自动播放、手势、音量、进度记忆、轮播、后台暂停 | [video_play.md](../docs/rules/video_play.md) |
| 桌面独立窗口的交接、预热、音量继承、焦点 | [video_fullscreen.md](../docs/rules/video_fullscreen.md) |
| B站 DASH/中继、抖音线路与画质、微博/B站登录、另存为 | [video_source.md](../docs/rules/video_source.md) |
| 图片/视频预加载预下载、网络档位、缓存上限、流量日志 | [media_cache.md](../docs/rules/media_cache.md) |
| CI、WebDAV 镜像、应用内更新、签名、logo、服务器备份 | [release.md](../docs/rules/release.md) |
| Android 渲染与 edge-to-edge、file_picker、共享 checkout 提交配方 | [platform_dev.md](../docs/rules/platform_dev.md) |
| 家里 Miniflux/RSSHub 部署、接入订阅源、服务器图片缓存 | [rss_setup.md](../docs/rss_setup.md) |

本文件只放命令、用户拍板的口径和高频红线；下面的数值是现行值，与 `docs/rules` 里的旧版本号冲突时以本文件和代码为准。

维护：新的细节、根因和守卫写进对应的 `docs/rules` 文件；只有现行口径或红线变了才改本文件，并保持在 2 万字符以内。口径被推翻时，两处同步更新。

## 已确认的业务口径（用户拍板，不得自行更改）

### 产品与后端

- 平台：macOS / Android / Windows / Web 四端（Miniflux CORS `*`，web 直连）。
- v1 功能：订阅管理+分组、未读/已读、全文搜索、OPML 导入导出。收藏（1.0.50）；浏览记录（1.0.51）；无独立稍后读（用户拍板直接用服务器收藏承载）。
- 后端模式（2026-12-06 拍板）：在线+本地缓存，服务器权威；升级时**丢弃本地旧直抓文章库**（保留外观 settings）；RSSHub 管理页**并入订阅管理**；手动刷新**只拉服务器最新**、不触发服务器抓取（服务器自适应轮询：热门源约 1h、冷源最长 24h，见 docs/rss_setup.md「轮询调度与风控」）。
- RSSHub 集成：纯贴完整 feed URL，不做路由映射/智能订阅。
- 全文优先：文本源默认开 Miniflux `crawler:true`，feed 正文只作兜底；**媒体源保留 feed 正文**（weibo / bilibili / douyin / youtube / twitter / bing、自制 feed）。新源先试抓再决定。
- 刷新：启动、手动、每 30 分钟、回前台立即拉（距上次 <5 秒跳过）；前台每 30 秒只探服务器计数，变了才拉取。手动刷新只拉服务器最新，不触发服务器抓取。
- 保留：本地文章缓存 180 天（未读也删，收藏豁免）；收藏默认 180 天（1~180），到期取消服务器收藏；浏览记录默认 30 天（1~3650，非法输入报错，不 clamp）。
- 收藏以服务器 starred 为准；浏览记录 Miniflux 没有 API，单独走 S3/WebDAV 增量同步。
- 删除分组必须先把组内源移走再删：服务器删分类会**级联删除**订阅源。分组顺序只存本机。
- 标题黑名单只匹配标题、逗号分隔；改名单会立即清理本地命中文章（含未读，收藏豁免），不标服务器已读。
- 相同标题跨源去重默认开：收藏副本优先，其次最早入库；被隐藏的副本自动标已读。
- 服务器返回空订阅列表时，默认不删本地镜像（远端丢失保护）。
- 阅读/下载/缓存类设置**不云同步**（2026-12-18 用户拍板「电脑可以忽略流量无脑缓存，手机不行，横竖版经常配的不一样」）：阅读卡的 `ui.linkOpenMode`、`pager.enabled`、`video.autoplay`、`image.prefetch`、`image.preload`、`image.fullPrefetch`、`video.prefetch`、`media.cacheCellular`、`video.preload`、`video.preloadLimit`、`image.loadMode`、`image.hedgeSeconds`、`unread.stayLimit`、`star.retentionDays` 等设置全部只存本机 settings 表、各设备独立；两端取值相同是缺省值相同，不是同步。云同步载荷白名单 = 浏览记录段 + credentials.json（bili/weibo/miniflux）+ volume.json（作者音量/源音量）+ filters.json（标题黑名单，1.0.168 用户点名要同步）+ progress.json（视频播放进度，1.0.212 用户点名要同步，>10 分钟才上云、7 天 TTL，见「视频播放进度记忆」条），链路只在 HistorySyncState._run（engine.sync + CredentialSync + AuthorVolumeSync + FilterSync + VideoProgressSync），**除用户点名的例外，新增设置一律不得进同步载荷**。唯一服务器交集 = 收藏保留到期清理会取消服务器收藏（全设备生效），保留天数本身不同步——多设备配不同天数时，短天数设备会先到期取消收藏。

### 列表与阅读

- 桌面三栏、窄屏单栏；窄屏点文章进竖版全屏翻页。侧栏和列表栏都可收起，重启保留。
- 列表排序默认**时间越早越靠前**，文章类列表共用一个方向；浏览记录恒为最近浏览在前。
- 未读列表保留本次看过的最近 3 篇（可调 0~20），正在读的恒保留；切走、重点「未读」、显式标已读才移出。
- 桌面打开即已读；竖版标题滚过顶部或滚到底才算已读，短文翻到即已读；横滑走的那篇直接标已读。
- 正文铺满阅读栏（左右内边距：桌面 64、竖版 24），列内一律左对齐；图片和视频高度 ≤0.8 屏高，小图不放大、超高图完整缩小显示。
- 文末留白：桌面 1/10 屏；竖版长文 1/20 屏，整篇可见的短文 1/3 屏。
- 标题单击即开原文；正文链接要按 Cmd/Ctrl，只有按住时才显示小手。工具栏不放「打开原文」。
- 图片单击进应用内画廊，恒按窗口等比铺满；Android 菜单第一项是保存到相册。
- 连续 ≥2 张图或 ≥2 个视频合并成轮播，卡槽固定 0.8 屏高，翻页箭头永不移动。

### 翻页手感（多轮实测定稿，别凭感觉改）

| | 竖版 | 桌面 |
|---|---|---|
| 拖动提交 | 1/12 屏 | 1/6 栏 |
| 快甩阈值 | 600 px/s | 1200 px/s |
| 落页保护（仍跟手、松手回弹） | 100 ms | 300 ms |
| 滚轮累积 | 480 px | 160 px |

- 吸附恒为匀速 `Curves.linear`、整页 300ms；easeOut 和带刹车的曲线都被用户否过。
- 正文滚到底后，**新的手势**才翻篇。桌面轮播上滚轮/触摸板翻图只在媒体矩形内生效，到边改滚正文；触屏整个卡槽都能翻图，到边新手势翻文章。

### 视频与媒体

- 点击画面立即播放/暂停；中央 112px 内恒为单击，区域外双击全屏。播放失败只弹提示，不自动跳浏览器。
- 自动播放默认关；静默失败每 5 秒重试，共 2 次，之后冷却 30 秒再试。手动暂停的不自动续播。
- ≤15 秒短视频默认循环；轮播内不循环，播完自动播下一个，最后一个停住。
- 音量上限 150%。按作者记忆，没有作者按订阅源；没记录一律 100%，不沿用上一个视频的音量。
- 播放进度：>2 分钟本机记忆，>10 分钟才上云，播完归零，7 天过期。
- 视频**不走服务器代理缓存**，实时取流直连。作品已删显示「已删除」，点击只提示、不重试。
- 图片与视频的预加载/预下载各自分三档（关 / 仅 Wi-Fi / 都允许），默认仅 Wi-Fi；缓存上限默认视频 50GB、图片 20GB。
- 大视频（≥2 分钟或 ≥50MB）不整片预下载，只取前 60 秒，边播边存。取流要限速，并发按源站分别计算。

### 其它

- 品牌信号色：青瓷绿；中性底 + 暗色默认（全局外观惯例）。
- 应用显示名 `rssReader`；GitHub 仓库 `afret0/rssReader`（更新检查 + Release）。
- 版本号：pubspec 单一来源，纯 `X.Y.Z` 不带 +build（GaDou 形式）；Android versionCode 取 patch 数。
- 任务收尾（2026-12-06 拍板，已升全局 Flutter 规矩；2026-12-07 追加「不要阻塞我这边的任务」）：仅代码改动的任务结束**自动 commit+push+发新版+替换本机桌面 app+apk 后台落 ~/Downloads**（类别级授权，覆盖全局「commit 逐次确认」）；push 完即收尾、不 watch run；**「构建+传 WebDAV」是必要等待（新包经 WebDAV 才可用，apk 后台脚本等它），GitHub release 发布/家里镜像不阻塞**（节点不稳，app 下载更新与 apk 取件都走 WebDAV）；纯文档/instructions 改动只 commit+push；本仓 specifics 见下节。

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

按全局 `flutter-task-finish-pipeline.instructions.md` 执行（2026-12-06 拍板，所有 Flutter 应用生效）：仅代码改动的任务结束自动 bump+验证+commit push+替换桌面 app+apk 后台异步落 ~/Downloads；纯文档/instructions 改动只 commit+push（不 bump）；只读任务不触发。**2026-12-09 晚纠偏恢复 CI 发版（1.0.102 起，用户确认）**：本仓是 public，GitHub Actions 标准 runner 免费不限量，「CI 额度用完」只适用于私有仓——当天早些据此迁本地构建+本机 keystore 属误判（1.0.99~1.0.101 本地签名 apk 覆盖装 CI 签名真机报 INSTALL_FAILED_UPDATE_INCOMPATIBLE）。日常通道恢复 **push main（pubspec 变化）→ CI 四端构建 → GitHub release + CI 直传 WebDAV（包+`.sha256` 副文件）**，apk 仍用 CI secrets 老 keystore 签名，与真机 ≤1.0.98 互升、无需卸载。`tool/build_release.sh` 保留为**应急通道**（mac/apk/web，windows 构建不了；本机 keystore 签名与 CI 不同，应急 apk 别发给 CI 签名真机）。**「构建+传 WebDAV」是必要等待**（apk 后台取件脚本等 CI 直传），传完即收尾、不等家里 cron 兜底。本仓 specifics：
- 版本：pubspec patch +1（Android versionCode 自动取 patch，无需手改）；commit message `X.Y.Z: 中文描述`，一个任务一个版本 commit；push pubspec 版本变化触发 Release workflow。后台取件脚本超时/失败会留日志，发现时（下次会话/用户反馈）再查明报告。
- 构建、签名、镜像和更新链路的细节见 [release.md](../docs/rules/release.md)。**本机 keystore 的包装不上真机**（真机是 CI 签名），`tool/build_release.sh` 只作应急。
- 桌面 app：`/Applications/rssReader.app`；本地 `flutter build macos --release` → kill（`pgrep -f '/Applications/rssReader.app/Contents/MacOS/rssReader'` 精确取 pid，别按名字广杀）→ `rm -rf /Applications/rssReader.app && cp -R build/macos/Build/Products/Release/rssReader.app /Applications/` → `open /Applications/rssReader.app`。退出→替换→重启沿用 lib/update 安装脚本先例；本地构建无 quarantine。
- apk：**后台取件，只等「构建+传 WebDAV」**（2026-12-07 拍板「打包得等，release 别阻塞我」）：push 后（CI 构建完直传 WebDAV）detached 启动 `bash tool/fetch_apk.sh <ver>`（bash 工具 `mode:"async", detach:true`），启动后**立即收尾**，答复说明「apk 会在传完 WebDAV 后自动落 ~/Downloads」。脚本轮询 30s×80≈40 分钟：**完整性权威 = 随包上传的 `<产物名>.sha256` 副文件**（先传包后传副文件，副文件在=包完整）——GET 副文件→下包→本地 sha256 比对相符即落盘，**全程不查 GitHub release**；无副文件的旧包（≤1.0.98）回落 GitHub asset.size 比对、release 发布 10 分钟镜像仍缺才走 GitHub 直链 `-C -` 断点兜底；已存在且 sha/大小相符幂等跳过；日志 `/tmp/rssReader_apk_fetch_<ver>.log`。产物 CI keystore 签名（与真机一致）、`rssReader_<ver>.apk` 命名；debug/本机 keystore 签名包都装不上 CI 签名真机（见真机坑），别用本地构建充当。

## 高频红线

### 数据与服务器

- 本地 id = `mf-<服务器id>`；DB schema 现为 v5，改表后跑 build_runner，并保住 settings。
- 已读/收藏**先写入 `miniflux.pendingReads` 队列，再发请求**；所有服务器写操作走 `_serverLane`，不在外面直接调 client。
- 全部已读只用 entry 批量接口（100/批），**不用 `mark-all-as-read`**：它会静默跳过未来发布的条目。
- 服务器侧改了文章内容，要抬 `changed_at`，否则其它设备永远拉不到。
- HTTP 超时必须同时包住 send 和 body 读取；只包 send 会永久挂死同步。
- 时间戳一律 Unix 毫秒；时长秒（全局规矩）。

### 视频（改前必读 video_play.md，全屏另读 video_fullscreen.md）

- UI 和续播按**播放意图**（`displayPlaying`）判断，不用瞬时 `isPlaying`；改完意图要自己 `notifyListeners`。
- 播放、暂停、seek、dispose 一律走 `*VideoNow` 桥：media_kit 有全局锁，直接调 controller 会排队数秒，切文章后还在出声。
- 任何自动 play 之前都要查完播（`atEof`，循环视频豁免）、全屏镜像（`remotePlaying`）和 `userPaused`；**await 之后要再查一次意图**。
- 起播后恒显式 seek 到起点，即使是 0，否则 mpv 可能永久卡在首帧。
- 回前台只续播 `autoPaused` 的会话；隐藏的预热子窗必须静音；释放会话先静音，再暂停、销毁。
- 全屏交接的每段异步回调，都要先确认窗口没关闭再出声或亮窗。
- B站 CDN 必须同时带浏览器 UA 和 Referer；抖音请求头必须带 `Referer: https://www.douyin.com/`（部分 CDN 节点防盗链，缺了自动播放长时间不起播），跳过 `/play/dash/` 线路（没有声音）；缓存 key 用 `provider:id`，不用签名 URL。

### 界面与手势

- 新增手势前先读 gesture.md：进竞技场的识别器会抢走文字选择或内层滚动的首个事件。
- 阅读页不因 store 通知整页重建；带内部状态的块（如视频）必须用内容身份做 key。
- 计时用 `clock.now()`，不用帧时间戳（空闲时会冻结）；`addPostFrameCallback` 后补 `scheduleFrame()`。
- 主题缓存 `_themes` 不能去掉，否则每次通知都会触发全树动画，并吃掉滚动惯性。

### 平台与依赖

- Android 关闭了 Impeller（滚动掉帧），升级 Flutter 后要复验；INTERNET 权限写在 main manifest。
- 装机后用 `am start` 启动，**禁用 `adb shell monkey`**（会解除用户的旋转锁定）。
- media_kit 若升级内置 ffmpeg，先复验 B站 DASH：MPD 里的双重转义依赖 ffmpeg 6.0 的 bug。
- 直连图片统一经 `imageRequestHeaders` 带同源 Referer。
- mac 原生闸与注入式编辑键从 onenote 移植（AppDelegate/MainMenu.xib），改动前先读全局 flutter-keyboard-shortcuts / flutter-clipboard-paste-copy 规矩；新增 ⌘ 键先 grep xib。
- mac 去沙箱（应用内更新替换 .app 需要，onenote/GaDou 先例）；entitlements 两份都要 network.client + files.user-selected.read-write。
- 字体：MiSans 默认（400/500/600/700）+ Inter + CascadiaCodePL + JetBrainsMono，许可文件随字体原样保留；中文 fallback 链显式声明。
- Flutter 3.47 API：MouseTracker 走 `RendererBinding.instance.mouseTracker`（无 `MouseTracker.instance`）；段落命中用 `RenderParagraph.getPositionForOffset`（无 getPositionForPoint）。
- drift 加列后 `.g.dart` 会过期：analyzer 报 Companion `undefined_named_parameter` 先跑 build_runner，别改业务代码。

### 测试

- widget 测试默认 800×600 视口 → 走窄屏分支；断言三栏布局先 `tester.view.physicalSize = Size(1400, 900)` + `devicePixelRatio = 1.0`（addTearDown view.reset）。**页面滚动 finder 别裸用 `find.byType(Scrollable).first`**：TextField/EditableText 内部也带 Scrollable，树序在页面滚动体之前的输入框会把 `.first` 抢走（设置页搜索框 1.0.171 实证）——按树序取 `.last` 或按 key 定位。`debugDefaultTargetPlatformOverride` 在 package:flutter/foundation.dart；模拟 ⌘+键用 sendKeyDownEvent(metaLeft) → sendKeyEvent(key) → sendKeyUpEvent(metaLeft)。
- widget 测试收尾顺序（否则 hang 或 invariant 失败）：`store.dispose()` → `await tester.pump(20ms)`（flush drift 关流的零时长 Timer）→ `await db.close()` **全部写在测试体内**；`db.close()` 放 addTearDown 会在 invariant 检查之后跑零时长 Timer 导致挂死。`debugDefaultTargetPlatformOverride` 同理必须在测试体内置回 null（teardown 太晚，报 "foundation debug variable changed"）。
- testWidgets 体内**禁止 await 依赖真实时钟的 Future**：`db.watchFeeds().first`（drift 流首帧走 Timer）和 `Future.delayed(Duration.zero)` 都在 fake-async 里等不到 pump 而**无限挂死**（--timeout 也救不了）；改用普通 `get()`/`feedById` 查询或 `tester.pump` 推进。`find.bySemanticsLabel` 需要先 `tester.ensureSemantics()`，没开语义树时静默 0 命中——定位图标按钮用行 key + `find.byIcon` 组合。页面测试注入 mock：`AppStore(db, httpClient: MockClient(...))` 构造器 seam + test/fake_miniflux_server.dart，store 配置字段直接赋值（init 会用 settings 覆盖字段，先 init 后赋值或不走 init）。
- widget 测试文本宽度按 Ahem 每字形 = fontSize 像素估算命中坐标；reader 链接命中 `_linkAt` 需从 GlobalKey 的 render object 向下找 `RenderParagraph`（外层可能包 RenderMouseRegion），见 `_findParagraph`。
- 保护期、翻页动画和播放中的用例不用 `pumpAndSettle`，用明确时长的 `pump`；视频用例要注入 `videoCacheOverride`。

### 多会话共用目录

- 提交前单独跑一次 `git diff --cached --stat`，确认只有本轮文件，再跑**不带路径**的 `git commit`。同文件混有他人改动时，按 [platform_dev.md](../docs/rules/platform_dev.md) 的临时索引配方提交。
- push 前核对远端 pubspec 版本；版本号被抢就再补一次 bump，否则不触发发版。
