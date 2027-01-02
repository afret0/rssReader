# 采集端部署与订阅源接入说明

家里自建的 RSS 采集端（Miniflux + RSSHub），2026-12-06 部署完成，208 个订阅源。本文档记录部署配置与以后添加新订阅源的方法。凭据（数据库/管理员密码、b站 Cookie、frp token）只存服务器，不入本仓库。

## 拓扑

```mermaid
graph LR
    subgraph 家里 Windows thunderbot
        Clash[Clash HTTP 代理<br/>127.0.0.1:1087]
        subgraph WSL2 Debian12
            MF[Miniflux :8080]
            RH[RSSHub :1200]
            PG[PostgreSQL :5432]
            RD[Redis :6379]
            FC[frpc]
        end
    end
    ECS[阿里云 ECS frps<br/>test-ecs.kekeyuyin.com]
    MF --> PG
    RH --> RD
    MF -->|抓 RSSHub feed| RH
    MF & RH -->|全部出网| Clash
    FC -->|22→2222<br/>8080→18080| ECS
```

- 家里 Windows 跑 Clash（规则分流：国内 DIRECT = 家里住宅 IP，国外走节点）。WSL2 是 mirrored 网络，Clash 的 `127.0.0.1:1087` 在 WSL 内直接可用。
- **WSL 内直连出网会卡死**（Windows Clash TUN 的 fake-ip `198.18.x.x` 劫持 DNS，直连 fake-ip 超时）。所有出网必须走 `http://127.0.0.1:1087` 代理，容器内已配好。
- ECS 只做 frp 转发，不跑业务。家里出口 IP 变化不影响访问（走 frp）。
- Windows 需保持不休眠、WSL 开机自启（frpc/sshd/docker 均为 systemd enabled）。

## 登录服务器

```bash
ssh -p 2222 root@test-ecs.kekeyuyin.com
```

坑：本机若也开着 Clash fake-ip，域名会被解析成 `198.18.x.x` 导致连不上。用真实 IP 直连（ECS 固定公网 IP）：

```bash
# 真实 IP 可用 DoH 查：curl 'https://dns.alidns.com/resolve?name=test-ecs.kekeyuyin.com&type=A'
ssh -p 2222 -o HostKeyAlias='[test-ecs.kekeyuyin.com]:2222' root@121.40.66.234
```

`HostKeyAlias` 是为了命中 known_hosts 里已有的 `[域名]:2222` 主机键，避免 IP 形式的指纹告警。

## 服务与文件位置（服务器 /opt/rss/）

| 文件 | 内容 |
| --- | --- |
| `compose.yaml` | 七个服务，全 host 网络，restart unless-stopped |
| `.env`（600） | `PG_PASSWORD`、`ADMIN_PASSWORD`（Miniflux admin 密码）、`MEDIA_PROXY_PRIVATE_KEY` |
| `bili_cookie.env`（600） | `BILIBILI_COOKIE_<DedeUserID>`，b站登录 Cookie |
| `weibo_cookie.env`（600） | `WEIBO_COOKIES=<整串 cookie>`，微博登录 Cookie（RSSHub 原生支持，见「微博 Cookie 维护」） |
| `twitter_cookie.env`（600） | `TWITTER_AUTH_TOKEN=<auth_token>`，X/Twitter 登录 Cookie（RSSHub 原生支持，见「Twitter/X Cookie 维护」） |
| `feeds_rewritten.opml.xml` | 首次迁移用的 217 源 OPML（含已删的 10 个死源，可找回 URL） |
| `imgcache.conf` | nginx 前置缓存配置（`/proxy/` 磁盘缓存，`/feeds/` 静态 feed，其余透传） |
| `img_warm.py` / `img_warm.cron` | 新文章图片预热脚本与 crontab（每 10 分钟） |
| `img_warm.state` / `img_warm.log` | 预热游标（unix 秒）与运行日志 |
| `bili_doc_new.py` / `bili_doc_new.log` | b站纪录片上新 feed 生成脚本与日志（222 号源；2026-12-22 起由 feedgen 按需触发，*/10 cron 已删） |
| `bili_doc_new.state` / `bili_doc_new.log` | 上新去重状态（ss 链接→首见 unix 秒，保 500 条）与运行日志 |
| `bbc_zhongwen_simp.py` / `bbc_zhongwen_simp.log` | BBC 中文繁转简 feed 生成脚本与日志（238 号源；2026-12-22 起由 feedgen 按需触发，*/10 cron 已删） |
| `feedgen_server.py` | 自制 feed 按需生成服务（compose `feedgen`，127.0.0.1:8090）：Miniflux 轮询时现场跑 bbc/bili 生成脚本，TTL 300s 防抖+并发锁+失败回旧文件（见「自制 feed 按需生成」节） |
| `bbc_trim.sh` / `bbc_trim_content.py` / `bbc_trim.log` | BBC 摘要安全网（每小时 :20）：只扫纯文本 <300 条目，fetch-content 重写+抬 changed_at；稳态零写入（2026-12-22 重写，见「BBC 中文简体」节） |
| `fulltext_backfill.py` / `fulltext_backfill.log` | 博客聚合三源（240/241/242）存量全文回填脚本与日志（2026-12-08 一次性跑完：299 更新/39 失败/19 跳过） |
| `fulltext_fallback.py` / `.sh` / `.cron` / `.state` / `.sql` / `.log` | 聚合源全文兜底（每 30 分钟 cron）：对摘要特征条目走 wp-json REST / 原页 extract 补全文，psql 落库+抬 changed_at；state 记不可修条目防重试 |
| `rfi_backfill.py` / `rfi_backfill.log` / `rfi_backfill_ids.txt` | RFI 239 号源存量全文回填脚本、日志与已更新 id 清单（2026-12-09 一次性跑完：66/66 更新，ids 供抬 changed_at 用） |
| `fulltext_first.py` / `.sql` / `.log` | 全文优先政策落地（2026-12-22 一次性）：文本源试抓→开 crawler→存量回填，见「全文优先」节 |
| `author_fill_trigger.sql` | entries 行级触发器（2026-12-18，只清不填）：入库 RSSHub 占位邮箱就地清成空，显示由客户端兜底订阅标题；restore_config.sh 导入三表后重放（见「作者兜底」小节） |
| `vendor/opencc/` | 纯 Python 繁转简库（opencc-python-reimplemented wheel 解包 vendored，服务器无 pip，脚本 sys.path 引用） |
| `feeds/` | 脚本生成的静态 feed（nginx `/feeds/` 出服，imgcache 容器挂载 `./feeds:/usr/share/nginx/feeds:ro`） |
| `patches/` | RSSHub 路由补丁（compose 单文件只读挂载覆盖 dist chunk）：douyin-user（登录/多图/实况/作者）、jandan-section（mw600 缺档按存在性换档 + 热榜树洞过滤）、bilibili-video（完整简介+空间源视频地址链接）；镜像升级 hash 变要重打 |
| `qr_login_server.py` / `qr_login_secret`（600） / `qrlogin/Dockerfile` | 三平台扫码续期服务（compose `qrlogin`，127.0.0.1:8091，见「扫码续期」节）；secret 是 URL 密钥，泄漏=任何人可发起换 cookie 流程，别外传 |

| 服务 | 镜像 | 监听（仅回环） | 用途 |
| --- | --- | --- | --- |
| imgcache | `nginx:alpine` | 127.0.0.1:8080 | 前置反代 + 图片磁盘缓存（volume `imgcache`） |
| miniflux | `miniflux/miniflux:latest` | 127.0.0.1:8082 | 聚合采集 + 自带阅读 UI/API |
| rsshub | `diygod/rsshub:chromium-bundled` | 127.0.0.1:1200 | 把 b站/微博等网页转成 RSS |
| postgres | `postgres:16-alpine` | 127.0.0.1:5432 | Miniflux 数据（volume `pgdata`） |
| redis | `redis:7-alpine` | 127.0.0.1:6379 | RSSHub 缓存（不持久化） |
| feedgen | `python:3-alpine` | 127.0.0.1:8090 | 自制 feed 按需生成（222/238 号源） |
| qrlogin | `rss-qrlogin:latest`（本地构建 python3.12-slim + playwright chromium + segno） | 127.0.0.1:8091 | 三平台扫码续期（见「扫码续期」节） |

**Miniflux 网页**：`https://rsshub-miniflux.afreto.top`（beijing Caddy 443→frp 转回家；2026-12-31 起，旧 `http://121.40.66.234:18080` 已废）或家里局域网 `http://192.168.31.122:8080`（WSL mirrored，Windows/局域网设备可直达）。账号 `admin`，密码看 `.env`。

关键环境变量（完整见 compose.yaml）：

- Miniflux：`HTTP_PROXY/HTTPS_PROXY=http://127.0.0.1:1087`（出网走 Clash）；`FETCHER_ALLOW_PRIVATE_NETWORKS=1`（允许抓 127.0.0.1 的 RSSHub，默认拒绝私网）；轮询调度见「轮询调度与风控」节（2026-12-24 起自适应，非固定 60 分钟）；**`BASE_URL=https://rsshub-miniflux.afreto.top` 必须显式配**（2026-12-06 修，2026-12-31 随域名收敛更新）：Miniflux 默认 `MEDIA_PROXY_MODE=http-only` 会把 http 图片（b站图全是 http）在 **API 读取时**改写成 `BASE_URL/proxy/<HMAC>/<base64原址>`，BASE_URL 缺省 `http://localhost` → App 端图片全部指向设备自身而加载失败（895 篇 bilibili 文章踩中）。注意环境变量名是 `BASE_URL` 不是 `ROOT_URL`（源码内部字段才叫 rootURL）；库里存的是原始直链，改 BASE_URL 对全部旧文即时生效，**无需改库内容**；但客户端镜像已存旧 localhost URL 且 changed_at 不变不会重拉，需 `UPDATE entries SET changed_at=now() WHERE content ~ '(src|poster)="http://'` 抬一遍让增量同步重拉。
- **`MEDIA_PROXY_PRIVATE_KEY` 必须显式配固定值**（2026-12-07 修，「旧文图片老是加载失败」根因）：不配时 Miniflux **每次进程启动随机生成 16 字节签名密钥**（internal/config/parser.go），proxy URL 的 HMAC 用它签——服务器一重启，App 本地缓存的全部旧 proxy URL 签名校验失败回 **403 Access Forbidden**（原图直连 200，图床没问题）；增量同步 changed_at 不变不重拉，旧文永不自愈。修法：`.env` 加固定随机 hex（`openssl rand -hex 32`，凭据只存服务器）+ compose 传 `MEDIA_PROXY_PRIVATE_KEY: ${MEDIA_PROXY_PRIVATE_KEY}`，重启后跑上面同款抬 changed_at 的 SQL 让全部设备重拉（694 篇踩中）。诊断特征：API 现拉同一篇对比 img src，base64 原址相同而 digest 不同 = 密钥换了；修好后重启进程 digest 不变。
- Miniflux 抓取超时与失败重试（2026-12-06 补，修 47 个 RSSHub 源停摆）：`HTTP_CLIENT_TIMEOUT="60"`（默认 20 秒；RSSHub 冷缓存/b站风控回退 chromium 渲染时单路由实测 37–59s，超 20s Miniflux 即断开报 `context deadline exceeded`，而 RSSHub 侧日志是 200——看着像网络不通实际是超时）；`POLLING_PARSING_ERROR_LIMIT="0"`（默认 3：**连续失败 3 次就把该源踢出轮询**，RSSHub 恢复后也不自愈，管理页红徽标冻结在旧错误；0 = 无限重试，源码语义已核实）。已停摆的源改完配置还要手动刷新一次才回队列（单源 `PUT /v1/feeds/<id>/refresh` 不受 errorLimit 限制，批量循环调用即可；「刷新全部」API 受 errorLimit 限制救不回它们）。
- RSSHub：`PROXY_URI=http://127.0.0.1:1087`；`CACHE_TYPE=redis` + `REDIS_URL`；**镜像必须用 `chromium-bundled`**（b站 API 被风控 412 时要回退真浏览器渲染，普通版没有浏览器会 503）。
- **`MEDIA_PROXY_MODE=all`（2026-12-07 起）**：所有图片（http+https）在 API 读取时改写成 proxy URL，配合 nginx 磁盘缓存实现「云端抓一次、多端秒开」。改 mode 或密钥后旧文不会自动重拉，需抬 changed_at（本次执行 `UPDATE entries SET changed_at=now() WHERE created_at > now() - interval '90 days' AND content ~ '<img'`，2573 篇，与 App 本地 90 天保留窗对齐）。
- **文章最长保存 180 天（2026-12-09 拍板）**：`CLEANUP_ARCHIVE_READ_DAYS="180"` + `CLEANUP_ARCHIVE_UNREAD_DAYS="180"` 显式配置（此前无显式配置走 Miniflux 默认：已读 60 天删、未读 180 天删；现统一已读未读都 180 天）。清理语义（2.3.6 源码 `storage.ArchiveEntries` 核实）：按 `status + created_at < now() - interval` 删，判据是**服务器入库时间**（=App 侧 fetchedAt 计时起点，非发布时间）；**starred（收藏中）与已分享条目豁免不删**；删除记 tombstone 不会被重新抓回；每 24h 一轮（`CLEANUP_FREQUENCY_HOURS` 默认）、每轮每状态最多 10000 行（`CLEANUP_ARCHIVE_BATCH_SIZE` 默认）。App 本地缓存自 2026-12-28 起同为 180 天（原 90 天），服务器 180 天是权威保留上限。改配置后 `docker compose up -d miniflux` 重建容器生效（备份 `compose.yaml.bak-20261209`）。

## 轮询调度与风控（2026-12-24，用户拍板：自适应轮询 + 打散相位 + 降并发 + 多账号 Cookie 轮换，冷门源延迟上限 24h）

起因：订阅源涨到 203 个（bilibili 104 / douyin 51 / weibo 23 / 其它 25），担心高频轮询被源站风控标记。实查旧配置的暴露面：默认 `round_robin` 调度 = **所有源固定 60 分钟**，`next_check_at` 聚簇成每小时一波 ~90 源的齐射（worker 池默认 **16** 并发，非 5），全天候恒定节律，且近 7 天 104 个 B站源里 72 个零发文却照样每天被查 24 次——纯暴露面零收益。

**自适应调度（核心）**：`POLLING_SCHEDULER=entry_frequency`。每源间隔 = `7天 ÷ 虚拟周发文数`，钳在 `[MIN_INTERVAL, MAX_INTERVAL]`；虚拟周发文数按近 7 天条目平均间隔推算（`storage.WeeklyFeedEntryCount`，0/1 条记 0）。**发文多的源自动保持快、冷源自动降频、零发文源降到上限**。配置（compose miniflux environment，单位均为分钟）：

| 变量 | 值 | 作用 |
| --- | --- | --- |
| `POLLING_SCHEDULER` | `entry_frequency` | 自适应（原默认 round_robin 固定间隔） |
| `SCHEDULER_ENTRY_FREQUENCY_MIN_INTERVAL` | `60` | 热门源最快 1h（新闻源不受影响） |
| `SCHEDULER_ENTRY_FREQUENCY_MAX_INTERVAL` | `1440` | 冷门/零发文源最长 24h（用户拍板） |
| `POLLING_FREQUENCY` | `5` | 调度 tick 5 分钟（到期源 5 分钟内被拾取，配合 per-host 限速 drain） |
| `POLLING_LIMIT_PER_HOST` | `3` | 每批每主机最多 3 源（所有 RSSHub 源同属 `127.0.0.1:1200` 一个桶）→ RSSHub 抓取上限 36/h，消齐射 |
| `WORKER_POOL_SIZE` | `4` | 全局并发 16→4 |

实测投影（按库内真实虚拟周发文数）：源站请求 **4872 → ~353 次/天（-92.8%）**；bilibili 2496→110、douyin 1224→57、weibo 552→66、其它 600→120。RSSHub 稳态需求 ~11.3/h，per-host 容量 36/h（3.2× 余量），不会饿死。**代价**：冷门博主新内容最长延迟 24h（热门源自动加快）；想立刻看某源用 Miniflux 网页手动刷新。附带红利：失败源周发文=0 也自动降到 24h，不再每小时空打。Miniflux 原生尊重 429 `Retry-After` / RSS TTL / Cache-Control 退避（`ScheduleNextCheck` 取 max）。

**打散相位**：切换当日一次性 `UPDATE feeds SET next_check_at = now() + random()*interval '60 minutes'`（203 源），消掉初始齐射；自适应后各源间隔不同，相位自然持续解耦。per-host 限速在过渡期把初始聚簇按 36/h 逐步 drain（约数小时清完，属一次性）。

**多账号 Cookie 轮换**（建议用专门小号做采集，别拿日常主号扛，封了不伤主号）：
- **B站**：RSSHub 原生支持——`getCookie` 每请求从所有 `BILIBILI_COOKIE_<uid>` 里**随机选一个**（源码 `Math.random` 核实）。加小号 = 往 `/opt/rss/bili_cookie.env` 追加一行 `BILIBILI_COOKIE_<小号uid>=<整串cookie>`，`docker compose up -d rsshub` 即生效（env_file 变更 restart 不重读）。当前 2 个账号（7583257 + 3747602602396691，2026-12-24）。
- **抖音**：补丁 `douyin-user-*.mjs` 原只读单个 `douyin.cookie`；2026-12-24 改为**多 cookie 随机轮换**，分隔符 **`|||`**（不能用逗号——现网 DOUYIN_COOKIE 值本身就含逗号，会被切碎）。加小号 = 把 `/opt/rss/douyin_cookie.env` 的 `DOUYIN_COOKIE=` 值改成 `第一串|||第二串`，restart rsshub。单 cookie（无 `|||`）行为不变。补丁备份 `.bak-20261224`，镜像升级 hash 变要重打。
- **微博**：补丁 `weibo-utils-*.mjs` 的 `getCookies` 原直接返回整串 `WEIBO_COOKIES`；2026-12-24 改为**多 cookie 随机轮换**（与抖音同款），分隔符 **`|||`**。加小号 = 把 `/opt/rss/weibo_cookie.env` 的 `WEIBO_COOKIES=` 值改成 `第一串|||第二串`，restart rsshub。单 cookie（无 `|||`）行为不变（空/单串回落原值）。补丁备份 `.bak-20261224`，镜像升级 hash 变要重打。
- **三平台 2026-12-24 起各 2 账号轮换生效**（B站原生 / 抖音+微博补丁；小号 cookie 由用户提供、已落 env）。**微博小号 cookie 必须从 m.weibo.cn 域导出**（weibo.com 域的 SUB 在 m.weibo.cn 验出 login=false，实测；特征字段 `MLOGIN=1`/`_T_WM`/`mweibo_short_token`）。**填号流程 = 先验后合**：先 `GET m.weibo.cn/api/config`（带该 cookie + 移动 UA + X-Requested-With）验 `data.login==true` 再拼 `|||` 入池——坏号进池会让随机轮换一半请求 503（Cookies expired），比单号还糟；发现坏号立即回滚单号。env 值完整性验证用**容器内 `printenv` 长度**，别用 `docker compose config` 输出（YAML 折叠特殊字符会误判截断）；env_file 是裸 `KEY=VALUE`，别加引号包裹。
- **账号分层（别混）**：服务器 env 里的 cookie 只用于**采集拉列表**（轮换、可无会员）；**看视频画质**由 App 内登录的主号（`bili.sessdata`/`weibo.cookie`，会员号）决定，App 播放只读 App 自己的登录、永不碰服务器 cookie。故采集挂无会员小号**不影响视频画质**。主号别放进服务器轮换池，保持干净只干低频真人播放；抖音 App 无登录（播放走 feed 直链），只有服务器采集这一层。
- 凭证只存服务器 env 文件（600），不入 git、不经聊天传递。

**Cookie 健康检查**（2026-12-24，用户同意定时：搭现有 cron 车每天查一次；**运维脚本语言统一 Python，用户明确偏好，别再用 node/JS 写**）：`/opt/rss/cookie_health.py`（纯标准库，`python:3-alpine` 跑），由 `fulltext_fallback.sh`（*/30 cron）调用，脚本内 `_lastRun` 20h 闸门实现「每天一次」。逐号探测：B站 `nav` API `data.isLogin` / 微博 `m.weibo.cn/api/config` `data.login`（登录态权威）；到期天数 B站 SESSDATA 第二段 `%2C<10位秒>%2C`、微博 ALF（去 `02_` 前缀）、**抖音 sid_guard = 第二段登录时刻 + 第三段 max-age**（第二段单独是登录时刻不是到期，首版据此误报过 -17 天）；抖音 profile/self 需签名不可匿名判登录，以天数为准。**登录态失效或剩余 ≤7 天 = 异常**，处理：B站/微博重扫码导出（微博必须 m.weibo.cn 域）、抖音重登录导出，按「先验后合」替换 env 对应段。**报警载体 = 往微博源 3139784387 插「[cookie提醒]」unread 条目**（直接 SQL INSERT，`published_at/created_at/changed_at` 都要显式 now()——published_at NOT NULL 无默认；`changed_at=now()` 保证 App 增量拉到），wrapper 把脚本写的 `cookie_health_alert.sql` 灌 psql 后删文件。去重两层：state 每 key 24h 不重复写 + SQL `hash=title@YYYY-MM-DD` `ON CONFLICT DO NOTHING`（f-string 里 `@{day}` 别写成 JS 习惯的 `@${day}`，会多出字面 `$` 破坏防重，实踩）。state=`cookie_health.state`，日志 `cookie_health.log`。**B站死号不会红徽标**：动态游客可抓，SESSDATA 名义未到期但服务端已作废（7583257 实例：剩 57 天但 isLogin=false），只有健康检查能发现。

**B站 Cookie 自动续期**（2026-12-24，用户拍板做；协议真源 = pskdje/bilibili-API-collect fork 的 docs/login/cookie_refresh.md，原仓库已 archived）：`/opt/rss/bili_cookie_refresh.py`（依赖 cryptography 做 RSA-OAEP(SHA-256)，跑在**本地自建镜像 `rss-python:3-alpine`**——python:3-alpine + pip cryptography 一次构建，日常零外网依赖），同一 cron 车、独立 20h 闸门。五步：`cookie/info` 查 `data.refresh`（false 就 skip，B站 cookie 不主动过期、只在浏览器触发刷新链时才轮换）→ RSA 加密 `refresh_<毫秒ts>` 得 CorrespondPath → GET `www.bilibili.com/correspond/1/<path>` 抽 `<div id="1-name">` 的 refresh_csrf → POST `passport…/web/cookie/refresh`（csrf=旧 bili_jct + refresh_csrf + source=main_web + refresh_token）收 set-cookie 新五件套 + `data.refresh_token` 新 token → POST `confirm/refresh`（新 cookie 的 csrf + **旧** token）作废旧 token。新 cookie 原位替换 env 该行、新 token 写 `bili_refresh_tokens.json`（600，不入 git）、写 `.applied` 标志 → wrapper `docker compose up -d rsshub` 重建容器生效（env_file 变更 restart 不重读）。**refresh_token = 浏览器 F12 → Application → Local Storage → bilibili.com → `ac_time_value` 字段**（不叫 refresh_token）；无 token 的号 skip 不刷新。**只要浏览器不再打开 B站（或删掉 ac_time_value），cookie 在真失效前不变**——采集号 cookie 导出后别再用那个浏览器登录态刷 B站页面，否则 token 被浏览器轮换、脚本里的旧 token 失配（86095）。

**扫码续期服务（三平台，2026-12-24 用户拍板「微博+抖音都做」「b站一起」，抖音用无头浏览器）**：微博/抖音**无滑动续期**（实测只轮换 XSRF/short_token 等短命令牌，SUB/ALF/sid_guard 不延长；B站有 refresh_token 自动续期见上条），到期只能重新登录。`/opt/rss/qr_login_server.py`（compose `qrlogin`，镜像 `rss-qrlogin:latest` = python3.12-slim + playwright 1.49.1 chromium + segno，`docker compose build qrlogin` 构建）监听 127.0.0.1:8091，nginx `location /renew/` 代理（`imgcache.conf`，proxy_read_timeout 120s），公网入口 `https://rsshub-miniflux.afreto.top/renew/<secret>/`（**域名墙：用户拍板对外链接一律用域名不用裸 IP；Miniflux 域名 2026-12-31 由 wall.afreto.top 改为 rsshub-miniflux.afreto.top**，CNAME→beijing-light.afreto.top，经 beijing Caddy 443→frp 18080→nginx /renew/→qrlogin；secret 在 `qr_login_secret`，600，URL 即凭证；错密钥 404）。**全部跑在家里 thunderbot，出网=住宅 IP 与采集同出口**，ECS 只 frp 转发。首页列三平台全部账号剩余天数+续期链接；`/login/<plat>/<acct>` 页 meta refresh 3s 驱动状态机（**零后台定时器**，闲置 120s 回收会话，错误 15s 退避，过期自动换新码）；`/qr/<plat>/<acct>.png` 出码。账号键：bili=DedeUserID、weibo/douyin=池内序号（号N→N）。协议：B站 `passport…/web/qrcode/generate`+`poll`（poll 成功响应 Set-Cookie 直接给全套登录 cookie + data.refresh_token 顺带更新 tokens json；QR 用 segno 自渲染）；微博 `login.sina.com.cn/sso/qrcode/image|check?entry=miniblog`（**必须 Referer `https://passport.weibo.cn/signin/login?entry=miniblog`**，无 Referer 403；QR 是 sina 渲染好的 PNG 直取）→ 成功 data.alt 走 login.php crossdomain 换票（双 jar，**两个 jar 都要真验 config、weibo.cn 域失败回落 merged**，App weibo_login.dart 同款协议；2026-12-25 修首版「只验 cn jar 不回落」——扫码成功却报「新cookie config 验证未通过」，同时补 login.php `returntype=TEXT` 与跟跳移动 UA 对齐 App，逐 jar 验证结果打日志只记 cookie 名不记值）；抖音现行扫码协议要 a_bogus+msToken+签名+P-256 ticket-guard 且 SDK 版本轮换，**放弃硬移植，改按需无头浏览器**：打开 sso.douyin.com/get_qrcode 登录 SPA、截 QR 元素、context.cookies 出现 sessionid 即成功（playwright sync API 绑定创建线程 → DouyinFlow 专属 worker 线程 + queue 命令模式；首访启浏览器 ~10s）。**身份校验防扫错号**：bili DedeUserID / weibo config uid / douyin uid_tt 必须与池内原账号一致，扫错号拒绝并换新码。**例外（2026-12-25）：被续期的旧 cookie 已死时 config 拿不到原 uid，自动比对无从谈起**——微博此时进 `confirm` 态：页面显示新登录 uid + 「✔ 确认是号N 本人，写入 cookie」（GET `/confirm/<plat>/<acct>` 才真正写 env）+ 「✘ 扫错了，重新出码」（`/reset/…` 清会话 302 回出码页），confirm 态闲置回收放宽到 600s（其余态仍 120s）；旧 cookie 活着时仍走原自动拒绝路径。成功原位替换 env 对应行/段（备份 `.bak-qr-<ts>`）+ touch `bili_cookie_refresh.applied` → 复用 wrapper */30 cron `up -d rsshub`，**最迟 30 分钟生效**；B站合并保留旧 buvid3/buvid4/b_nut/buvid_fp/_uuid（设备指纹连续性）。cookie_health.py 报警正文带「📱 点我扫码续期」深链（读 secret 拼 URL，secret 缺失则不带）。运维：`docker compose restart qrlogin`、日志 `docker logs rss-qrlogin-1`；playwright 升级需重 build 并复验抖音 QR 选择器（img[src^='data:image'] / canvas / .qrcode-img img / #qrcode img 依次试，找不到时整页截图兜底可 GET /qr 取回排查）。

**采集出口本来就是住宅 IP**（2026-12-24 评估实锤，此前「全走 ECS 机房 IP」判断错误）：Miniflux/RSSHub 都跑在家里 thunderbot，出网走家里 Clash（`PROXY_URI/HTTP_PROXY=127.0.0.1:1087`），B站/抖音/微博命中「全球直连」（DIRECT）或 GEOIP,CN 规则 → 出口 = 家里电信住宅 IP（B站 zone API 回显 116.231.x.x 上海电信实证）；ECS 只做 frp 转发不在采集链路上。住宅 IP 出口无需任何改造。附带发现：经 Clash CONNECT 隧道访问 `api.bilibili.com/x/web-interface/zone` 回 412 而直连 200（疑 DNS 解析到不同边缘节点的风控差异），RSSHub 实际抓取一直正常，无需处理。

**未做（用户未选）**：B站聚合关注流（`bilibili-followings-dynamic` 路由可以把 104 源收敛成 1 请求/轮，行为像真人刷关注页，但需采集小号关注全部 UP + feedgen 拆回 per-UP feed，工程量大；抖音镜像无关注流路由）。客户端图片竞速/视频探测/预下载限速本轮不动。

## 图片代理与磁盘缓存（2026-12-07）

链路：**App → frp 18080 / 局域网 8080 → nginx imgcache（8080）→ Miniflux（8082）→ Clash → 源站**。对外地址/端口全不变，frpc 不用改；nginx 只缓存 `/proxy/` 路径，API 与网页透传。

- nginx（`imgcache.conf`）：`proxy_cache_valid 200 90d`、`inactive=90d`、`max_size=30g`（占满淘汰最久未用），`proxy_ignore_headers Cache-Control Expires`（否则 Miniflux 的 72h 头会把缓存压到 72h）；`proxy_cache_lock` 合并并发同图请求；`proxy_cache_use_stale` 源站抖动时供旧图；清掉客户端 `If-None-Match`（Miniflux 见到它直接回 304 不抓图，会毒化缓存）。响应带 `X-Cache-Status` 头可看 HIT/MISS/EXPIRED。**变体归一三件套：`proxy_set_header Accept-Encoding ""` + `proxy_ignore_headers … Vary` + `proxy_hide_header Vary`**（2026-12-07 修「预热过但 App 首开仍 MISS」）：Miniflux 代理响应带 `Vary: Accept-Encoding`，nginx 按**客户端请求头**分变体存缓存——Dart HttpClient 默认发 `Accept-Encoding: gzip`、预热脚本/curl 默认不带，两边各存各的变体永不互相命中（实测同图无 AE 请求 MISS、带 gzip 请求 HIT）。**停分变体靠 `proxy_ignore_headers Vary`；`proxy_hide_header Vary` 只是不给客户端看响应头，缓存照分变体**（实测只 hide 时每个新 AE 形态仍各 MISS 一次，ignore 后首抓一次、compress/`*`/q 值等全新形态全部立即 HIT）；上游 AE 置空保证缓存 body 恒为未压缩，单一变体才能安全服务所有客户端。改完清一次旧变体缓存（`rm -rf /var/cache/nginx/img/*`，可再生）并把 state 回拨重预热近期窗口；reload 是优雅换代会留旧 worker 按旧配置服务，验证前 `docker restart rss-imgcache-1` 才确定性。「首开慢」排查顺序：curl 带 `Accept-Encoding: gzip` 看 X-Cache-Status → MISS 再查预热日志是否卡游标；冷 MISS 现抓实测可达 20+s（Clash 节点抖动），HIT 恒 0.1s 级。
- 预热：cron 每 10 分钟 `docker run --rm --network host -v /opt/rss:/opt/rss python:3-alpine python /opt/rss/img_warm.py`（flock 防重叠），按 changed_at 增量扫新文章、GET 其 proxy URL 落缓存；单轮上限 3000 图；日志 `img_warm.log`（`done, since, next, warmed, fail`）。**游标必须能跨过「同刻大簇」**（2026-12-07 修「预热卡死、新文章首开全 MISS」）：批量 `UPDATE entries SET changed_at=now()` 会让几千篇文章共享同一亚秒时刻（本次 2480 篇、3000+ 图），API `changed_after` 是 **>=** 语义、脚本游标取整成秒——旧版写回截断后的 maxChanged，游标永远停在簇的秒上，每 10 分钟重扫同一批 3000 图、簇后新文章永不预热（特征：日志连续多轮 since==maxChanged 且 warmed 相同）。现契约：扫尽 → 写 `maxChanged+1`；首页满 100 条且全部仍落在边界秒（簇比单页大）→ 写 `since+1` 跳簇（簇尾未扫到的图放弃预热、首开现抓）；中途撞 3000 上限 → 写 `maxChanged`（边界秒重叠重拉、幂等）。
- **坑① UA 透传**：Miniflux 代理把客户端请求的 User-Agent 原样转发给源站，Cloudflare 图床（煎蛋镜像 img.toto.im / img.wangmoyu.com）**拒绝空 UA / python-urllib 等非浏览器 UA 回 403**（浏览器 UA 与 Miniflux 自身 UA 放行，已实测）。预热脚本必须带浏览器 UA；App 的 Dart HttpClient 不带 UA → Miniflux 用自身 UA → 放行；web 端浏览器 UA 同样放行。
- **坑② crontab 文件必须尾换行**，否则 `crontab` 报 `missing newline before EOF` 拒装。
- **坑③ API 的 `changed_at` 是 ISO 字符串**（不是 unix 秒，`changed_after` 入参才是秒），预热脚本解析用 `datetime.fromisoformat`。
- **坑④ 容器时区 = UTC，日志时间戳会「假停摆」（2026-12-17 实查）**：python:3-alpine 无 /etc/localtime/tzdata，`time.strftime`（localtime）打出 **UTC**——比北京时间慢 8 小时，午后看日志末尾像停在清晨、误判 cron/VM 挂死（当次排查 40 分钟，journal 里 CRON 每 10 分钟都在跑、`docker exec miniflux date -u` 与墙钟换算一致才戳穿）。修法已落：root crontab 四条 docker run 全部加 `-e TZ=Asia/Shanghai`（改前备份 /tmp/cron.bak-tz），update_mirror.py 的 log() 显式 `time.localtime()`（.bak-tz 备份）；bili_doc_new/bbc 本就用 `timezone.utc` 带 Z 后缀属明确 UTC 不算坑。**排查日志停摆先看时间戳时区，再怀疑 cron/docker/休眠**；`timedatectl` 的 RTC 行也是 UTC，别拿它当宿主时钟错的证据。
- 客户端（1.0.43；1.0.108 改三档「图片加载」）：设置 → 阅读 → 「图片加载」下拉（settings 键 `image.loadMode` = direct/proxy/race，默认 race；旧 bool 键 `image.proxyEnabled` 仅迁移读取：'false'→direct、其余→race）。**race（默认）= 所有图床直连优先 + 服务器缓存竞速**：先连源站图床（proxy URL 解码原址），失败立即回落服务器缓存；超过「竞速等待」秒数（settings 键 `image.hedgeSeconds`，默认 2、滑条 1~10 clamp）未出首帧再并行拉缓存，谁先出图用谁（护盾机制沿用 1.0.104 微博先例，推广到全部图床；服务端 MEDIA_PROXY_MODE=all + cron 预热照旧，懒缓存由竞速/兜底流量自然填充）。direct = 纯直连不经服务器；proxy = 缓存优先、失败兜底直连（旧默认行为）。web 端 race 档按 proxy 加载（kIsWeb 无护盾，浏览器 CORS/禁改头）。代理失败自动兜底直连原图 + 煎蛋换尺寸变体（[lib/ui/image_fallback.dart](../lib/ui/image_fallback.dart) 解 `/proxy/<digest>/<base64原址>`），离线看缓存文章时图也能从源站加载。**srcset 分档（1.0.92，2026-12-08 拍板：frp 公网实测仅 ~0.6MB/s，5.2MB 原图缓存 HIT 也要 8~10s）**：正文单图/轮播页取 srcset 里 ≥1200w 的最小档、轮播与画廊缩略图条取 ≥168w 的最小档（通常 400），画廊大图与右键/长按菜单（打开/复制/另存为）、Cmd/Ctrl+点击仍用 src 原图；无 w 描述符或无 srcset 的源三档同 src 不受影响（[lib/ui/reader.dart](../lib/ui/reader.dart) `pickSrcsetUrl`，守卫 test/image_layout_test.dart）。**服务器把 src 与 srcset 都重写成 proxy URL（本地库实测），所以各档变体都能解码出直连原址参与竞速**。
- 缓存 volume `imgcache` 可再生，备份可跳过；`docker exec rss-imgcache-1 du -sh /var/cache/nginx/img` 看占用。

## 出网与 Docker 的坑

- **容器日志无 rotation 会被失败 SQL 撑爆（2026-12-17 实查，29G 先例）**：docker 默认 json-file 不限量。bbc_trim 经 Miniflux API 读内容时 `MEDIA_PROXY_MODE=all` 读取期改写把已 proxy 的图 URL 再包一层 base64，逐小时嵌套膨胀 → UPDATE 涨到 ~1GB → PG `invalid memory alloc request size 1073741824` 把整条语句 dump 进日志，12-11→12-15 每小时一次累计 29G（条目清理后自愈，日志垃圾留存）。**教训：脚本写回 DB 的内容绝不能再经 API 读取期代理改写回喂**（写库用原始 URL，proxy 改写只发生在客户端读取时）。已落防护：**thunderbot 与 ECS 两台都有** `/etc/logrotate.d/docker-containers`（rotate 3 / daily / maxsize 200M / compress / copytruncate 不重启容器）+ cron 每小时 `logrotate -s /var/lib/logrotate/docker-containers.status ...`（ECS 2026-12-23 补，此前只有 thunderbot 有，ECS 已攒到 23G）；日志暴涨先 `du /var/lib/docker/containers/*/*-json.log` 定位容器。**ECS 22G 那次的根因不是本项目**：v2raya 的 xray `"loglevel":"info"` + access log 开着逐连接打行，且入站是公网开放代理被境外 IP 白蹭（4 月约 20G、12-19~20 两个 IP 75 万条连接），核心 12-20 `exit status 2` 崩溃后未自起（`restart=always` 只管容器不管核心）。已 truncate + rotation 兜住体积；**用户 2026-12-23 拍板 v2raya 的 access log / 入站鉴权 / 面板 2017 公网暴露三处都先不动**，别再自行改它的配置。

- **ECS `ip_forward=0` 会让所有 https 站点集体假死（2026-12-23 实证，12-17 已复发过一次）**：现象 = 本机/thunderbot 访 `webdav.kekeyuyin.com`、`tool.kekeyuyin.com` 全 `000` 超时，`nc` TCP 443 却能连、TLS Client Hello 后 `SSL_ERROR_SYSCALL`；而 Miniflux 18080、v2raya 面板 2017、SSH 全正常，服务端本体（dufs 容器、Caddy、loopback/内网 IP:443）也全 200。**根因 = 内核 `net.ipv4.ip_forward=0`**：80/443 是 **bridge 网络**容器（Caddy `couchdb-caddy-1`），入站要 DNAT→转发进容器，转发关闭后包被内核静默丢弃；18080/2017/frps 是 **host 网络**容器无需转发故不受影响——「只有 80/443 不通、其它端口全好」就是这个签名。判别三步（比猜 iptables 快得多）：① `tcpdump -ni eth0 'tcp dst port 443 and not src <内网IP>'` 看到 SYN 到达（**阿里云公网 IP 不在网卡上，过滤器别按公网 IP 排除自环，否则误判「包没到」**）；② `iptables -t nat -L DOCKER -n -v` 的 443 DNAT 计数**纹丝不动**、`TP_RULE` REDIRECT 也不涨 → 包根本没进 netfilter；③ `sysctl net.ipv4.ip_forward` = 0 即定案。急救 = `sysctl -w net.ipv4.ip_forward=1`，但**只治症状、必复发**。**真凶 = v2rayA 面板的「开启 IP 转发」开关存着 false**（2026-12-23 定案）：`/etc/v2raya/bolt.db` 里 `"ipforward":false`，而 v2rayA 源码 `service/server/service/connect.go` / `service/pre_run.go` 在**核心每次启动**时执行 `if setting.IpForward != ipforward.IsIpForwardOn() { ipforward.WriteIpForward(setting.IpForward) }`（`service/kernel/ipforward/ipforward_linux.go` 直写 `/proc/sys/net/ipv4/ip_forward`），把面板值强刷进内核。时间线实证：xray 12-20 崩溃 → 12-23 **13:35:28** 重启 → 那一刻写 0 → 80/443 全断（13:21 还成功 PUT 过包）。**`/etc/sysctl.d/99-docker-ip-forward.conf`（12-17 那次同故障的补救）治不了它**：开机 systemd-sysctl 应用 =1，随后 v2raya 核心启动又写回 0，顺序上永远它最后写，所以**重启也不是解药**。**根治 = 面板 `http://<ECS>:2017` → 设置 → 打开「开启 IP 转发」→ 保存**（`UpdateSetting` 立即写 1，持久化后核心每次启动改为写 1，同一机制反成自愈）。2026-12-23 用户已勾选，实证方式 = `docker restart v2raya` 走一遍冷启动，核心新 pid 起来后 `ip_forward` 仍为 1。**别再用 cron 轮询兜底**：查清真凶后 `*/5` 自愈 cron 与 `/opt/ensure_ip_forward.sh` 已删——有明确写入源就治源，定时任务只适用于天然周期性对账（温备/镜像核对/logrotate）。另注：**kill xray 核心后不会自起**（`restart=always` 只管容器不管核心），要恢复代理得 `docker restart v2raya`。**别误判成 v2raya 透明代理劫持**：`nat PREROUTING` 里 `TP_PRE` 排在 `DOCKER` 之前看着可疑，但 `TP_RULE` 私网段 RETURN 白名单已放行容器网段，本轮把 DOCKER 提前**完全无效**（已回滚，快照 `/root/iptables-backup-20261223-134913.rules`）。恢复验证：本机 https 200/0.03s、onenote 真实凭证 PROPFIND 207 且自动补同步成功、thunderbot `update_mirror` cron 一轮通过、温备手动一轮 rc=0。

- docker daemon 拉镜像也走 Clash（`/etc/systemd/system/docker.service.d/proxy.conf`）。
- **坑：经 Clash 拉大镜像可能整个卡死**（manifest 能取、blob 不动）。解法：在 mac 上 `docker pull --platform linux/amd64 <image>`，再管道传回家：

  ```bash
  docker save <image> | gzip -1 | ssh -p 2222 -o HostKeyAlias='[test-ecs.kekeyuyin.com]:2222' root@121.40.66.234 'gunzip | docker load'
  ```

- apt 同理走 Clash：`/etc/apt/apt.conf.d/95proxy-direct` 已改为全局代理（原配置强制 debian.org DIRECT 会超时）；debian 源已 http→https（节点重置明文 HTTP）。

## 添加新订阅源

### 路径 A：加进 Miniflux（现有聚合端）

网页操作：**订阅 → 添加订阅**，粘 URL 即可；网站自带 RSS 的甚至只填主页地址就能自动发现。

没有 RSS 的平台用 RSSHub 路由，**前缀必须是 `http://127.0.0.1:1200`**（这是 Miniflux 在服务器本机上的视角）。路由查 [docs.rsshub.app](https://docs.rsshub.app)。常用模板：

| 内容 | URL 模板 |
| --- | --- |
| b站 UP 主视频 | `http://127.0.0.1:1200/bilibili/user/video/<uid>` |
| b站 UP 主动态 | `http://127.0.0.1:1200/bilibili/user/dynamic/<uid>` |
| 微博博主 | `http://127.0.0.1:1200/weibo/user/<uid>` |
| YouTube 频道 | `http://127.0.0.1:1200/youtube/channel/<channelId>/embed=0`（**必须关 embed**，见下「YouTube 频道」节） |

b站新源自动带上 `bili_cookie.env` 里的 Cookie；微博新源自动带上 `WEIBO_COOKIES` 登录态（见「微博 Cookie 维护」），均无需其它配置。

脚本/批量方式（在服务器上，密码从 .env 读不落 shell 历史）：

```bash
. /opt/rss/.env
# 添加（category_id 用 GET /v1/categories 查）
curl -s -u "admin:$ADMIN_PASSWORD" -X POST -H 'Content-Type: application/json' \
  -d '{"feed_url":"http://127.0.0.1:1200/bilibili/user/video/299732210","category_id":1}' \
  http://127.0.0.1:8080/v1/feeds
# 立即刷新验证（204=成功；500 看 feeds 表 parsing_error_msg）
curl -s -u "admin:$ADMIN_PASSWORD" -X PUT http://127.0.0.1:8080/v1/feeds/<id>/refresh
```

新路由是否可用，先直接测 RSSHub（200 且有 `<item>` 才算通）：

```bash
curl -s --max-time 60 'http://127.0.0.1:1200/<路由>' | head -c 300
```

### 已实测可用的新闻源（2026-12-06）

RSSHub 路由（加 `http://127.0.0.1:1200` 前缀）：

| 路由 | 内容 | 备注 |
| --- | --- | --- |
| `thepaper/featured` | 澎湃·编辑精选 | |
| `zaobao/realtime/china` | 联合早报·中国实时 | |
| `wallstreetcn/news/global` | 华尔街见闻·全球 | |
| `readhub/topic` | Readhub 科技/商业每日话题 | 速览首选；默认只给 30 条，加 `?limit=50` 到单页上限（`limit=60` 起返回空），更早历史拿不到、靠刷新累积 |
| `jandan/top` | 煎蛋·热榜（4小时热门） | 图床走煎蛋自建镜像 `img.toto.im`/`img.wangmoyu.com`（都在 Cloudflare 上），镜像缺部分尺寸变体：toto.im 的 `orj360/` 对任何文件都 404、wangmoyu 个别图缺 `mw600/`（2026-12-06 实测）。1.0.23 起 App 加载失败自动兜底：换 mw600→large 重试，toto.im 再回退 wx1-4.sinaimg.cn 原图+Referer weibo.com（[lib/ui/image_fallback.dart](../lib/ui/image_fallback.dart)）——但兜底走直连图床，手机网络直连 Cloudflare 被重置时救不回（2026-12-07 23:05 用户报「和平星:」图失败：mw600.jpg 真 404 + 手机直连不通，双层叠加）。**2026-12-07 起服务器侧根治**：路由补丁按存在性换档（见下节「煎蛋路由补丁」），代理链路内解决、所有设备受益。排查注意：mac 走 Clash TUN 时 CDN 全通，404 与设备/网络无关，别误判成手机网络问题；家里 WSL 的「直连」探测被 Clash fake-ip/TUN 污染（连国内 sinaimg 对照都超时），国内直连结论要用 ECS 或真机视角 |
| `cls/telegraph` | 财联社电报 | 量大 |
| `infzm/2` | 南方周末·新闻 | 深度报道 |
| `yicai/brief` | 第一财经·简报 | |
| `gelonghui/live` | 格隆汇·直播 | 量大 |
| `sspai/index` | 少数派·首页推荐 | 官方 `https://sspai.com/feed` 只给 TL;DR 摘要+「查看全文」链接（2026-12-07 实测 171~318 字符），此路由同源全文（条目 10/10 重合、频道名同为「少数派」），213 号源已换此路由。坑①：官方 feed 部分文章 URL 是 `prime/story/<slug>`、RSSHub 是 `post/<id>`，无 guid 时 Miniflux 哈希回退不同 → 换源刷新产生重复条目（已在服务器合并到旧已读条目）；坑②：**Miniflux 刷新原位更新内容不抬 changed_at**（只有 status/starred 操作抬），已拉过旧内容的设备增量同步永远看不到新内容——换源后需 `UPDATE entries SET changed_at=now() WHERE feed_id=<id> AND length(content)>1000` 抬一遍（2026-12-07 已对 213 执行）；窗口外旧摘要用 App 阅读页「获取全文」按钮补 |
| `sspai/tag/本周看什么` | 少数派·本周看什么（每周影视推荐栏目） | 该栏目在少数派**无 column/series 实体**（文章 API `article_column`/`series` 均空），官方往期入口就是标签页，走 tag 路由订阅。与 index 同款逐篇取 body 全文管线（50 条冷缓存首拉 ~19s，Miniflux 60s 超时内）；50 条里混 4 篇同标签关联文章（书单/影科普及），标签页本身含这些、无法精确剔除。2026-12-08 加为 230 号源（杂货铺）；旧 213 号首页推荐源此时已不在 feed 列表（已被删），无跨源重复顾虑 |
| `ithome/tag/xiaomi` | IT之家·小米标签 | 2026-12-08 加为 234 号源（news）。**app「小米」tab 是多标签聚合**：只挂「小米汽车」标签的文章（如高管入职、Ultra 年度之夜）不在 xiaomi 标签页里，需配 `ithome/tag/xiaomiqiche`（235 号源）补齐，两标签实测零重叠。**部署版 RSSHub 路由参数含非 ASCII（中文标签名/空格）直接回欢迎页**（`/ithome/tag/小米汽车` 与 `%E5…` 编码都试过，本机 1200 同样），必须用官网英文 slug：`www.ithome.com/tag/<slug>` 301 到 `/tags/<中文>/` 即存在（xiaomi→小米、xiaomiqiche→小米汽车、su7→SU7，逐个探测），路由 handler 的 got 跟随 301 正常取页 |
| `nhk/news/zh` | NHK WORLD-JAPAN·中文简体新闻 | 官网无原生 RSS（新闻页是 JS 空壳、无 alternate link），路由走 api.nhkworld.jp outline+逐篇 detail 全文（无截断标记，篇均 ~400 字是该源固有短讯风格，无需 crawler）；71 条、冷缓存首拉 ~18s（60s 超时内）。繁体用 `zt`。2026-12-08 加为 237 号源（news）。**日期行作者**（2026-12-18 用户拍板「服务器按源补 author」）：路由 item 不设 author → Miniflux 兜底 feed 级 RSSHub 默认联系邮箱 `contact@rsshub.app (RSSHub)` 被 App 原样显示；补丁 `/opt/rss/patches/nhk-news-CMVoWd7I.mjs` 在 item map 加 author 字段、值 `NHK WORLD-JAPAN`（输出 dc:creator，Miniflux 认；镜像升级后 hash 变要重打），compose 单文件挂载先例。窗口内条目 refresh 即修；窗口外旧文只抬 changed_at 设备重拉仍拿旧 author，须 SQL 直补 `UPDATE entries SET author='NHK WORLD-JAPAN', changed_at=now() WHERE feed_id=237 AND author LIKE '%rsshub.app%'`（本次 87 条）。通用「入库不显占位邮箱」由 entries 触发器承载（只清不填，见「作者兜底」小节），路由补丁只负责给有意义作者名 |

原生 Feed（任何客户端可直接抓）：

| URL | 内容 |
| --- | --- |
| `https://feeds.bbci.co.uk/zhongwen/trad/rss.xml` | BBC 中文（官方仅剩繁体：simp RSS 已 301 到 trad，`?variant=`/`?edition=`/`index.xml` 变体全部同样重定向，2026-12-08 实测；订阅走服务器转简的 238 号源，见「BBC 中文简体」节） |
| `https://www.ithome.com/rss/` | IT之家·最新（233 号源，news，2026-12-08）。官方 RSS 60 条全文，与 app「最新」tab 逐条一致且不含辣品广告；无需 RSSHub |
| `https://www.rfi.fr/cn/rss` | 法广 RFI 中文（239 号源，news，2026-12-08）。官方 feed 30 条**只给 60~210 字导语摘要**（无「阅读全文」截断标记，App 取全文按钮不会显示），per-feed `crawler:true` + `scraper_rules` 精修（2026-12-09 修「正文刮成相关新闻列表」，见「RFI 法广」节；裸 crawler 赌 readability 选块会劣化）；图片走 Miniflux 代理+imgcache 公网 200 实测（s.rfi.fr 国内直连不通）。探测坑：rfi.fr 国内直连不通，家里服务器裸 curl 不带代理必 `http:000`，测源要 `-x http://127.0.0.1:1087`（Miniflux 抓取本身走 Clash env 不受影响）；**别加浏览器 UA——RFI 对浏览器/Googlebot UA 回 403，Miniflux UA/空 UA 才 200**（与图床 UA 规矩相反） |
| `https://www.foreverblog.cn/daily.xml` | 十年之约·今天读什么（240 号源，杂货铺，2026-12-08）。对应 `daily.html` 编辑精选栏目：每天凌晨从成员博客新文里挑几篇，feed 正文 = 编辑推荐摘要 + 原文引句，**2026-12-08 已开 crawler 抓原页全文**（见「博客聚合源全文」节）。条目链接是 `daily/read/<期>/<条目>/rss` 302 跳原博客（实测），guid = 原博客 URL（isPermaLink=true）。首拉 64 条。全部最新文章页 `feeds.html` 无 RSS，RSSHub 也无 foreverblog 路由，官方 feed 仅此一个 |
| `https://blogtalk.org/feed.xml` | 博客说·推荐文章（241 号源，杂货铺，2026-12-08）。中文独立博客推荐聚合（200+ 博客，基于博友圈代码），100 条推荐池（pubDate 跨 2024-10 至今，非滚动最新窗口、更新慢），feed 正文 = 原文长节选，**2026-12-08 已开 crawler**（见「博客聚合源全文」节），链接 `/go?link=` 302 跳原博客（实测）。**feed 自带标题是「博友圈 - 推荐文章聚合」**（同源代码未改名），与 boyouquan.com 撞名——POST /v1/feeds 不接受 title 字段（创建时被 feed 标题覆盖），需创建后 `PUT /v1/feeds/<id>` 改题；自定义标题强刷后保留（实测）。`?sort=latest` 是全站最新（日均数百篇，未订） |
| `https://www.blogsclub.org/feed.xml?sort=pick` | BlogsClub·每月拾光（242 号源，杂货铺，2026-12-08）。博客俱乐部的**月度编辑精选**，feed 给长节选、**2026-12-08 已开 crawler**（见「博客聚合源全文」节）、`/jump?id=` 302 跳原博客（实测），首拉 193 条（历史精选累积）。同站另有 `?sort=time`（全站最新）/`?sort=hot`/`?sort=month_hot`（30 天热榜）/`?sort=topic&topic=<id>`（话题），见其 rss_service.html。同类站盘点（2026-05 suiyan.cc）：博友圈 `boyouquan.com/feed.xml` 推荐 50 条可订未订；BlogFinder `bf.zzxworld.com/feed.xml` 正文仅标题无节选（未订）；开往/好站网/有个站/琅琊榜/zh-blogs 无聚合 RSS；寻我/积薪/川流已关闭 |
| `https://36kr.com/feed` | 36氪 |
| `https://www.ftchinese.com/rss/news` | FT 中文网 |
| `https://hnrss.org/frontpage` | Hacker News 头版 |
| `https://www.theverge.com/rss/index.xml` | The Verge |

### 煎蛋路由补丁：mw600 缺档按存在性换档（2026-12-07）

用户报「和平星:」（entry 4279）图片加载失败。根因双层：①RSSHub 煎蛋路由输出的 `img.wangmoyu.com/mw600/<hash>.jpg` 在图床上真 404（该文件只有 `.jpg.webp`/`large`/`mw1024.webp` 形态，煎蛋网页自己用 `mw1024/<hash>.jpg.webp`），服务器代理如实回 404（nginx `proxy_cache_valid any 1m`，非缓存投毒）；②App 兜底链（直连原址→large→orj360）走直连 Cloudflare 图床，手机网络直连被重置，三档全灭。用户拍板：**服务器侧按存在性换档根治**（代理链路内解决，所有设备受益；App 兜底保留不动）。

- `/opt/rss/patches/jandan-section-ChGbDL3S.mjs`：容器 `dist/jandan-section-<hash>.mjs` 补丁版，compose 单文件只读挂载（douyin 补丁先例）。补丁逻辑：top/板块两条 handler 的 item map 改 `p-map` 并发（concurrency 3），每条 content 里 `img src="…"` 的 wangmoyu `/mw600/` 非 webp URL 逐个 HEAD 探测（ofetch `retry:0,timeout:8e3` + 浏览器 UA，走 RSSHub 全局 fetch 代理=Clash），候选序 `原址 → 原址.webp → large/<f> → large/<f>.webp → mw1024/<f>.webp`，首个 200 即用；全 404 保留原址（不丢图）。**存在性探测不能省**：同为 mw600，旧文件 jpg 存在、新文件只有 webp，盲改后缀会把好图改坏（实测 f4747c3f 的 mw600.jpg 与 .jpg.webp 都 200，fffdf327 只有 jpg）。
- 验证手法：容器内跑 harness（`docker cp` 进 `/app/dist/` 借用真实 ofetch chunk + `setGlobalDispatcher(new ProxyAgent('http://127.0.0.1:1087'))`，跑完即删）——缺档 URL 换到 `.jpg.webp`、存在 URL 原样保留、content 替换正确；线上 feed 9 图全保留 mw600（探测真生效的反证）。冷启动全 feed 生成 2.3s ≪ Miniflux `HTTP_CLIENT_TIMEOUT=60`。
- 存量回补：热榜窗口滚得快，失败文章出窗后永远不会被重拉，必须 SQL 回补。本次 140 个 distinct URL 探测（132 存在/2 换档/0 全死），2 条 entry `UPDATE entries SET content=…, changed_at=now()`（4279 换 `.jpg.webp`），设备增量同步自动带回。回补脚本模式：psql `encode(convert_to(content,'UTF8'),'base64')` 导出（去换行）→ 本机走 Clash HEAD 探测生成 SQL → `psql -f` 应用（当时服务器无 python3 故走本机；thunderbot 2026-12-25 起已装 python3.11）。**替换必须带右边界 `(?=["'])`**：`.jpg` 是 `.jpg.webp` 的前缀，裸 replace 会把 webp 变体二次追加后缀。
- 运维同 douyin 补丁：改后清三层缓存（koa 响应层 + 路由键 + 重启清内存 LRU）；RSSHub 镜像升级 chunk hash 变要重打；nginx imgcache 里旧 404 只缓存 1 分钟自愈，无需清。
- **热榜树洞过滤（2026-12-11 加）**：top handler 用 `s.data.filter(n=>n.post_id!==102312)` 滤掉树洞板块（102312 = 板块 map 里 treehole 的 postId），加过滤前的备份 `jandan-section-ChGbDL3S.mjs.bak-treehole`。**只拦新抓取、不删已入库旧文**：2026-12-18 用户报「树洞怎么又出来了」，实为 12-10 入库的屏蔽前存量（entry 6611）一直未读、当晚才翻到；12-11 之后入库树洞为 0，过滤正常。屏蔽前存量 32 篇（12-06~12-10，按「正文无 `<img>`」识别——树洞帖纯文本、热榜其余板块皆图帖）已按用户拍板 SQL 按 id 清单删除（feed 214 1019→987）。**App 增量同步无条目删除通道**：已缓存设备本地副本留到 90 天本地清理（都已读、不进未读列表），新设备直接干净；要全设备立即消失需给 App 加条目删除对账（未做）。

### 抖音博主：匿名被风控封死，登录 Cookie + 路由补丁解决（2026-12-07）

**用户拍板（2026-12-07）：能登录的、该登录的源，一律用登录解决，简单粗暴。** 先例：b站 `bili_cookie.env`、抖音 `douyin_cookie.env`。

- 路由 `/douyin/user/<sec_uid>`：sec_uid = 博主主页 URL `douyin.com/user/` 后面那串 `MS4wLjABAAAA…`（去掉 `?from_tab_name`/`?vid` 等 query）。需要 Playwright，chromium-bundled 镜像已满足。
- **匿名访问已全面封死**（2026-12-07 实测）：作品列表 API 对匿名会话回 200+空 body——真浏览器（家里宽带 IP，出口与 ECS frps 看到的 frpc 源 IP 一致、非代理节点）也一样空响应+强制登录弹窗，RSSHub 报 `Douyin API returned invalid JSON (HTTP 200)`，等风控自愈无望（上游 DIYgod/RSSHub#12029 一堆同报错）。官方 rsshub.app 不可用：feed reader UA 直接 403 + Cloudflare 质询。
- **解法（已部署，feed 223 周大发验证 18 条）**：上游 `DOUYIN_COOKIE` 只被 likes/collection/saved-posts 路由读取，user 路由不读 → 本地补丁三件套：
  - `/opt/rss/douyin_cookie.env`（umask 077，`DOUYIN_COOKIE=<整串 cookie>`），compose rsshub `env_file` 引入（bili_cookie.env 先例）。Cookie 来源：集成浏览器扫码登录抖音后 CDP `Network.getAllCookies` 导出 douyin.com 域全部 cookie——`browserContext.cookies` 在集成浏览器报 `Storage.getCookies` 不支持、请求头拦截拿不到 Cookie、`document.cookie` 缺 HttpOnly 的 sessionid，只有 CDP 这条路通。
  - `/opt/rss/patches/douyin-user-BbT3GmvI.mjs`：容器 `dist/douyin-user-<hash>.mjs` 的补丁版，compose 单文件只读挂载覆盖。补丁内容：handler 开头 `let ck=e.douyin?.cookie;`（e=config，须在 tryGet 回调的 page 解构遮蔽之前）；`getPlaywrightPage` 选项加 `onBeforeLoad` 用 `pg.context().addCookies` 把 cookie 串拆成 name/value 注入 `.douyin.com`；缓存键 `douyin:user:${m}` 追加 `:${ck?1:0}:img3` 区分登录态/补丁版；**图文笔记多图**（2026-12-07 用户报「网页两张图订阅只有一张」）：上游只取 `video.cover` 单张，补丁在 map 回调里 `e.images?.length` 时取每张 `url_list.at(-1)` 输出连续 `<img style="width: 50%;" referrerpolicy="no-referrer">`（`<br><br>` 分隔）替代 cover/embed 媒体段——App 连续 ≥2 图自动合并轮播卡，无需改 App；视频作品不受影响。**实况照片笔记**（2026-12-07 用户报「note 链接是视频、阅读器却显示图片」，aweme 7715408761661603819）：实况照片 `aweme_type` 仍是 68、走 `images` 数组，但 `images[i].video` 带真实 mp4（`play_addr.uri` 是标准 video_id）——旧补丁一律出 `<img>` 把视频丢了。补丁按图分流：有 `video.play_addr.uri` 的出 `c.embed` 视频块（poster=原静态图、duration=毫秒/1000），sources 构造 `aweme/v1/play/?video_id=<uri>&ratio=720p&line=0/1` 两条（与常规视频同形态的长期直链，实测 302→CDN 206；**不采用 `image.video.bit_rate` 自带的预签名 CDN URL**），静态图仍 `<img>`，混合笔记逐图分流；App 抖音 provider 原样就地播放，无需改 App。缓存键升 `:img3`，改后清三层缓存+重启+六源 refresh，再对「原纯图、刷新后含 `<video>`」的条目 SQL 抬 changed_at 让设备重拉（本次 11 条）；超出 feed 首页窗口的旧实况条目无法回补。**日期行作者**（2026-12-07 用户拍板）：上游 item 不设 author，Miniflux 兜底显示 feed 级 RSSHub 默认联系邮箱（`contact@rsshub.app (RSSHub)`）；补丁在 item 返回加 `author:x.nickname`（博主昵称），输出为 `dc:creator`，Miniflux 认；改后需清 koa 缓存层 + 重启容器 + 四源 refresh 才生效。**RSSHub 镜像升级后 chunk hash 变、挂载失效，要从新容器 docker cp 重打同样补丁**（compose 现有六挂载：douyin-user/jandan-section/weibo-utils/bilibili-video/bilibili-dynamic/nhk-news，逐个核对）。
  - **改补丁后必须清三层缓存否则旧形状照旧**：redis 路由键 `douyin:user:*`（含 `rsshub:cacheTtl:` 前缀伴生键）+ redis 响应层 `rsshub:koa-redis-cache:*`（按 URL hash 键，`docker exec rss-redis-1 redis-cli --scan --pattern ... | xargs redis-cli del`）+ 进程内存 LRU（`docker restart rss-rsshub-1`）。只 recreate 容器不清内存 LRU、只删路由键不清响应层，都实测过返回旧 feed。
  - 抖音图床签名在 URL query（x-expires/x-signature），直连与 UA/Referer 无关（实测 Dart UA 也 200）；默认仍走 Miniflux 图片代理（服务器抓取 200 实测）。
  - Cookie 寿命 60 天（sid_guard 到期 2027-02-05）；过期表现为 feed 红徽标，重扫码更新 env 后 `docker compose up -d rsshub`。
- 加新抖音博主：先测 `ssh thunderbot "curl 'http://127.0.0.1:1200/douyin/user/<sec_uid>/embed=1'"` 200 且有 `<item>`（2027-01-02 起；旧 ECS `121.40.66.234:11200` 已随退机失效），再在订阅管理页加 `http://127.0.0.1:1200/douyin/user/<sec_uid>/embed=1`（分组「抖音」，category 10）。**用户只给分享短链（v.douyin.com/xxx）时取 sec_uid**（2026-12-08 实测）：移动 UA 跟 302 拿 aweme id → 家里服务器带登录 Cookie `curl -x http://127.0.0.1:1087 'https://m.douyin.com/share/video/<aweme_id>'`（裸连被 reset，必须走 Clash），SSR JSON 里有作者 `"sec_uid"`+`"nickname"`；**2027-01-02 补：家里直连与 Clash 对 m.douyin.com 双双超时，改 mac 直连 `https://www.iesdouyin.com/share/video/<aweme_id>/`（移动 UA、匿名、无需 Cookie）即回完整 `window._ROUTER_DATA`，author.sec_uid/nickname 直接可取——「匿名死路」指 m.douyin.com，iesdouyin 分享页可用（薛凯琪/荒野熊队两例实证）**；**图文/实况作品也走 `/share/video/<aweme_id>`**（短链 302 到 `/share/note/` 时别照抄该路径——note 页混入评论者/相关用户多个 sec_uid，video 页才是单一作者）。两个坑：① PC 页 `www.douyin.com/video/<id>` 的 RENDER_DATA 里 secUid 是**登录账号自己**（正文客户端渲染，拿不到作者），别用；匿名分享页/爬虫 UA 是死路（空壳/302/404）。② `douyin_cookie.env` 是 docker env_file 格式（值无引号、cookie 含分号），**禁止 `. source`**（分号把 cookie 片段当命令执行、凭据漏进输出），用 `sed -n 's/^DOUYIN_COOKIE=//p'` 取值。**必须带 `embed=1`**：默认 cover 模式只输出封面+「视频直链」链接（无描述视频作品会被 Miniflux 抽成空标题），embed 模式输出 `<video poster>` 供 App 就地播放（1.0.57 抖音 provider：作品页链接判 provider，播放直连 feed 携带的 `aweme/v1/play` 直链——长期有效、无需 Referer/cookie，2026-12-07 实测 302→CDN 206；实时取流不可行：匿名分享页无视频数据、PC detail 接口要 a_bogus 签名）。**一条视频带 ~9-12 条 `<source>` 线路（不同 file_id = 不同画质编码，feed 原序首条最高、字节数递减），CDN 403 随 302 分到的节点变化、非永久**（openresty Forbid_code 020200；同 file_id 两次探测好坏可互换，2026-12-07 实测推翻早前「按 file_id 稳定」结论）——1.0.79 起 App 播放前**并行探测全部线路、按 feed 原序选优**（每条 5s，Range 0-1 跟 302 验 CDN，首条好线立即返回；全失败不重试直接报错），别只信第一条 source。**1.0.95 起探测跟完整跳转链（≤5 跳）**：实况照片线路实测 play→douyinvod→GSLB（vegslb）→边缘 CDN 2~3 跳才 206（毛老师主账号 7716762432747935394 先例），旧单跳探测把中间跳的 `cdn 302` 误判失败；每跳独立 5s、相对 Location 按当前跳 resolve、返回末跳已验证直链。**全部线路 `play 404`（连 302 都没有）= 作品已被博主删除/转私密，非 App/线路故障**（2026-12-08 大发 7716611802474519013 实测：13 条线路含去 sign/file_id 的最小形态、aweme.snssdk.com 备用域全 404，mac 与家里双网络一致，同 feed 前后作品 302 正常；上游作品列表已同时移除该条——`Last-Modified` 新鲜的 feed 里没有该 aweme 即实锤，Miniflux 按设计不删除已入库条目，所以列表里还看得到但永远播不了，无修复手段；1.0.91 起 App 识别该特征：飘字「视频已被作者删除或设为私密」+ 封面右上角红底「已删除」常驻角标，标记按 provider:id 存本机 settings 键 `video.gone`，起播成功自动清除）。排查顺序：先探同 feed 邻近作品对照，再看上游列表是否还含该 aweme；分享页对已删作品仍回 200 空壳，不能作为存在性依据。抖音相关探测别在 ECS 上跑：ECS 的 DNS 把 douyin.com 解析成 198.18.x.x fake-ip 黑洞（connect 秒成、8s 无响应），去家里服务器或本机测。cron 脚本仍走容器 `docker run --rm -i -v /opt/rss:/opt/rss python:3-alpine python -`（img_warm.cron 先例）；thunderbot 宿主 2026-12-25 起已装 Python 3.11.2（apt，Debian 12），临时宿主脚本可直接 `python3`（3.11 的 f-string 表达式内不能含反斜杠，那是 3.12 特性，用 `%` 格式化或先取变量）。

### 微博系统卡片（生日/SVIP/活动）：共享 utils 补丁 + 存量回填（2026-12-08）

用户报「这个也没内容」：8 个微博源共 16 篇正文全空、标题=裸 URL。根因全是**微博自动生成的系统卡片帖**（生日祝福/SVIP 升级/活动打卡，`text` 为空白、无 pics、`page_info.type='bigPic'`）——上游 `weibo/utils.ts` 只渲染 `type==='video'/'article'`，bigPic 直接漏掉 → RSSHub `<description>` 空、`<title>` 空，Miniflux 标题兜底成 URL。判别方法：`m.weibo.cn/statuses/show?id=<bid>`（浏览器 UA+`X-Requested-With: XMLHttpRequest`）看 `page_info.type`。

- 补丁 `/opt/rss/patches/weibo-utils-Bbau34bR.mjs`（compose 单文件只读挂载覆盖 `dist/weibo-utils-Bbau34bR.mjs`，**共享 utils chunk**，user/timeline/friends/group 等路由共用）两处改动：① article 头图块条件扩成 `type==='article'||type==='bigPic'`，卡片图 `page_pic.url` 进正常 pics 管线（隐藏 picsPrefix+可见 img，与文章头图同形态）；② 标题构建后追加：bigPic 且 text 剥标签后为空 → 标题=`page_info.title`，缺省从 `page_info.scheme` 的 `q` 参数取 `#话题#`，都没有保持原样（2026-12-08 用户拍板：卡片标题优先，其次话题名）。**RSSHub 镜像升级后 chunk hash 变、挂载失效，从新容器 docker cp 重打**（douyin 先例）。
- 部署三连（douyin 先例）：compose 挂载+`docker compose up -d rsshub` → 清 redis `weibo:user:*` 与 `rsshub:cacheTtl:weibo:user:*` → 清响应层 `rsshub:koa-redis-cache:*`。验证：196 号源置顶生日帖（R7DsZaC1C，2026-07-08）refresh 后标题变卡片文案、正文=代理卡片图，公网 GET 200。
- **存量 16 篇 SQL 回填**（旧帖出 feed 窗口，补丁管不到）：本机匿名走 m.weibo.cn API 取卡片图+标题 → `UPDATE entries SET content='<img src直链 loading=lazy/>', title=…, changed_at=now()`（442 已由 refresh 修好，跳过）→ `docker exec -i rss-postgres-1 psql -U miniflux -d miniflux`。标题三级兜底后仍有 3 篇保持 URL（平台就没给标题）。16/16 经 API+代理图 GET 200 验证、imgcache 已预热。
- **m.weibo.cn 匿名 API 会软风控**：同一 bid 起初回全量 `page_info`（含 scheme/title），连续探测几十次后降级成只剩 `page_pic`（无报错、ok=1），重试/换 UA 无效；detail 页匿名 0 字节、weibo.com ajax 要登录。**取数要一次拿全并落盘**，别指望回头补取。卡片图 `pc.us.sinaimg.cn`/`n.sinaimg.cn` 匿名可取（与 wx1-4 的 Referer 闸不同），经 Miniflux 代理+imgcache 国内可看。2026-12-10 起服务器带 `WEIBO_COOKIES` 登录态（见「微博 Cookie 维护」），RSSHub 抓 feed 不再走匿名通道；本机临时探测脚本仍匿名，同样受此软风控约束。

### b站空间源视频地址链接（2026-12-17，bilibili-video 补丁第二处改动）

用户报「朱两只吖吖的视频看不了」（272 号源，阅读器只显示封面图）。根因：`/bilibili/user/video/:uid/:embed?` 的 **embed 参数填任意值即关闭内嵌**（与 YouTube 同语义、与抖音相反，`/0` `/1` 都是关），关闭态 `renderUGCDescription` 只输出 `img+br+简介`，播放器仅放 `<enclosure type=text/html>`（Miniflux 不并进正文）→ App 无 iframe/链接可转播放卡，54 个空间源全部只显示封面（动态源带「视频地址：」链接不受影响；镜像里 2158 篇 b站文章 0 篇含 iframe）。**用户拍板走服务器补丁**（否决 App 按文章链接兜底）。

- 补丁 `/opt/rss/patches/bilibili-video-JavuQunJ.mjs`（该文件此前已有 `__fullDesc` 完整简介补丁，本次叠加）：item 的 description 在 embed 关闭态于开头 `img+br` 后插入 `视频地址：<a href="视频页URL">URL</a><br>`（动态源同形态，App 既有合并逻辑把封面并入 poster、无需改 App）；embed 开启态不动。备份 `.bak-videolink`（改前版）。
- 部署：原位覆写补丁文件（**单文件 bind mount 认 inode，禁止 mv 替换**，`cat >` 原位写）→ `docker restart rss-rsshub-1` → 清 redis `rsshub:*`（路径缓存+响应层+cacheTtl 伴生键）→ 54 源逐个 `PUT /v1/feeds/<id>/refresh`（docker python 先例，admin 密码读 `/opt/rss/.env` 的 `ADMIN_PASSWORD` 不回显）。
- **refresh 原位更新内容不抬 changed_at**（上游已知坑）：窗口内 1375 篇靠 SQL 抬；窗口外旧文补不到——77 篇无任何链接的按 `regexp_replace(content,'^(<img[^>]*>(<br>)?)','\1视频地址：<a…>…</a><br>')` 回填（URL 取 entries.url），103 篇旧版 RSSHub 自带「▶ 在 B 站观看视频」链接本就能播、不动；最后对全部 1555 篇空间源条目统一 `changed_at=now()` 让设备增量重拉。验证：公网 API 取 8292 内容含链接、changed_at 已抬；App parseHtmlBlocks 对该真实 HTML 出单张 bilibili 播放卡（poster=代理封面）；游客 view→playurl(720p)→CDN Range 206 全通。

### b站纪录片频道上新（2026-12-07，222 号源，脚本生成 feed）

频道页 `https://www.bilibili.com/documentary/` **没有 RSSHub 现成路由**：`/bilibili/ranking/3` 数字 rid 走 UGC 排行接口（返回 2025-04 的陈旧数据），部署版不识别英文代号 `/ranking/documentary`（回欢迎页），且排行榜语义也不是「上新」。方案 = 服务器脚本直抓频道页同款索引 API 生成 Atom（2026-12-07 用户拍板：脚本+cron，沿用 img_warm 先例）：

- 数据源：`GET https://api.bilibili.com/pgc/season/index/result?season_type=3&order=5&page=1&pagesize=20&type=1`。season_type 3=纪录片（1番剧/2电影/4国创/5电视剧/7综艺），order 5=开播时间倒序、「即将开播」置顶（2=播放量 3=追剧人数 4=评分）；匿名可访问无需 Cookie/wbi。**参数名是 `season_type`，写 `st` 回 -400**；条目无时间戳字段，只有开播时间展示文本。
- **服务器直连 api.bilibili.com 被 Connection reset，必须走 Clash `127.0.0.1:1087`**（脚本内置 ProxyHandler，与 Miniflux/RSSHub 出网同例；本机 mac 直连反而是通的，别拿本机结果推断服务器）。
- 链路：cron */10 `flock + docker run python:3-alpine` 跑 `bili_doc_new.py` → 写 `feeds/bili_doc_new.xml` → nginx `/feeds/` 静态出服 → Miniflux 订阅 `http://127.0.0.1:8080/feeds/bili_doc_new.xml`（222 号源，b 站分组）。nginx 侧改动 = imgcache.conf 加 `/feeds/` location + compose 给 imgcache 加 `./feeds` 只读挂载，`docker compose up -d imgcache` 重建生效（改前备份 `compose.yaml.bak-docfeed` / `imgcache.conf.bak-docfeed`）。
- 语义：去重键 = 条目 ss 链接（Atom id）；**发布时间 = 开播日期**（2026-12-07 用户拍板改，替代旧「首次发现时刻」——旧语义下整批都显示同一相对时间，上个月开播的也显示「12 小时前」）：解析 `order` 文本三种格式 `2026年12月12日开播`/`2026-12-05开播`/`12月4日开播` 与 `今天0:00开播`，无年份按「不晚于今天」推年（12月20日在 12月7日看到 → 去年），时区 +08 零点；**未来日期保留原值**（即将开播条目自然置顶，与 B 站频道一致），过去日期取当日 00:00 后 `(60-idx)` 秒——保同日 API 顺序且**不跨日**（从零点减秒会落到前一日 23:59，≥7 天文章显示绝对日期比标题开播日期少一天，实测踩坑）；`敬请期待` 等解析不出日期的退回发现时刻（state 首见秒，首批回填 12h 前的旧值仅剩这类条目还在用）并打 skip 日志。标题 = 片名（开播时间文本，入库时快照）；正文 = 角标/更新状态/开播时间/评分 + 简介 + 封面 img（Miniflux `MEDIA_PROXY_MODE=all` 自动改写成 proxy URL，进图片磁盘缓存与预热链路）。XML 无变化不重写文件，保 Last-Modified/ETag 让 Miniflux 条件 GET 拿 304。
- **改published 不会自动更新已入库条目**（Miniflux 按 title+content hash 判重，日期不在 hash 里）：改脚本日期语义后必须 SQL 回填 `UPDATE entries SET published_at=..., changed_at=now() WHERE feed_id=222 AND url=...`（2026-12-07 已对 20 篇执行 17 篇改日期，3 篇敬请期待无日期可改）；列名是 **`published_at`** 不是老文档里的 `date`（新版 schema 实测）。改完强制单源刷新验证日期不被回写。
- 局限：order=5 按**开播时间**排序，老片补充上架不会出现在头部（B站索引没有上架时间排序）。补充手段：盯单部剧更新用 `/bilibili/bangumi/media/<mediaid>`；官方号「哔哩哔哩纪录片」uid=**7584632** 的视频源 `/bilibili/user/video/7584632` 已实测可用（含定档预告，花絮/推广噪音多，未订阅）。

### BBC 中文简体：服务器繁转简（2026-12-08，238 号源，脚本生成 feed）

用户要订 `https://www.bbc.com/zhongwen/simp`，但 BBC 官方已停发简体 RSS：`feeds.bbci.co.uk/zhongwen/simp/rss.xml` 301 → trad（`?variant=simp`/`?edition=simp`/`www.bbc.com/zhongwen/simp/index.xml` 全试过，同样落到 trad），简体网页版仍在（文章 URL 把 `/trad` 换 `/simp` 即 200）。用户拍板：**服务器脚本转简**（沿用 bili_doc_new 脚本+cron 先例）。

- 链路（2026-12-22 改按需生成，删 */10 cron）：Miniflux 自适应轮询（见「轮询调度与风控」节）`http://127.0.0.1:8090/feeds/bbc_zhongwen_simp.xml`（238 号源，news 分组）→ **feedgen 按需生成服务**（见「自制 feed 按需生成」节）现场跑 `bbc_zhongwen_simp.py` → 走 Clash 抓官方 trad RSS → OpenCC `t2s` 转标题+摘要 → 条目链接 `/trad` → `/simp`（正则带右边界 `(?=[/?#]|$)`，`?at_medium=RSS` 跟踪参数保留）→ 原子写 `feeds/bbc_zhongwen_simp.xml` → 服务回读返回。旧 */10 cron + nginx `/feeds/` 静态出服已废（静态文件仍留作 feedgen 挂掉时的兜底可读）。首跑 38 条 1.8s。
- 依赖：服务器无 pip，OpenCC 用纯 Python 的 `opencc-python-reimplemented`（mac 上 `pip3 download --no-deps` 拿 wheel → tar 传服务器解包到 `/opt/rss/vendor/opencc`，脚本 `sys.path.insert` 引用；含词典全量 ~1MB，docker 容器无需装任何东西）。
- 去重键 = `urn:bbc:zhongwen:simp:<articleId>`：从 guid 提取 `/articles/<id>`，**剥掉 `#N` 版本后缀**（BBC 修订文章会抬 guid 的 `#0`→`#1`，不剥会当新文章重复入库）。生成 feed 正文 = 缩略图 `<img>` + 摘要段，但**入库即全文**（2026-12-22 用户拍板「一开始抓取的时候就是正常、不要靠定时任务补」）：238 开 `crawler:true` + `scraper_rules` 确定性选块（见下），Miniflux 入库时抓原页替换摘要，所有设备首拉即全文。
- **scraper_rules（2026-12-22 实测落地）**：`main img, p[class*="Paragraph_paragraph__"], h2[class*="legacy_subheading__"], h3[class*="legacy_subheading__"], blockquote`。新版 BBC 页**无 `<article>` 标签**（旧规则 `article` 恒刮空→全源回退摘要，是「内容不全」根因）；正文段语义类 `Paragraph_paragraph__`（404 页用 `ErrorMain_paragraph__` 天然排除）、小标题 `legacy_subheading__`、主图 = main 内 img（推荐位图都在 main 外）。**三个选择器坑（goquery/cascadia 实测）**：① `[class^=]` 匹配整个属性值开头，BBC class 串以 `Text_text__` 开头，前缀匹配 Paragraph 恒 0，必须 `*=` 子串；② `ul[role="list"]` 会命中导航/推荐/页脚列表（它们也带 role），正文段落是裸 p 不在列表里，列表选择器一律不用；③ 裸 `figure` 会选到页尾推荐卡（59 张图），用 `main img` 限定。class 后缀是构建 hash，子串匹配只认语义前缀防漂移。
- **bbc_trim 安全网（2026-12-22 重写，`.bak-event`/`.bak-nest` 备份）**：每小时 :20 只扫「去标签纯文本 <300」的条目（与全文兜底同口径，视频页/短评等真短页面不会反复入选），命中才 fetch-content 重写 + 抬 changed_at；稳态零写入。旧版按 `len(content)<2000` 选条 + 全源 API 读，曾撞嵌套膨胀毒源整轮崩溃（2.4GB IncompleteRead），且 SQL 不抬 changed_at 设备看不见——两坑都已修。 ingestion 偶发刮空（BBC 页面版本抽签）最长 1 小时内被它补上。
- 无 state：上游 feed 窗口 38 条 ≈ 一个月，cron 10 分钟 ≪ 窗口，不需要 bili_doc_new 式首见状态；上游 0 条/抓取失败时不覆盖旧文件。脚本失败只影响新文章入库，Miniflux 侧照常读旧静态文件。
- 换源坑：先按官方 simp URL 直接订阅（236 号）落成繁体 feed，转简版就绪后**删 236 重订 238**——若原地 PUT 改 feed_url，新 guid（urn 形态）与旧条目（trad URL 形态）不同会产生 38 条重复（sspai 坑①同族）；删除时入库仅几分钟且全未读，无损失。

### 自制 feed 按需生成：feedgen 服务（2026-12-22，222/238 号源，删两条 */10 cron）

用户拍板「特别讨厌定时任务、要在抓取的时候触发」。RSSHub 无对应现成路由（`bbc-topic-zhongwen` 只按 topic ID、主 bbc 路由只到官方繁体 RSS；bili 纪录片是 `pgc/season/index` 上新接口无路由），新写路由要塞 OpenCC + 改造 bili 首见状态，重且动生产链路风险高 → 改用**按需生成服务**复用现脚本：

- `feedgen_server.py`（compose `feedgen` 服务，python:3-alpine、host 网络、监听 127.0.0.1:8090、`restart: unless-stopped`、挂 `/opt/rss`）：GET `/feeds/<name>.xml` 时现场跑对应生成脚本再回读文件。映射 `/feeds/bbc_zhongwen_simp.xml`→`bbc_zhongwen_simp.py`、`/feeds/bili_doc_new.xml`→`bili_doc_new.py`。**TTL 300s 防抖**（窗内重复 GET 直接回缓存文件不重跑）、**每路径 threading.Lock 防并发重跑**、脚本失败/超时仍回旧文件（不空手）、无文件回 503。非常驻定时器：只有 Miniflux 轮询（每小时）才触发生成 = 抓取时触发。
- 222/238 的 `feed_url` 改指 `http://127.0.0.1:8090/feeds/<name>.xml`（Miniflux `NO_PROXY` 含 127.0.0.1 直连、`FETCHER_ALLOW_PRIVATE_NETWORKS=1` 放行）；force refresh 零解析错误、guid 不变无重复条目。**两条 */10 cron 已删**（crontab 备份 `/tmp/cron.bak-feedgen`、compose 备份 `compose.yaml.bak-feedgen`）。
- 生成脚本本身零改动（仍原子写 tmp+replace、unchanged 跳过、bili 首见状态文件照旧），只是从「cron 推」变「轮询拉」。静态 `feeds/*.xml` 保留：feedgen 挂时 nginx `/feeds/` 旧文件仍可读（降级不丢源）。
- 保留的 cron（用户拍板）：`img_warm` */10（首开体验）、`update_mirror` */10（交付自愈兜底+KEEP=3）、`webdav_standby` 每天 04:10（灾备）、`fulltext_fallback` */30 与 `bbc_trim` 每小时 :20（零写入安全网；改 App 打开触发会丢 a8c/跨域硬站的 wp-json/extract 兜底，故保留）、`logrotate` 每小时（29G 撑爆教训）。Miniflux 内置自适应轮询（tick 5 分钟、每源间隔 1h~24h）+ 每天 180 天清理属产品核心 timer，不算 cron。

### YouTube 频道：必须关 embed（2026-12-08，167 号源先例）

用户报「青曲社 Youtube 视频」源文章正文空白（只剩标题+文末标记线）。根因双层：①RSSHub `youtube/channel` 默认 embed 模式的正文**只有 YouTube 内嵌 iframe**（无文字无图）；②App `parseHtmlBlocks` 只把 b站 iframe 转视频卡，其它 iframe 一律丢弃 → 正文 0 块。用户拍板：**服务器侧关 embed**（零代码、全设备生效；YouTube 不做 App 内就地播放，点标题开原网页）。

- URL 必须带 routeParams `embed=0`：`http://127.0.0.1:1200/youtube/channel/<channelId>/embed=0`。路由是 `/channel/:id/:routeParams?`（URLSearchParams 解析），**embed 参数填任意值即关闭内嵌**（与抖音 `embed=1` 语义相反）。关闭后正文 = 缩略图 `<img src="https://i.ytimg.com/vi/<id>/maxresdefault.jpg">`；部署走 youtubei 回落路径（未配 YOUTUBE_KEY），channel 路由不取每视频简介、author 也缺 → 日期行兜底 `contact@rsshub.app (RSSHub)`。缩略图经 Miniflux 代理 + 家里 imgcache，国内网络可看（167 号源 30 张 maxresdefault 全 200、公网代理链 GET 200 实测）。
- **Miniflux 默认按域名给 youtube.com 条目自动 prepend 一个自家 YouTube iframe**（内置域名规则表 `youtube.com → add_youtube_video`，650×350、youtube-nocookie，非 feed 配置、关不掉）：旧 embed 模式正文因此是**两个** iframe（Miniflux 的 + RSSHub 640×360 的），关 embed 后仍剩 Miniflux 那一个 + 缩略图。App 丢弃该 iframe 不影响显示；**验证 YouTube 正文别用 `LIKE '%<iframe%'` 判旧内容**（恒真，本次排查被它误导多轮），用 `<img` 或 RSSHub 的 640×360 iframe 做判据。
- 换源步骤（2026-12-08 已对 167 执行，30 条）：`PUT /v1/feeds/<id>` 改 feed_url（201）→ `PUT /v1/feeds/<id>/refresh?force=true`（force 绕过 HTTP 缓存并强制重处理存量条目；条目 guid=watch 链接、换源 URL 不变 → 无 sspai 坑①的重复条目）→ `UPDATE entries SET changed_at=now() WHERE feed_id=<id>`（原位更新内容不抬 changed_at，同 sspai 坑②）。设备增量同步自动带回。
- **2026-12-08 补**：161/162/163/164/166 五源同步骤换 embed=0 + force 刷新 + 抬 changed_at（141 条全带缩略图）。App 1.0.85 起 `parseHtmlBlocks` 识别 YouTube iframe（nocookie/embed/watch/shorts/youtu.be）转视频卡：同 id 相邻双 iframe（Miniflux 自带 + RSSHub）去重、紧邻缩略图并入 poster；YouTube 不做就地播放（`playable=false`），点卡走既有不可播出口 openRssLink 开 watch 原页。此后即使漏配 embed=0 的 YouTube 源也显示视频卡而非空白。

### 全文优先：文本源默认抓原页全文（2026-12-22 用户拍板「不优先使用源提供的 rss，它们老是拿不全内容」）

起因：纽约时报中文网官方 RSS（160 号源 `https://cn.nytimes.com/rss/`）入库只有 170~230 字导语+头图，原页才有全文；此前摘要源都是事后逐源开 crawler 修（210/239/240/241/242），用户拍板改默认政策，两问确认：**文本源开 crawler（媒体源保留 feed 正文）+ 存量回填**。

- **政策**：不信任 feed 自带正文。文本源默认 `crawler:true`，Miniflux 入库时抓原页替换 feed 内容，所有设备首拉即全文；feed 内容只作抓取失败兜底。**媒体源不开**：`/weibo/`、`/bilibili/`、`/douyin/`、`/youtube/`、`/twitter/`、`/bing/` 路由与 bili_doc 自制 feed——feed 正文本身就是全文+视频卡/壁纸大图（签名直链/多图补丁），抓原页会丢视频、需登录或抓到搜索页（bing 坑见下）。
- **新接文本源接入流程**：先试抓 3 条取最长 `GET /v1/entries/<id>/fetch-content`（**不带 update_content 只刮不落库**；单条采样会撞真短文章误判，214 先例），纯文本 ≥300 且不劣于旧才 `PUT /v1/feeds/<id> {"crawler":true}`（201）；劣化/需登录/JS 壳/路由自带全文的源跳过并记原因。接入即回填存量：逐条 `fetch-content?update_content=true`，新纯文本 ≥300 且 > 旧才写（防 readability 空结果覆盖，fulltext_backfill 先例），完成后 `UPDATE entries SET changed_at=now() WHERE id IN (...)` 让设备增量重拉（原位更新不抬 changed_at 坑同 sspai 坑②）。**列表 API 默认不返回 content 字段**，量旧文长度必须逐条 `GET /v1/entries/<id>`（第一轮脚本因此旧长恒 0/1 误判）。
- **2026-12-22 落地**（`fulltext_first.py` + 纠偏 `fulltext_first2.py`，docker python:3-alpine、flock 单飞、源间/源内并发 3，`.sql` 抬 changed_at 经 psql 应用）：
  - **开 crawler + 回填**：160 纽约时报（59/60，截图文 9869 由 170 字摘要→1251 字全文）、~~211 Bing 壁纸~~（误开，2026-12-25 已回退并回填，见下）、234/235 IT之家小米/小米汽车、233 IT之家最新、217 秋水逸冰、212 小众软件（18 条更长才写，42 条原 feed 已全文不动）。
  - **保留 feed 正文（跳过/回退）**：230 少数派本周看什么（原页 JS 壳，第一轮误开后第二轮回退）、237 NHK（路由 api.nhkworld.jp 自带全文，原页反而空壳）、214 煎蛋热榜（原页聚合列表仅 99 字）、216 知乎日报（feedburner 空源）、1 Twitter（媒体源排除）。
  - 脚本坑：已开 crawler 的源不能再走「试抓 vs 旧」闸（新==旧会误判劣化回退），直接回填；批量 fetch 偶发全失败先单条探针复测再下结论（233 第二轮 60 连败、单探全过）。
- 逐源精修先例仍有效：readability 选块劣化的源配 `scraper_rules`（239 RFI 先例）、跨域 302 聚合源走 `fulltext_fallback.py`（rules 跨域不生效坑见下节）；bbc_trim 安全网照旧。App「获取全文」按钮仍作人工兜底（窗口外旧文/漏配源）。
- **IT之家懒加载占位图（2026-12-22，233/234/235 三源）**：原页 `<img class="lazy" src="//img.ithome.com/images/v2/t.png" data-original="真图">`，t.png 是 **1×1 透明占位**（73B）；sanitizer 丢 `data-*` 属性 → 入库正文六张图全是占位 src，App 轮播/缩略图一片空白（直连与代理都 200，但解码 1×1，别误判网络坏）。修 = 三源 `PUT /v1/feeds/<id> {"rewrite_rules":"add_dynamic_image"}`（201）：rewrite 在 sanitizer **之前**跑（processor.go 入库与 fetch-content 两条路径都先 ApplyContentRewriteRules），把 data-src/data-original 拷进 src 再代理改写。验证 = 只读试抓 `fetch-content`（不带 update_content）看 proxy URL 的 base64 段解出 `newsuploadfiles`（**grep 明文域名恒 0，地址在 base64 里**）；refresh 后新条目同验（9935 实证）。**存量已于 2026-12-25 用户拍板全部回填**（推翻 12-22「只修新文章」）：151 篇占位存量（233×57/234×60/235×34）本机脚本逐条只读 `fetch-content` 重抓（rewrite 已把真图拷进 src）→ 守卫（无占位 b64、有 img、新纯文本 ≥200 且 ≥ 旧）→ `PUT /v1/entries/<id>` 写回**解码回原始直链**的内容（API 读取期代理改写不能回喂，嵌套膨胀坑见上）→ 同 status 批量 `PUT /v1/entries` 抬 changed_at（免 psql，沿用取全文按钮先例）；151/151 成功，设备 30s 计数探针自动增量重拉验证。脚本两坑：官方源 img 带 **srcset**（也是 proxy URL），解码要覆盖 src/poster/srcset 三个属性；真短文（纯文本 286）别用 300 阈值误拦。img.ithome.com 无 Referer 闸（裸 curl 200，552KB 真图）。

- **Bing 壁纸误开 crawler 修复（2026-12-25，211 号源，用户拍板「peapix 档案回填原图」）**：`/bing` 路由条目 link 是**必应搜索页**（`cn.bing.com/search?q=<当日关键词>&filters=HpDate:...`），feed 正文本身=一张 1920×1080 壁纸 `<img>`；12-22 把 211 当文本源开 crawler 后，入库抓「原页」= 搜索结果页 HTML 覆盖壁纸（阅读页变成百度百科/维基搜索结果堆叠），27 条存量全灭、每日新壁纸持续被覆盖。修复三步：① `PUT /v1/feeds/211 {"crawler":false}`（201）；② `PUT /v1/feeds/211/refresh?force=true`——crawler 关掉后 force 刷新会按新 feed 内容原位重写**窗内** 7 条（RSSHub `/bing` 窗口仅 7 天）；③ 窗外 20 条原图 URL 已随覆盖丢失、Bing 官方 HPImageArchive 只留 ~2 周 → 按 **peapix.com/bing/cn** 档案回填：列表页 `href="/bing/<id>">标题</a>` 与条目 title 精确匹配 → 详情页守卫（h1==title + og:image 取主图 hash）→ `https://img.peapix.com/<hash>_UHD.jpg` HEAD 200 且 ≥10KB 才写 → `PUT /v1/entries/<id>` 只换 content（title 原样、read 状态不动）→ 27 条同 status 批量 `PUT /v1/entries` 抬 changed_at（免 psql，取全文按钮先例）。20/20+7/7 成功。**三个教训**：① 「新纯文本 ≥300 且 > 旧」守卫挡不住「原页是搜索/聚合页」——搜索页文字恒超阈值，试抓样本必须人眼确认抓到的是本篇正文；② 验证图片源别 grep 明文域名——`MEDIA_PROXY_MODE=all` 下 API 读取期把 peapix/bing 图都改写成 proxy URL，判据 = 解 base64 看 host（IT之家同款坑）；③ 同 status 重写抬 changed_at **不改未读计数**，30s 计数探针探不到，设备靠 30 分钟全量/回前台拉取带回。

### WordPress 摘要 feed：开 per-feed 抓取原文（2026-12-07，搬瓦工 210 号源先例；2026-12-22 起全文优先政策的逐源先例）

`https://www.bandwagonhost.net/feed`（Bandwagonhost中文网，210 号源）的 `<description>` 只给正文开头 + `[…]` + 「最先出现在…」footer，无 `content:encoded`——WordPress 摘要 feed，客户端只能看到摘要。根治 = 给该源开 Miniflux 抓取原文（crawler，服务器 readability 抓原页，此后新文自动全文、所有设备生效）：

```bash
curl -s -u "admin:$ADMIN_PASSWORD" -X PUT -H 'Content-Type: application/json' \
  -d '{"crawler":true}' http://127.0.0.1:8080/v1/feeds/210   # 返回 201
```

- 开 crawler **不回填旧文**：逐条 `GET /v1/entries/<id>/fetch-content?update_content=true`（不改已读状态），完成后必须抬 changed_at 让设备增量重拉：`UPDATE entries SET changed_at=now() WHERE feed_id=210 AND length(content)>1000`（2026-12-07 已对全部 10 篇执行，458~497 字符摘要 → 1.4万~4.8万全文）。
- **不带 `update_content` 参数的 fetch-content 是只读试抓**（不落库），可先验证 readability 对该站有效再批量执行。
- **fetch-content 不补相对地址**（上游行为，2026-12-07 实测）：readability 原页里的 `<img src="/x.jpg">`、`//cdn/x.jpg` 原样落库，Miniflux 代理改写只处理绝对地址 → 相对地址图在客户端必坏（代理请求都发不出去）。App 1.0.48 起 `parseHtmlBlocks` 以 articleLink 为 base 把 img src / video poster / 链接 href 补成绝对地址（协议相对补 https），服务器无需处理。
- 刮回的全文尾部带主题模板的「邮件订阅/补货通知/未经允许不得转载」boilerplate，readability 默认规则去不掉，属可接受噪音；要精修再配 per-feed `scraper_rules`（239 号 RFI 先例见「RFI 法广」节）。
- App 1.0.44 起 `[…]` 也列入截断标记（`html_plain.dart truncationMarkers`），此类摘要文章阅读页会显示「获取全文」按钮兜底；服务器开了 crawler 的源通常用不到。

### RFI 法广：正文刮成「相关新闻」列表，scraper_rules 精修（2026-12-09，239 号源）

症状 = 阅读页只有「别的文章标题链接 + 关键词行」堆叠（`m-item-list-article` 列表块：缩略图+h2 标题+标签），本篇正文缺失。2026-12-08 开裸 crawler 时初验 30/30 全文，2026-12-09 全部 66 条劣化成列表块——**readability 选块不可赌，初验通过 ≠ 稳定**：真正文在 `.t-content__body`，但同容器混着广告插页（`m-interstitial`，「广告/继续浏览后续」按钮）与两个自我推广块（`o-self-promo`，newsletter/App 下载），本篇段落短，readability 转而选中页尾的相关新闻列表。

- **修法 = per-feed `scraper_rules` 确定性选块**（`PUT /v1/feeds/239`，返回 201）：`.t-content__main-media, .t-content__chapo, .t-content__body > p, .t-content__body > figure, .t-content__body > h2, .t-content__body > h3, .t-content__body > ul, .t-content__body > ol, .t-content__body > blockquote`——主图+导语+正文直接子块；**`>` 子选择器排除广告插页与自我推广**（都是嵌套 div，`> p` 不会命中它们的内层 p）。修后试抓 = 主图（含图注）+导语+全文段落，无列表/广告/推广。
- Miniflux 规则实现 = goquery `Find(rules)` 取 OuterHtml 拼接（源码核实，**无 remove 语法**，靠选择器排除）；sanitizer 会剥 class 属性，**库里不能用 class 名区分新旧内容**，回填脚本要自己记已更新 id 清单再按 id 抬 changed_at。
- **RFI 边缘保护是 UA 闸，方向与图床相反**：Clash 出口下 Chrome/Googlebot UA → 403「Access denied」（France Medias Monde 保护页，641 字节），**Miniflux 自身 UA / 空 UA → 200 完整页**。探测原页别顺手加浏览器 UA（那是 img_warm 对 Cloudflare 图床的规矩，这里正好反过来）。
- 存量回填 `rfi_backfill.py`：先只读试抓，守卫 = 纯文本 ≥80 字且 `<h2` ≤2（列表块 ~10 个 h2、正文极少小标题）才 `update_content=true` 落库——**长度对比守卫（240 先例）不适用此源**：旧列表块 HTML 28KB 比新正文还长。66/66 更新后 `UPDATE entries SET changed_at=now() WHERE id IN (<ids>)` 让设备增量重拉。

### 博客聚合源全文：crawler + wp-json 兜底（2026-12-08，240/241/242 号源）

三个博客聚合源（十年之约/博客说/BlogsClub）的 feed 只给编辑推荐语或节选，条目链接 302 跳原博客。2026-12-08 三源全开 `crawler:true`（210/239 先例），此后新文服务器自动抓原页全文；存量 357 条用 `fulltext_backfill.py` 逐条 fetch-content 回填（**先只读试抓、新内容 > max(旧,300) 才 update_content 落库**，防 readability 空结果覆盖摘要），299 更新。

- **a8c/WordPress.com CDN 的 JS 挑战是 IP 闸不是 UA 闸**（实测：服务器 Clash 出口全 UA 403 + `Checking your browser` hashcash 挑战页，mac 住宅 IP 200；`/feed/` 同样 403 不豁免）。**但 `/wp-json/wp/v2/posts?slug=<末段>` REST API 豁免挑战返回 200 全文**——`fulltext_fallback.py` 对这类站走 REST 取 `content.rendered` 落库（截图「新西蘭續篇」即此路修好）。非 WP 站直接 GET 原页本地 extract（article 标签→最大 div→body 兜底）。
- **兜底选条必须窄**：只认「编辑推荐」特征 + 首轮回填失败清单 + 极短纯文本；曾按 URL 特征（/go?、/jump?）宽选误伤已修好的全文（本地 extract 质量低于 readability，3043→3801 降级），发现即停并用 readability 重刷误伤条。**教训：兜底脚本不得触碰已成功条目**。2026-12-20 起「极短纯文本」判定改 `len(去标签纯文本) < 300`（旧 `len(c)<400 and "<" not in c` 会漏掉 `<p></p>` 这种带标签的空壳）。
- **跨域 302 使 scraper_rules 失效（2026-12-20 实锤，2.3.6 源码）**：scraper 仅当 `Domain(入口URL) == Domain(302后URL)`（sameSite）才用 per-feed `scraper_rules`，否则回退 readability。聚合源条目入口=foreverblog/blogsclub 域、302 后=成员博客域 → **跨域，scraper_rules 永远不生效**；readability 对部分主题（Typecho handsome，`div.entry-content#md_handsome_origin`）选块选空 → 落库 `<p></p>`（阅读页「没内容」）。修法不走 rules：`fulltext_fallback.py` 的 `extract` 增加内容容器优先（`#md_handsome_origin` / `entry-content` / `post-content|article-content|markdown-body|post-body` / `#post-content`，按 div 深度配对取整块，纯文本 ≥300 才认），命中失败再回退 article→最大 div→body。另一可选单条修法是 SQL 把 `entries.url` 改写成 302 终址（变 sameSite）再 fetch-content 即吃 rules，但周期脚本仍靠本地 extract 覆盖多主题。
- cron `*/30` 跑 `fulltext_fallback.sh`（flock + docker python + psql 应用 `.sql`，done 守卫防空跑落库）；`.state` 记死链/不可修条目 id 防每轮重试；SQL 用 `$tag$...$tag$` dollar-quoting 防正文单引号炸。落库同时抬 changed_at，设备增量自动带回。**FEEDS 只含 240/241/242（2026-12-22 起 238 移除）**：BBC 全文由 crawler 入库承载 + bbc_trim 安全网；旧版把 238 留在 FEEDS 里按 `len<2000` 选条，真短页面每轮重写 +13 字节空转、反复抬 changed_at 毒化设备增量。
- 公式重文（KaTeX）全文可达 244KB（4900 号条目），是公式标记非模板噪音，属正常。

### 成员博客防盗链图：直连/下载统一带同源 Referer（2026-12-20，App 1.0.173）

症状 = 阅读页「图片加载失败」（十年之约成员 img.mrhe.net 等）。根因 = **图床防盗链按 Referer 闸**：裸请求（无 Referer）一律 567 错误页；带同站 Referer（`https://www.mrhe.net/` 或同源 `https://img.mrhe.net/`）即 200/206；带外站 Referer（example.com）仍 567；UA 无关（浏览器 UA 无 Referer 也 567）。**Miniflux 代理不转发客户端 Referer、上游也不加** → 代理链对这类图必 567（nginx 缓存也暖不了，img_warm 无 Referer 同样 567）。修法在 App：`imageRequestHeaders` 对**直连（非 /proxy/）URL 统一加同源 Referer** `scheme://host/`（sinaimg 仍特判 weibo Referer）；race/direct 首跳直连即 200，proxy 模式失败兜底直连也带 Referer。所有下载/入队路径（画廊另存/复制、磁盘缓存 enqueue、预取）本就经 `imageRequestHeaders`，一处改全链路生效。实测 sina 带/不带同源 Referer 均 206 无回归。

### 聚合源相对路径图片：extract 落库前补全+代理（2026-12-16，240/242 号源）

症状 = 聚合源文章阅读页「图片加载失败」。根因 = **兜底脚本的 extract/wp 路径经 psql 直写正文，绕过了 Miniflux sanitizer**：原博客（如 tortorse.com）正文里的 `<img src="/wp-content/...">` 是根相对路径，原样落库；Miniflux 代理改写只处理绝对地址，相对地址不进代理。App `parseHtmlBlocks` 以 articleLink（聚合域 foreverblog.cn / blogsclub.org）为 base 补全 → `https://www.foreverblog.cn/wp-content/...` → **404**（实测），且该 URL 非 `/proxy/` 地址、兜底链为空 → 必坏。正确地址在原博客域（实测 200）。

- **Miniflux 原生路径无此问题**（2.3.6 源码核实）：crawler 与 fetch-content 都走 `scraper.ScrapeWebsite` 拿**跟随 302 后的最终 URL** 作 `webpageBaseURL`，`sanitizer.SanitizeHTML` 按它把相对地址补成绝对（`internal/reader/processor` + `sanitizer`），再 `MEDIA_PROXY_MODE=all` 代理化。所以 crawler 抓的多数文章正常，**只有兜底脚本直写的条目带相对路径**。（早前「fetch-content 不补相对地址」为旧版实测，2.3.6 已按最终 URL 补全。）
- **修法 = 兜底脚本落库前自己补全+代理**（`fulltext_fallback.py` 的 `proxify_images`，事件驱动、不新增 cron）：以 `external()` 跟随 302 得到的最终 URL 为 base，img `src`/`srcset` 与 video `poster` 补全后**用 `MEDIA_PROXY_PRIVATE_KEY` 签名成代理 URL**（进 imgcache 磁盘缓存与 img_warm 预热）；video/audio/source 的 `src` 只补全为绝对地址**不代理**（视频不走服务器代理，直连播放）。代理 URL 格式 = `BASE_URL/proxy/<b64url(HMAC-SHA256(key,原址))>/<b64url(原址)>`，与 Miniflux `internal/mediaproxy.ProxifyRelativeURL` 一致（openssl 与 Python 双实现签名逐字相符）。key 从 `.env` 读，缺 key 时只补全不代理。
- **存量 8 条已修**（4900/7513/7517/7524/7525/7535/5053/5077，240×6+242×2）：取现有正文按最终 URL 补全+代理后 `UPDATE entries ... changed_at=now()`，设备增量重拉即生效；7517 封面经公网代理实测 200（缓存命中 0.47s）。5077 的 blogsclub `/jump` 302 首轮偶发断连，重试即通。修完全库 `content LIKE '%src="/%'` 计数 = 0。

### 作者兜底：entries 行级触发器（2026-12-18，两轮拍板）

需求 = 日期行永远有名字、不显占位邮箱，新源零窗口覆盖。首版把空/占位 author 补成订阅标题，用户指出这等于把「出版方」写进 author、凭空造出一堆假作者（IT之家·最新/十年之约/BBC/b站纪录片四源无逐篇作者）→ **二版改「只清不填」**：触发器 `/opt/rss/author_fill_trigger.sql`（`BEFORE INSERT OR UPDATE ON entries`）只把含 `contact@rsshub.app` 的 author 就地清成空；空 author 不动，真实作者（源站逐篇署名、账号昵称、抖音昵称/NHK 品牌名补丁、`obaby@mars` 这类邮箱形昵称）一字不动。显示名字由客户端既有兜底保证（空 author → 订阅标题，reader.dart metaName），零窗口、库里不造假作者。author 来源三路：源站逐篇 author/dc:creator（博客聚合/纽约时报/RFI/煎蛋等）、账号昵称（b站/微博/抖音路由或补丁）、RSSHub feed 级默认联系邮箱（占位，清除对象）。

- 验证先例：事务内临时行测 INSERT/UPDATE 三形态后 ROLLBACK（占位→空、空保持、真实不动）。
- 首版触发器写下的 3 条假作者（BBC 238）按用户拍板回清为空（2026-12-18）；其 changed_at 本就被轮询抬过，设备无额外重拉负担。
- **存量不回填**（用户拍板旧的先不管）：237 源 166 条已于同日按源修好（路由补丁 + SQL 回填）；其余源存量空/占位 author 维持现状，客户端空 author 仍兜底订阅标题显示。
- **备份/恢复**：data-only 三表 dump 不含触发器；SQL 文件随 `/opt/rss` 全量 tar 入配置包，`restore_config.sh`（见「配置备份与迁移恢复」）导入三表后重放该 SQL（2026-12-18 已加，`restore_config.sh.bak-authorfill` 备份）。Miniflux migration 不动触发器；万一丢失重放 `docker exec -i rss-postgres-1 psql -U miniflux -d miniflux -f - < /opt/rss/author_fill_trigger.sql`。

### 路径 B：rssReader App（本仓库客户端，1.0.6 起 Miniflux 后端模式）

**2026-12-06 拍板：App 不再客户端直抓，改为 app ← Miniflux ← RSSHub。** 服务器是唯一权威：订阅、分组、已读状态都在 Miniflux 上，App 只从服务器拉取镜像到本地 SQLite（离线可读、中文搜索走本地 plainLower+instr——服务器 Postgres english 分词对中文无效）。多设备一致性由服务器天然保证，原 S3/WebDAV 云同步已随 1.0.6 撤下。

配置：设置 → 「服务器」卡片，填 Miniflux 地址（公网 **`https://rsshub-miniflux.afreto.top`**，家里局域网 `http://192.168.31.122:8080`）与账号密码（`.env` 里的 admin），点「保存并验证」（走 `GET /v1/me` 验通才落库，密码明文存本地 settings 表不上云）。换服务器/账号会清空本地镜像重新拉取。CORS 为 `*`，web 端可直连。

- **刷新只拉服务器最新**（`GET /v1/entries?order=changed_at&direction=asc&changed_after=<游标>`，100/页增量），不触发服务器抓取；服务器自适应轮询（热门源约 1h、冷源最长 24h）。启动 + 手动 + 每 30 分钟。
- **订阅管理**（设置 → 订阅管理 → 打开管理页）：整表展示服务器全部订阅（`GET /v1/feeds` 上游无分页、全量返回，是既有分页契约的例外）；编辑（含 URL）/删除/添加都直接写服务器（PUT/DELETE/POST），对所有设备生效；抓取失败的源带红色徽标（失败次数 + 最近错误）。分组 = Miniflux 分类 1:1，重命名分组写服务器分类。侧栏「编辑订阅」弹窗 URL 仍只读。
- 已读/全部已读即时推服务器（单条 `PUT /v1/entries`、按源/分类/用户 `mark-all-as-read`）；离线时进本地队列，下次联网按序补推。
- OPML 导入导出走服务器（`POST /v1/import`（重复 URL 自动跳过）/ `GET /v1/export`），不再需要 `127.0.0.1:1200` → 公网前缀替换。
- 本地文章缓存按入库时间（服务器 created_at）保留 180 天（2026-12-28 起，原 90 天，与服务器保存窗一致），未读也删，只影响本地、不动服务器。
- 升级 1.0.6 时本地旧直抓文章库整体清空（保留外观等 settings），首次配置后从服务器重建镜像。

**RSSHub 对 App 不再需要直接可达**（App 只连 Miniflux 18080）；下文 frp 暴露 11200 的配置保留给其它直抓客户端用。

**2026-12-06 已按方案 1 暴露 RSSHub**：frpc 加了 `rss-rsshub-1200`（127.0.0.1:1200 → ECS 11200），直抓客户端 feed URL 前缀用 **`http://121.40.66.234:11200`**（已实测 readhub/topic 200、30 条 item）。RSSHub 由此无鉴权公开到公网，介意在 ECS 安全组限源 IP。两种暴露方式备查：

1. **frp 公网**（在外也能用）：`/etc/frp/frpc.toml` 加一段 tcp 代理（照抄 `rss-miniflux-8080` 那段，`localPort = 1200`、选个空闲 `remotePort`），重启 frpc；feed URL 用 `http://121.40.66.234:<remotePort>/...`。注意这会把 RSSHub 公开到公网（无鉴权），介意的话在 ECS 上加防火墙限源 IP。坑：ssh 本身走 frp，`systemctl restart frpc` 会掐断当前 ssh 连接（`closed by remote host`），属预期，重连再验证即可。
2. **仅家里局域网**：compose 里 RSSHub 的 `LISTEN_INADDR_ANY` 改 `"1"`（监听 0.0.0.0）后 `docker compose up -d rsshub`；feed URL 用 `http://192.168.31.122:1200/...`（WSL mirrored，家里 IP 变了跟着变）。

给服务器加源时 RSSHub URL 用服务器视角的 `http://127.0.0.1:1200/...`（容器网络内可达），改 readhub 条数补 `?limit=50` 同理在订阅管理页改 URL 即可。

## b站 Cookie 维护

- 症状：b站源批量 500，RSSHub 日志见 `412` / `-352 风控校验失败` / `v_voucher` → Cookie 过期或失效。
- 换新：浏览器登录 bilibili.com → F12 → Network 任一请求 → 复制完整 Cookie 请求头（须含 `SESSDATA`、`bili_jct`、`buvid3`、`DedeUserID`），整串替换 `/opt/rss/bili_cookie.env` 里 `BILIBILI_COOKIE_<DedeUserID>=` 的值（DedeUserID 变了连变量名一起改），然后 `cd /opt/rss && docker compose up -d rsshub`。
- Cookie 只放服务器与备份包，**不进 git、不写进本仓库任何文件**。

## 微博 Cookie 维护（2026-12-10，App 1.0.106 配套）

- 背景：m.weibo.cn 匿名 API 软风控（见「微博系统卡片」节），App 取视频流「老是拿不到」。用户拍板：**App 内扫码登录 + 服务器 RSSHub 登录 Cookie 双管齐下**；App 侧实现见仓库 instructions「微博登录」条，服务器 cookie 只管 RSSHub 抓 feed，两边 cookie 独立。
- 部署：`/opt/rss/weibo_cookie.env`（umask 077，`WEIBO_COOKIES=<整串 cookie>`，须含 `SUB`/`SUBP`），compose rsshub `env_file` 引入（bili/douyin 先例）。**RSSHub 原生支持，无需路由补丁**：`config.weibo.cookies` 直接当 Cookie 头发给 m.weibo.cn；user 路由缓存键 `weibo:user:index:<uid>:<md5(cookies)>`，换 cookie 自动绕开旧缓存、**无需清 redis**。
- Cookie 来源：集成浏览器扫码登录 weibo.com → CDP `Network.getAllCookies` 导出 weibo.com/weibo.cn 域 cookie（douyin 先例：`browserContext.cookies` 在集成浏览器不可用，只有 CDP 通）。**weibo.com 域的 SUB/SUBP 对 m.weibo.cn 直接生效**（passport 共享，实测 `api/config` login:true）。
- 寿命 ≈30 天（`ALF`−`SSOLoginState`=2592000 秒）；过期症状 = 微博源红徽标、RSSHub 报 `Cookies expired. Please update WEIBO_COOKIES`（ok=-100）。重扫码导出、整串替换 env 值，`cd /opt/rss && docker compose up -d rsshub`，再对微博源逐个 `PUT /v1/feeds/<id>/refresh`。**名义未到期≠有效**：2026-12-25 号1 ALF 还剩 23 天已被服务端作废（config login:false，15 个微博源齐红），登录态以 `api/config` 探测为准；旧 cookie 已死时扫码续期走 confirm 人工确认流（见「扫码续期服务」）。
- **续期捷径（2026-12-17 实证）**：App 内扫码登录的 cookie（mac 本机 `~/Library/Application Support/com.afreto.rssReader/rss_reader.sqlite` settings 键 `weibo.cookie` 整串）可直接当服务器 `WEIBO_COOKIES` 用——miniblog 扫码拿的 weibo.cn 域 SUB 对 m.weibo.cn 同样生效（api/config login:true 验证后整串经 ssh stdin 写入 env，凭据不落 shell 历史），无需集成浏览器重扫码。App 里刚扫过码时优先走这条。
- env_file 格式坑同 douyin：值无引号、**禁止 `. source`**（分号把 cookie 片段当命令执行），取值用 `sed -n 's/^WEIBO_COOKIES=//p'`。
- Cookie 只放服务器与备份包，**不进 git、不写进本仓库任何文件**。

## Twitter/X Cookie 维护（2026-12-25，1 号源 @秋水逸冰 首次配凭证）

- 症状：twitter 源长期红徽标（此前累计 110 次失败），Miniflux 报 RSSHub 503，RSSHub 日志 `x.com shows logged-out visitors no posts`——x.com 对未登录访客不给时间线内容，路由必须带登录 Cookie，无凭证时永远失败。
- 部署：`/opt/rss/twitter_cookie.env`（600，`TWITTER_AUTH_TOKEN=<auth_token>`），compose rsshub `env_file` 引入（bili/weibo 先例）。**只需 `auth_token` 一个 cookie**（登录态 x.com 的 40 位 hex），RSSHub 设 cookie 后请求 x.com 自动获取 `ct0`，无需手工配 ct0/guest_id 等其它字段；缓存键 `twitter:cookie:<token>`，换 token 自动绕开旧缓存、无需清 redis。
- Cookie 来源：浏览器登录 x.com → F12 → Application → Cookies → 复制 `auth_token` 值。复制后**别在该浏览器退出登录**（登出会使该 token 失效）；改密/服务端作废同样会提前失效，以红徽标+RSSHub 日志为准。
- `cookie_health.py` **不查 Twitter**（只查 bili/weibo/douyin），扫码续期服务也无 twitter 流程；失效时手动换 token → `docker compose up -d rsshub` → `PUT /v1/feeds/1/refresh`。
- env_file 格式坑同 douyin/weibo：值无引号、禁止 `. source`，取值用 `sed -n 's/^TWITTER_AUTH_TOKEN=//p'`。
- Cookie 只放服务器与备份包（backup_config.sh tar 整个 /opt/rss 已覆盖），**不进 git、不写进本仓库任何文件**。

## 运维速查（服务器上）

```bash
cd /opt/rss
docker compose ps                 # 状态
docker compose logs -f rsshub     # 或 miniflux
docker compose up -d              # 改完 compose 后应用
docker exec rss-postgres-1 psql -U miniflux -tAc \
  "select id,title,left(parsing_error_msg,80) from feeds where parsing_error_msg<>''"  # 失败源
```

## 配置备份与迁移恢复（按需，2026-12-07 拍板）

口径：**文章/已读/收藏数据可丢，配置+订阅必须可迁移可恢复**。不做定时任务、不自动上云：用户对 agent 说「要备份」，agent 执行：

```bash
ssh -p 2222 -o HostKeyAlias='[test-ecs.kekeyuyin.com]:2222' root@121.40.66.234 '/opt/rss/backup_config.sh'
scp -P 2222 -o HostKeyAlias='[test-ecs.kekeyuyin.com]:2222' root@121.40.66.234:/tmp/rss_config_<输出里的时间戳>.tar.gz ~/Downloads/
```

备份包落 `~/Downloads/` 由用户自己上传夸克网盘保管；**2026-12-08 起「要备份」= RSS 包 + WebDAV（ECS）包两个一起取**（ECS 包见下节）。包内含凭据（.env、bili/douyin/weibo Cookie、frp token、dufs 账号、frps token），**不进 git、不发任何第三方服务**。同日多次带 `_HHMM` 时间戳不覆盖。

包内容（约 45KB）：

| 内容 | 说明 |
| --- | --- |
| `/opt/rss` 整目录（排除 `*.log`/`*.state`/`__pycache__`） | compose.yaml 与历史 .bak、.env、bili_cookie.env、douyin_cookie.env、weibo_cookie.env、imgcache.conf（图片缓存**配置**；30GB 缓存数据可再生不备）、img_warm / bili_doc_new 脚本与 .cron、patches/、feeds/ 自制源 XML、OPML、备份/恢复脚本自身 |
| `/etc/frp/frpc.toml` + `frpc.service` + `/usr/local/bin/frpc-route.sh` | 穿透映射、自启 unit、绕 Clash fake-ip 的 ECS 直连路由脚本 |
| docker/apt 代理配置、`/etc/wsl.conf`、`win_wslconfig` | 出网走 Clash 与 WSL mirrored 网络；win_wslconfig = Windows 侧 `C:\Users\<用户>\.wslconfig` |
| `crontab.txt` | root crontab 快照（img_warm / bili_doc_new 定时任务） |
| `miniflux_config.sql.gz` | users/categories/feeds 三表数据（含每源 crawler/scraper_rules 与用户设置）+ 序列 setval，头部带 `TRUNCATE public.feeds, public.categories, public.users CASCADE`；**不含文章/已读/收藏** |

### WebDAV（ECS）配置包（2026-12-08 补）

ECS 侧脚本 `/opt/backup_webdav_config.sh`（与家里 backup_config.sh 同形态，umask 077，包内含脚本自身）：

```bash
ssh -o HostKeyAlias='test-ecs.kekeyuyin.com' root@121.40.66.234 '/opt/backup_webdav_config.sh'
scp -o HostKeyAlias='test-ecs.kekeyuyin.com' root@121.40.66.234:/tmp/webdav_config_<输出里的时间戳>.tar.gz ~/Downloads/
```

包内容（约 6KB）：`docker inspect webdav / couchdb-caddy-1` 全量 JSON（dufs 鉴权规则与完整 run 参数、Caddy 挂载）、`/opt/couchdb/Caddyfile`（**webdav 反代在 couchdb 共享 Caddy 实例里**，不是独立容器）、`/etc/frp/frps.toml` + `frps.service`、`/opt/webdav_uploader.pass`、root crontab 快照、`RESTORE.txt`（恢复顺序：frps → dufs → Caddy → GitHub secrets 重配）。**数据不入包**：`/data/webdav/updates` 由 CI/家里 cron 自动补传（本地 build_release.sh 应急）、`rssReader_history` 各设备基线重建、img/onenote 属其它应用；TLS 证书 ACME 自动重签。ECS 其它应用（postbaby/gadou/rustdesk/v2raya）不在本包范围。**Joplin Server 已清退（2026-12-31 用户拍板「弃用了删除吧」）**：/opt/joplin（app+postgres16，375M 数据）12-23 起容器已停、Caddy 无站点无公网入口，compose down + 数据打包留档 `~/Downloads/joplin_data_archive_20261231.tar.gz`（235M，sha256 与源核对一致后删服务器副本与镜像），ECS 无残留引用。**CouchDB/Obsidian LiveSync 已清退（2026-12-30 用户拍板）**：11-12 试验一次即弃用（数据 48 天零写入、本机无 Obsidian），couchdb 容器早已不在，本轮删了 Caddyfile 的 `test-ecs.kekeyuyin.com` 站点、compose 的 couchdb 服务与 `data/etc/.env`，85M 数据打包留档 `~/Downloads/couchdb_data_archive_20261112.tar.gz`（sha256 与源核对一致后删服务器副本）；**`couchdb-caddy-1` 容器与 `/opt/couchdb/` 路径名保留不改**——它是全部 kekeyuyin/afreto 域名的共享 Caddy，改名牵连备份脚本/温备配置包，不值得。迁移待办已收口（2026-12-31）：tool/gadou 已切 beijing（见切换实施记录），**api-doc/postbaby 用户拍板「不管」留 ECS 不迁**（rustdesk/img-svc 已切，openclaw 用户拍板不迁移、用时重搭，见下节）。坑：ECS 默认 shell 是 zsh，ssh 命令里 `echo ===X` 触发 equals expansion 整条中止——远端多步操作用 `ssh ... 'bash -s' <<'SCRIPT'`。

### WebDAV 温备（thunderbot，2026-12-08 拍板）

拍板：**平时仍 ECS dufs 服务（上方「不迁」拍板不变），thunderbot 跑温备**；同步范围仅 WebDAV（数据 + frps/Caddy/uploader 边缘配置），每天一次（04:10），备容器常驻待命。业务数据（Miniflux 等）本来就在 thunderbot，ECS 被回收/迁移丢的只是公网入口，不是数据。

- **同步**（thunderbot `/opt/webdav_standby/`，cron 每天 04:10，日志 `sync.log`）：`sync_webdav.sh` = 先跑 `/opt/rss/opml_backup.sh`（OPML 每日备份，见下条，失败不阻断）→ rsync `-az --delete --partial --timeout=120` 拉 ECS `/data/webdav/` → `data/`（**退出码 24 视为成功并继续本轮**，2026-12-23 用户拍板：24 = 源端文件在传输中被删除，updates prune / CI 覆盖属良性，12-18 曾因把它当失败而整天中止；其它非零仍中止，改前脚本备份 `sync_webdav.sh.bak-code24`）（**ssh 直连 ECS 公网 IP，不走 frp**，frp 抖动不影响副本新鲜度；免密 = thunderbot id_rsa 公钥已加 ECS authorized_keys，注释 `thunderbot-webdav-standby`）→ rsync 刷新 `bin/frps`（失败不阻断数据同步，保留旧版）→ 跑 ECS `/opt/backup_webdav_config.sh` 拉配置包解到 `config_latest/`（**配置也是每日定时同步**：frps.toml+unit、共享 Caddyfile、webdav/caddy 容器 inspect（含 dufs 全部账号规则）、uploader 密码、crontab、RESTORE.txt；上一代留 `config_prev/`，远端 /tmp 包拉完即删）→ `refresh_standby.sh` 按 `webdav_container_inspect.json` 的 Args 重建备容器。**单向 ECS→thunderbot，严禁反向写**。手动一轮：`flock -n /tmp/webdav_standby.lock /opt/webdav_standby/sync_webdav.sh`。首拉 687MB 实测 46s，增量秒级。
- **OPML 订阅清单每日备份（2027-01-02 用户拍板：跟温备一起、单份覆盖、ssh 直写）**：`/opt/rss/opml_backup.sh` 挂在 `sync_webdav.sh` 开头（04:10 同轮，零新增 cron）：curl Miniflux `http://127.0.0.1:8082/v1/export`（**LISTEN_ADDR=8082 不是 8080**，admin 密码读 `/opt/rss/.env`，`--noproxy 127.0.0.1` 绕 Clash）→ 校验 http 200 且含 `<opml`+`<outline`，**无效导出不推、保留远端旧副本**（远端丢失保护同源口径，连接失败分支已实测）→ 复用温备免密 ssh 直写 beijing `/data/webdav/rssReader_opml/opml.xml`（scp `.new` 后 `mv -f` 原子覆盖；不走 dufs HTTP，uploader 写权限不动、零容器重建）→ 同轮 rsync 把新文件拉回温备副本（两侧 sha256 一致已实测）。目录沿用 `rssReader_history` 命名先例，不在 dufs 匿名规则里 → **匿名读 401、仅 afreto 主账号可经 HTTP 读写**（已实测）。任何失败只记 `fail` 不阻断温备；脚本随 /opt/rss 配置包入备份。手动一轮：`/opt/rss/opml_backup.sh`。
- **备容器 `webdav-standby`**：同款 sigoden/dufs 镜像（经 ECS `docker save | gzip | ssh thunderbot 'gunzip | docker load'` 传入，避 Clash 拉镜像卡死坑）+ 同鉴权规则（每天随配置包自动对齐，ECS 改密码/规则次日自动跟上），仅两处不同：`-b 127.0.0.1`（只绑回环不对外）+ 挂载 `/opt/webdav_standby/data`；restart unless-stopped。数据是 bind 挂载，rsync 更新即时生效。已验证：匿名读 updates ✓、匿名 PUT 401 ✓、history 匿名 401 ✓、uploader 写/读/删 ✓。
- **frpc 已预配**：`webdav-dufs-5000`（127.0.0.1:5000 → ECS 15000）已进 frpc.toml（改前备份 `frpc.toml.bak-standby`），平时闲置。ECS 15000 安全组本就放行、外网可达——暴露面 = 与生产 webdav 相同的匿名只读 updates/img（写需鉴权），介意可在安全组收紧。已验证：ECS 上 `curl 127.0.0.1:15000/updates/?json` 返回备 dufs 列表、Miniflux 18080 不受影响。
- **恢复物料预置（2026-12-10 补，口径=完全可恢复、恢复零外网依赖）**：thunderbot 已备好全部非数据物料——`bin/frps`（v0.72.0，随每日同步自动跟 ECS 版本）+ 本地镜像 `sigoden/dufs`、`caddy:2`、`python:3-alpine`；frpc 二进制/unit 本就在本机。新边缘机只需装 docker、从 thunderbot 取物料即可恢复，**不需要访问 GitHub/DockerHub**（RESTORE.txt 里「去 GitHub 下 frps」是老口径，用预置的）。ECS 升级 caddy/dufs 镜像后要重传一次：thunderbot 上跑 `ssh -n root@121.40.66.234 'docker save <镜像> | gzip -1' | gunzip | docker load`（直连不走 frp；frps 二进制不用手动，次日自动跟上）。
- **验证热备（随时可跑，2026-12-23 实测全绿）**：① thunderbot `sync.log` 近几天有 `recv` + `done`（`fail` 行看 rc，24 已容忍）；② `docker ps | grep webdav-standby` 在跑、`config_latest/webdav_container_inspect.json` mtime 是当天；③ **三方 sha256 比对同一个包**——生产 `https://webdav.kekeyuyin.com/updates/rssreader/<ver>/<产物>`、随包 `.sha256` 副文件、ECS 上 `curl 'http://127.0.0.1:15000/updates/...' | sha256sum`（经 frp 拉的就是备机字节），三者相同即备机可用（实测当前在线 1.0.207 apk 三方一致）；**版本目录只认 `updates/<app小写>/` 下的最新号**，`updates/` 根目录的裸版本目录是 12-17 迁移前的残留，已于 2026-12-23 连同 `updates/updates/` 双前缀误传目录一并删除（669M，含 1.0.136~138 与 1.0.123），现行六个 app 各留最新 3 版；④ 鉴权仍生效：匿名读 200 / 匿名 PUT 401 / history 401。**ECS 默认 zsh，带 `?json` 的 URL 必须加引号或走 `bash -s`**（裸写报 `no matches found`）。副本与生产的文件数差异只应来自上次同步后的新写入，手动补一轮后应完全对齐（实测 745/146 对齐）。
- **WSL 时钟看门狗（2026-12-30 用户批准加装）**：thunderbot 宿主睡眠/重启后 WSL 系统钟会漂移（实测 12-30 快 4.5h，Windows 宿主正确；症状 = sync.log 的「04:10」实际发生在前一天深夜、配置包时间戳与 cron 名义时刻错位）。**真时间源 = `/sys/class/rtc/rtc0/{date,time}`（WSL 虚拟 RTC 跟随宿主，UTC，实测与宿主 epoch 一致）**，不要用 `hwclock`（该 unit masked，且 -s 曾把钟又推错）。机制 = `/opt/time_align/wsl_time_align.sh` 由 `/root/.bashrc` 交互 shell 顺带触发（cron 的 ssh 会话每天也会走一次 bashrc；零定时器零常驻），脚本自带 60s 节流（`/run/wsl_time_align.last`，重启自清）+ >2s 偏差才 `date -s` 回拨，修复记 `/opt/time_align/align.log`。大回拨会掐断当次 SSH 会话属预期；手动修 = 跑一次该脚本。
- **同步语义与 RPO**：updates 由 CI/家里 cron 自动补传；rssReader_history 设备离线超窗基线重建；**onenote/img 无自愈**——ECS 突然消失最多丢自上次同步后的写入（每天一次 = ≤24h，用户拍板）；计划内切换趁 ECS 还活着手动补一轮 `sync_webdav.sh`，差距收到秒级。数据 rsync 带 `--delete` 镜像语义：生产 prune（updates 只留 3 版）副本跟着删，副本体积回落属正常。

### beijing-light 主服务器（2026-12-31 核心链路已切换完成，见下「切换实施记录」；2026-12-30 用户拍板：webdav 架构与原 test-ecs 一致——dufs+数据跑公网机、thunderbot 只做温备；用户自己拨 DNS；新域名一律 afreto.top，webdav 用 `webdav.afreto.top`）

- **机器**：阿里云北京轻量 `beijing-light.afreto.top` = **39.106.190.101**（2c/**3.5G**（2026-12-31 用户升配，原 1.6G）/40G，Debian12+Docker）。**坑：机上跑着 v2raya，`curl ifconfig.me` 回的是代理出口 IP（8.222.86.225），不是本机公网 IP**——查真实 IP 用 `dig beijing-light.afreto.top @223.5.5.5`；Mac/ECS/thunderbot 三端都有 Host 嗅探型透明代理，**带 Host 头的"IP 直连探针"会被劫持路由到别的机器**，外网验证一律走真实域名 https。
- **已就位（2026-12-30 全链路实测）**：`/data/webdav` 全量数据（首拉 2.3G 86s）；`webdav` 容器 = ECS 同款 dufs 镜像+同鉴权规则（host 网络 `-b 127.0.0.1:5000`，仅 Caddy 可达；匿名读 200/PUT 401/onenote 401 已验）；`caddy` 容器 host 网络（**免疫 ECS 那个 v2raya ip_forward 陷阱**，站点 `webdav.afreto.top → 127.0.0.1:5000` + `beijing-light.afreto.top/standby_health` 健康站）；frps systemd 服务（同 token，7000 空闲待命，thunderbot 实测 7000/443/22 全通、ssh 免密 ok）。https 已验：beijing-light 健康站 Let's Encrypt 签证成功+外网 200（=80/443 放行+afreto.top 备案通过）；`webdav.afreto.top` 证书待 DNS 指过来自动签（Caddy 自动重试，切换日若退避太长 `docker restart caddy` 立即触发）。
- **每日保鲜（已成历史，切换日 cron 已删）**：beijing cron **04:40**（我定，错开 thunderbot 04:10）`/opt/webdav_standby/sync_webdav.sh`——thunderbot 同款脚本三处差异：数据落 `/data/webdav`（与 ECS 生产同路径）、JSON 解析用原生 python3、**启动参数无变化不重建容器**（`dufs_args.last` 比对，避免切主后每日 5 秒中断）；rc=24 容忍口径同 thunderbot。免密 = beijing id_rsa 公钥已加 ECS authorized_keys（注释 `beijing-webdav-standby`），ssh 需 `-o HostKeyAlias=test-ecs.kekeyuyin.com`。
- **切换日（用户拨 DNS，其余按序）**：① ECS 还活着就 beijing 手动补一轮 `sync_webdav.sh`；② **停 beijing 的 04:40 cron**（防 ECS 复活后旧数据 `--delete` 反向覆盖新主）；③ DNS：`webdav.afreto.top` 现 CNAME→test-ecs，改指 39.106.190.101（TTL 34s 秒级生效；ECS Caddy 已有同域名站点，域名本身不用新建）；④ thunderbot 温备 cron 的源改 beijing（sync_webdav.sh 的 ECS 变量与 HostKeyAlias）；⑤ 要 Miniflux/frp 链路则 thunderbot frpc `serverAddr` 改 39.106.190.101 + `frpc-route.sh`/update_mirror 硬编码 IP 同步改；⑥ App/CI 里仍写 `webdav.kekeyuyin.com` 的端点换成 `webdav.afreto.top`（ECS 死了旧域名即死，历史 markdown 图链需批量替换域名）。
- 轻量防火墙默认已放行 22/80/443（实测），**7000 也实测通**；如后续端口不通去控制台「防火墙」页放行，机器内 iptables 全 ACCEPT 不代表外面进得来。
- **rustdesk / img-svc 预置（2026-12-30 用户点名；openclaw 随后取消）**：
  - **img-svc**：beijing Caddyfile 站点 `webdav.afreto.top, img-svc.afreto.top` 同 upstream（与 ECS 同构）；切换日两个域名一起拨 DNS。
  - **openclaw 迁 thunderbot（2026-12-31 用户拍板，推翻 12-30「用时重搭」；选址依据：beijing 2.8G 余量装不下实测 RSS 1.27G 的它、会挤爆 webdav/frp 核心链路，thunderbot 16c/15G 空闲 14G）**：同版本 2026.12.2（NodeSource node24 + npmmirror），`.openclaw` 状态 42M 经 Mac 中转 sha256 三方核对；**内存闸（用户选宽裕档）**：unit `MemoryHigh=1536M`/`MemoryMax=2G`（cgroup 硬顶，爆了只杀它自己 5s 自动重启不伤宿主），堆 `--max-old-space-size=1024`、profile=lean 沿用 ECS slim。配置改 `bind=loopback`（只听 127.0.0.1，局域网不可达）、`publicOrigin=https://openclaw.afreto.top`、删 customBindHost/trustedProxies；token/模型配置原样。暴露：frpc `openclaw-gateway-18789`（127.0.0.1:18789→beijing 18789）+ beijing Caddy `openclaw.afreto.top→127.0.0.1:18789`；**beijing frps 加 `proxyBindAddr="127.0.0.1"`**（新代理只听回环，防火墙无需开 18789；旧四隧道仍公网监听但已被防火墙禁用，frps 重启后 frpc 自动重连全恢复已验）。**WSL 开机自启已补（用户批准）**：Windows 计划任务 `WSL Boot`（onlogon，wscript 隐式跑 `C:\Users\18435\wsl-boot.vbs` → `wsl.exe -d Debian --exec /bin/true` 拉活 WSL，systemd+linger 拉起全部服务）——此前 Windows 重启后 WL 不会自动起，RSS 全家同样受益。ECS gateway unit 已 stop（数据/包体留 ECS 待整体退役）。**收尾（同日）**：DNS 用户已加、证书已签、外网 https 403（无 token 正常拒绝）tls=0 验通；**微信已扫码绑定**（`openclaw channels login --channel openclaw-weixin`，QR 链接经 qrlogin 容器 segno 渲染成 PNG 给用户扫；账号 `c2675a7727aa-im-bot`，probe=enabled/configured/running，ilinkai monitor 已起并续传旧 sync buf）；模型 qwen4-max、MCP 4 server（keke-mongo/keke-redis/k8s-log/qwen-search）、weixin 插件 v2.4.10 含补丁、workshop-skills 均随 `.openclaw` 整目录迁移就位（逐项核验）。客户端网关地址改 `https://openclaw.afreto.top`（token 不变）。**登录会话坑**：`channels login` 管道接 head 会缓冲看不到 QR，用 `nohup … > /tmp/wx_login.log &` 脱管跑再 tail；重出码前先 kill 旧 login 进程防双会话。
  - **rustdesk**：`/opt/rustdesk`（compose + **同密钥** id_ed25519 + db）已搬，镜像 1.1.16 docker save/load，hbbs/hbbr **已在跑**（空转无副作用，9010-9012 外网实测通）；hbbs `-r` 已改 `rustdesk.afreto.top:9012`（原 test-ecs 备份 compose .bak-ecs）。**用户侧两步**：DNS 加 `rustdesk.afreto.top → 39.106.190.101`（现在就可加，服务已活）；RustDesk 客户端 ID/中继服务器改 `rustdesk.afreto.top`（key 不变无需重填）。ECS 侧 hbbs/hbbr **2026-12-31 已停**（restart=no + stop），客户端全部连 beijing。

#### 切换实施记录（2026-12-31，用户指令「把 test-dev 切到 beijing-light 运行」；拍板：v2raya 不迁随 ECS 退役、只上新 afreto 域名不留 kekeyuyin、DNS 用户自己拨）

- **DNS（用户拨，afreto.top 在万网解析）**：`webdav` / `img-svc` / `wall` / `rustdesk` 已 CNAME→`beijing-light.afreto.top`（**wall 已于 2026-12-31 改名 `rsshub-miniflux`，见「443 端口收敛」节；⚠️ wall 记录暂不可删——用户把 gadou/tool CNAME 到了 wall.afreto.top 作中转，删 wall 会连坐断这两个域名；要删先把 gadou/tool 改指 beijing-light 或 rsshub-miniflux**）。**`tool` / `gadou` 已于 2026-12-31 拨到 beijing 并切换完成**：两边内容 sha256 清单哈希逐一比对一致（gadou web 98 文件 `268f17…`、tool www `756deb…`，无需 rsync 补差）、`docker restart caddy` 秒签证书、外网 https 200 tls=0、ECS gadou-web 已 stop+restart=no。**`api-doc`（postbaby）用户拍板「不管」——永久留 ECS，不迁移**，ECS caddy 的 api-doc.kekeyuyin.com 站点与 postbaby 容器继续在跑。ECS 剩余在跑：postbaby / couchdb-caddy（kekeyuyin 旧域名+api-doc 入口）/ v2raya / openclaw gateway（user systemd）。验证 DNS 用 `dig <域名> @dns21.hichina.com`（权威）——Mac 本机 dig 回 Clash fake-IP（198.18.x），不可信。**beijing↔ECS 直连 ssh 已不通**（22 限公司源 IP 后 kex 被断），跨机传文件走 Mac 中转或 thunderbot。
- **beijing 新容器**：`gadou-web`（**stock caddy:2**——ECS 自制镜像 `kiwi0325/caddy:test` 的层已损坏，`docker save` 只出 8KB 空壳，容器还在跑纯属 overlay 未释放；其 Caddyfile 只是 `:8080` 静态 file_server，stock 等价替代）、`postbaby`（compose 端口绑改 `127.0.0.1:8090`）、caddy 容器重建加挂 `/opt/tool/www:ro`。Caddyfile 在 `/opt/caddy/Caddyfile`（**不是** ECS 的 `/opt/couchdb/`），含 tool/gadou/api-doc 站点。beijing docker0=172.17.0.1（ECS 是 172.19.0.1），上游一律 127.0.0.1。
- **beijing 配置备份脚本**：`/opt/backup_webdav_config.sh`（ECS 版适配：`docker inspect webdav/caddy`、Caddyfile 路径、RESTORE.txt 重写），thunderbot 温备已实测从 beijing 拉包+重建 webdav-standby 成功。
- **thunderbot 六处改**（备份后缀 `.bak-cutover-*`）：① `/etc/frp/frpc.toml` serverAddr→39.106.190.101；② `/usr/local/bin/frpc-route.sh` 直连路由 /32 同步改；③ `/opt/rss/update_mirror.py` `WD_BASE='https://webdav.afreto.top'` + cron（crontab 与 `/opt/rss/update_mirror.cron` 双处）`--add-host webdav.afreto.top:39.106.190.101`；④ `/opt/rss/compose.yaml` Miniflux `BASE_URL: http://39.106.190.101:18080`（compose up -d 已重建 miniflux）；⑤ `/opt/rss/fulltext_fallback.py` PROXY_BASE 同改；⑥ `/opt/webdav_standby/sync_webdav.sh` `ECS=root@39.106.190.101`（变量名仍叫 ECS，指 beijing；无 HostKeyAlias，beijing host key 已 keyscan 入 known_hosts）。frpc 重启用 nohup 脱管脚本（掐当前 ssh 属预期），脚本用后已删。
- **ECS 退役就绪（2026-12-31 17:59 用户拍板「直接退掉」）**：全部业务容器已 stop+restart=no（postbaby/couchdb-caddy/v2raya/webdav/gadou-web/rustdesk×2），openclaw user unit stop+disable，frps 早已 disable，**公网监听只剩 sshd:22 与 systemd-resolved:5355（系统组件）**，等用户控制台释放实例。**用户同日拍板**：postbaby 彻底弃用随 ECS 消失（beijing 的同款容器/数据/站点成了无主预置，暂留不碍事）；旧 kekeyuyin 域名（webdav/tool/gadou/api-doc/openclaw/test-ecs 均仍指 121.40.66.234）不管、断了就断了——外部引用旧域名的东西随退机失效，属预期。**最终留档** `~/Downloads/ecs_final_configs_20261231.tar.gz`（1.2M，sha256 核对一致）：postbaby 数据、couchdb/Caddyfile、gadou.env+deploy.sh、rustdesk 密钥 db、webdav_uploader.pass、backup_webdav_config.sh；openclaw 状态已在迁移时全量到 thunderbot（ECS 副本无需另备）。**退机后核对清单（已全绿）**：thunderbot 无任何 ECS 引用（frpc/route/mirror/standby/cron 全查零残留）；外网六域名 webdav/miniflux/rsshub/gadou/tool/openclaw 全部正常。**退机后可删的 DNS**：kekeyuyin 那批旧记录 + afreto 的 `wall`（先把 gadou/tool CNAME 从 wall 改指 beijing-light 再删，见上）。历史（退役前逐步停服记录）：webdav/rustdesk/frps 切换日停，gadou-web 随 DNS 切换停，其余本日全停。
- **切换动机加成**：ECS frp 对外入站 2026-12-30 13:20 起就是坏的（TCP 通但 banner/数据不回，疑 v2raya TP 劫持后回拨自身 EIP 发夹弯不通；本机回环正常）——`wall:18080` 远程访问在切换前已断，切到 beijing 即修复。**Mac→thunderbot ssh 现为 `ssh -p 2222 root@beijing-light.afreto.top`**（host key 换机需 accept-new；直连 ECS:2222 的老路已废）。
- **全链路验证（2026-12-31）**：webdav.afreto.top https 读 200/匿名 PUT 401、img-svc 200、beijing 四隧道 2222/18080/11200/15000 全监听且后端 200、Mac ssh 2222 穿 beijing 到 thunderbot ok、温备 sync+update_mirror 对 beijing 实跑成功、rustdesk 9010-9014 五端口在听、beijing RAM 647Mi/3.5Gi。
- **客户端待改（旧 kekeyuyin 端点随 ECS webdav 停服已失效）**：各 App 仓库 CI secrets 的 webdav URL→`https://webdav.afreto.top`（uploader 密码不变，在 beijing `/opt/webdav_uploader.pass`）；App 内硬编码更新镜像地址要发版（GitHub releases 兜底仍可用）；PicGo 图床端点、onenote/rssReader_history 同步设置、GaDou web 地址→`gadou.afreto.top`（DNS 生效后）；RustDesk 客户端中继→`rustdesk.afreto.top`（key 不变）。**rssReader 已完（2027-01-02，1.0.284）**：CI secret `RSSREADER_WEBDAV_URL` 已切、App 更新镜像与 tool/fetch_apk.sh 已发版、本机 webdav.env 已切（uploader 凭证新域验证可用）；mac 浏览记录同步设置用户已自切，其余设备在设置里各自改。
- **观察项**：ECS dufs 曾两周涨到 1.8G（zip 下载缓冲），beijing dufs 切主后同样暴露在此风险下——内存吃紧再议加 limit（需用户点头）。

#### 443 端口收敛（2026-12-31，用户指令「thunderbot 用域名区分、由 443 Caddy 代理，不想开那么多端口」；拍板：frp 控制 7000 先不动、SSH 走 22 跳板关 2222、RSSHub 用 `rsshub.afreto.top`）

- **架构**：thunderbot 的 HTTP 隧道不再各自占公网端口，统一收进 beijing Caddy 的 443，按域名分流（frp 隧道端口仍在 beijing 本机监听，只是防火墙不再对外放行）：
  - `rsshub-miniflux.afreto.top` → `127.0.0.1:18080`（Miniflux，frp 隧道 `rss-miniflux-8080`；**原名 wall.afreto.top，2026-12-31 用户拍板改名**；DNS 已加、证书已签、外网 https 401（需鉴权正常）tls=0 实测通）。
  - `rsshub.afreto.top` → `127.0.0.1:11200`（RSSHub，frp 隧道 `rss-rsshub-1200`）。**DNS 已加、证书已签、外网 https 200 tls=0 实测通（2026-12-31）**。Miniflux 抓 RSSHub 走 `http://127.0.0.1:1200`（thunderbot 本机），不依赖此域名/防火墙。
  - webdav-probe `15000`：仅温备校验内部用（beijing 本机 `curl 127.0.0.1:15000`），**无需域名、防火墙可直接关**。
  - **SSH 2222 改跳板**：Mac `~/.ssh/config` 加 `Host beijing-light`（root@39.106.190.101:22）+ `Host thunderbot`（HostName 127.0.0.1、Port 2222、**ProxyJump beijing-light**、HostKeyAlias thunderbot、accept-new）。`ssh thunderbot` 经 beijing:22 跳到本机 2222 隧道，**公网 2222 可关**。已实测 `ssh thunderbot` 通。
  - **frp 控制 7000 保留**（非 HTTP，Caddy 代理不了；用户拍板先不动 frps/frpc，收敛靠防火墙）。
- **Caddyfile 关键修复（`/opt/caddy/Caddyfile`，备份 `.bak-443-20261231`）**：顶部加全局块 `{ cert_issuer acme { disable_http_challenge } }`——只用 tls-alpn-01。**wall 反复签发失败的真正根因是双 caddy 抢 443（见下条），不是多签发者**；单签发者配置保留（少一条 http-01 失败路径，webdav/img-svc/beijing-light/wall 均此路签发成功）。
- **双 caddy 冲突根因与修复（2026-12-31 实锤，重要教训）**：`gadou-web` 也是 **host 网络**的 caddy:2，admin 同样监听 `127.0.0.1:2019` 且先启动占住——**`docker exec caddy caddy reload` 经 host 回环打到的其实是 gadou-web 的 admin**，把主 Caddyfile 灌进了它；两个 caddy 以 SO_REUSEPORT 同抢 80/443，内核按连接负载均衡 → 打到没有对应证书的进程就 `tlsv1 alert internal error`（webdav/wall 间歇性 TLS 失败、ACME 挑战视角打到错误进程报 `no active ACME challenge`，全是它）。**修复**：重建 gadou-web，`/opt/gadou/Caddyfile` 顶部加全局块 `{ admin off }`（静态 :8080 站不需要 admin，备份 `.bak-443fix-20261231`），443/2019 归主 caddy 独占；`/opt/gadou/deploy.sh` web 段同步改（stock caddy:2 + admin off，备份 `.bak-443fix-20261231`，防下次部署复发）。**排查手法**：`ss -ltnpe` 看 443 监听 inode 的 cgroup 归属，两个 docker-<id>.scope 即双容器抢端口；`docker logs <容器> | grep 'POST.*load'` 找误注入时刻。修复后外网 webdav/img-svc/wall 全 200 tls=0、update_mirror 校验通过。
- **thunderbot 三处改**（备份 `.bak-443-*`，改名再备份 `.bak-miniflux-domain-20261231`）：`/opt/rss/cookie_health.py` PUBLIC_BASE、`/opt/rss/fulltext_fallback.py` PROXY_BASE、`/opt/rss/compose.yaml` Miniflux `BASE_URL` 全改 `https://rsshub-miniflux.afreto.top`，`docker compose up -d miniflux` 重建。续期深链自动跟随 PUBLIC_BASE（qr_login_server 只拼相对路径，nginx /renew/ 经 8080 转 qrlogin，已验 404=错密钥预期）。
- **防火墙目标态（beijing 轻量控制台「防火墙」页）**：公网只留 **TCP 22（限源 IP）/80/443/7000/9010-9014 + UDP 9011**（UDP 443 可选，HTTP/3）。**RustDesk 必须 TCP 9010-9014 全放**——用户当前规则只有 UDP 9011、缺 TCP，实测中继 9012 外网被挡（经 thunderbot 直连路由验证）。wall https 确认后**删 18080**；rsshub https 确认后**删 11200**；**15000/2222 现在就可删**（内部/跳板）。2017（v2raya UI）限源或关。**已实施并外网复测全过（2026-12-31 15:12）**：用户把 2222/18080/11200/15000 四条**禁用**（保留规则可随时启用）、新增 TCP 9010-9014、22/2017 限源 116.231.107.28；thunderbot 直连视角 13 端口矩阵 ALL PASS（22/80/443/7000/9010-9014 通、四隧道端口挡），跳板 ssh/frpc/rsshub·webdav https 均不受影响。坑：**ECS→beijing 走阿里云内网路由，绕过轻量防火墙**，ECS 探针验不出外网可达性；Mac `nc -z` 被 Clash fake-IP（198.18.x）本地接受也不可信；**thunderbot 的 frpc-route.sh 直连路由（39.106.190.101/32 走物理网关）才是干净外网视角**。**2027-01-02 补**：家宽出口 IP 变了（116.231.107.28→114.92.14.204），22 连不上先查防火墙限源，用户已在控制台放行新 IP（旧规则保留）；这台 Mac 的 `~/.ssh/config` 当时缺 beijing-light/thunderbot 两条且 beijing 无本机公钥（12-31 切换在另一台机器做的），已按「443 收敛」节恢复两条 Host 并把本机 id_ed25519 公钥加进 beijing authorized_keys，`ssh thunderbot` 实测通。
- **客户端待改**：RSS App 的 Miniflux 服务器地址 `wall.afreto.top:18080` → **`https://rsshub-miniflux.afreto.top`**（换地址会清本地镜像重拉，服务器数据无损）；直抓 RSSHub 的客户端 feed 前缀 → **`https://rsshub.afreto.top`**（DNS 生效后）。
- **教训（别再犯）**：① **LE 限流 = 每域名每小时 5 次失败授权**，反复重试会烧满、`retry-after` 到了仍 429，Caddy 退避 60→120s 越拉越长——**别 hammer**；限流窗口过后 `docker restart caddy` 重置退避立即重签（`reload` 若 config unchanged 不触发）。② **AF_PACKET 原始 IPv4 抓 UDP 端口在字节 34:38**（Ethernet 14 + IPv4 20），不是 38:42（那是 UDP 长度+校验和）——曾因偏移写错误判「UDP 没到」让用户白开防火墙。③ beijing/ECS root shell 都是 zsh，`echo ==` 触发 equals expansion，远端多步一律 `ssh ... 'bash -s' <<'EOF'`，嵌套 ssh 加 `-n`。

**ECS 切换 runbook（哪天 ECS 没了/要迁，切到 thunderbot）**（应急兜底形态；有 beijing-light 热待命时优先走上面的切换日流程）：

1. 趁 ECS 还活着，thunderbot 手动跑一轮 `sync_webdav.sh` 收掉最后差距。
2. 新公网机装 frps（`config_latest/etc/frp/` 的 frps.toml + unit，**同 token**）+ caddy:2（Caddyfile 在 `config_latest/opt/couchdb/`，**webdav upstream 改 `127.0.0.1:15000`**；要保 Miniflux 入口再加 `域名:18080` 站点反代 `127.0.0.1:18080`）。
3. thunderbot：frpc.toml `serverAddr` 改新机 IP；**`frpc-route.sh` 里硬编码的 `121.40.66.234/32` 路由与 update_mirror cron 的 `--add-host` IP 同步改**；重启 frpc（掐当前 ssh 属预期）。
4. DNS：`webdav.kekeyuyin.com` 指新机（ACME 自动重签；App 更新镜像/浏览记录/onenote 与 CI secrets 全走域名，**零改动**）；`test-ecs` A 记录也指新机可保 ssh 2222 入口不变。
5. Miniflux 入口是裸 `IP:18080`：App 改一次服务器地址（清本地镜像重拉，服务器数据无损）；若第 2 步配了 `域名:18080` 反代，改用域名后以后切换零改动。
6. 想回「服务器形态」：把 `data/` rsync 上新 VPS 直接跑 dufs（同 Args、`-b` 改回），双向都通。

边界：切换后 WebDAV 可用性绑家里供电/宽带/Windows 重启（正是「不迁」拍板的原因，应急形态接受）；`kekeyuyin.com` 是公司域名，若 DNS 控制权一并收回需换个人域名（App 更新镜像地址硬编码，要发一版）。

搭建实测坑（2026-12-08）：① `ssh host 'bash -s' <<'SCRIPT'` 创建脚本时，脚本内嵌套的 ssh 会**吞掉剩余 stdin**（后续脚本内容被截断且无报错）——独立 ssh 调用加 `-n`，但 **rsync `-e` 的 ssh 绝不能加 `-n`**（rsync 协议走 stdin，加了传输直接断）；② `docker inspect` 输出是数组 `[{...}]`，解析要取 `[0]`；③ `config_latest/` 含凭据（uploader 密码、frps token、dufs 规则），目录 umask 077/700，不入 git。

### 换新机器恢复 runbook

前提：新机器 Windows + WSL2 Debian12（纯 Linux 跳过 Windows 步骤）；**ECS frps 不动**，frp 公网地址不变 → App 端零改动。

1. Windows 装 Clash 开 HTTP 代理 1087（规则分流）；包内 `win_wslconfig` 放成 `C:\Users\<用户>\.wslconfig`，`wsl --shutdown` 后重进 WSL（mirrored 网络生效）。
2. WSL 内装 docker、cron、openssh-server；frpc 二进制放 `/usr/local/bin/frpc`（github fatedier/frp release linux_amd64）。
3. 解包归位（root）：

```bash
mkdir -p /root/rss_restore && tar xzf rss_config_<ts>.tar.gz -C /root/rss_restore && cd /root/rss_restore
cp -a opt/rss /opt/
mkdir -p /etc/frp && cp etc/frp/frpc.toml /etc/frp/
cp etc/systemd/system/frpc.service /etc/systemd/system/
cp usr/local/bin/frpc-route.sh /usr/local/bin/ && chmod 755 /usr/local/bin/frpc-route.sh
mkdir -p /etc/systemd/system/docker.service.d && cp etc/systemd/system/docker.service.d/proxy.conf /etc/systemd/system/docker.service.d/
cp etc/apt/apt.conf.d/95proxy-direct /etc/apt/apt.conf.d/
cp etc/wsl.conf /etc/
systemctl daemon-reload && systemctl restart docker && systemctl enable --now cron ssh frpc
```

4. `/opt/rss/restore_config.sh /root/rss_restore`：compose up → 等 Miniflux migration 建表（120s 轮询）→ 导入三表 → 重放作者兜底触发器 SQL → 重启 miniflux → 恢复 crontab → 打印 users/categories/feeds 行数核对。**SQL 带 TRUNCATE CASCADE：在原机器上跑会清空文章与已读**，只用于新机迁移或灾难恢复。
5. 镜像：经 Clash 拉大镜像卡死时按「出网与 Docker 的坑」在 mac `docker save | ssh docker load`（chromium-bundled RSSHub 必用此法）；其余 miniflux/nginx/postgres/redis/python:3-alpine 同理。
6. 恢复后订阅/分组/每源 crawler/用户设置全回来；文章靠服务器自适应轮询重新积累（旧文章/已读/收藏不在备份内，口径接受丢失）；设备本地 180 天缓存不受影响。

### 坑与演练（2026-12-07 实测）

- `pg_dump --data-only -t ...` **已自带**所属序列的 setval，且 dump 内部 `set_config('search_path','')`——别在 dump 后追加未限定表名的 setval/查询，会报 relation does not exist（首次演练踩中后修复）。
- Miniflux 启动连不上 PG 直接退出无重试；生产 compose 靠 postgres healthcheck 门控，裸起容器演练要先 pg 就绪再 start mf。
- 恢复演练别在生产库跑：`docker compose -p rssdrill` 隔离 bridge 网络起一次性 postgres+miniflux 重放 SQL，对比生产行数。2026-12-07 通过：users/categories/feeds = 1/9/149 与生产一致、新分类序列 id 正确、crawler 设置保留。
- 旧全量备份（2026-12-06，含文章整库 pg_dump）在 mac `~/Downloads/rss_backup_2026-12-06.tar.gz`，仅留档；其手动命令见本文件 git 历史。
## 更新包 WebDAV 镜像（2026-12-07 拍板）

日常 Clash 是小水管（快节点贵不常用），GitHub release CDN 下载 apk/dmg 实测 ~65KB/s、35MB 要 ~9 分钟。方案：**安装包与版本检查都走 WebDAV 镜像优先，GitHub 作回落**（1.0.80 用户拍板：CI 传完包即提示新版，不等 release job 发布；此前 1.0.69 只改下载、检查仍等 release，用户实测「点检查更新没提示」）。

拓扑（两条写入路径互为兜底，下载全匿名）：

```mermaid
flowchart LR
    CI[GitHub Actions 四端构建<br/>push pubspec 变化触发] -->|构建完直传 包+sha256 副文件<br/>uploader 账号| W[beijing-light dufs<br/>webdav.afreto.top/updates/&lt;app&gt;/]
    LOCAL[mac 本地 tool/build_release.sh<br/>应急通道 mac/apk/web] -.->|CI 不可用时手动跑直传| W
    GH[GitHub Release 四仓<br/>rssreader/todo/onenote/postbaby] -->|家里服务器 cron */10<br/>走 Clash 慢慢拉+断点续传| S[家里服务器<br/>update_mirror.py 统一版]
    S -->|补传缺失资产| W
    W -->|匿名 GET 国内直连| APP[App 更新下载]
    W -->|匿名 GET| DL[收尾 apk 到 ~/Downloads]
```

- **ECS dufs 规则**（webdav 容器，host 网络 `-b 172.19.0.1 -p 5000`，Caddy 反代不动）：主账号 `/:rw` 不变 + `uploader:<密码>@/updates:rw`（专用上传小账号）+ `@/updates:ro,/img:ro`（匿名只读；/img 为公开图床目录，见文末「WebDAV 图床」）。**匿名 PUT 已实测 401、uploader 越界写 403**——上传必须鉴权，匿名可写=任何人能替换设备会自动安装的包（供应链投毒），禁止。凭据位置：ECS `/opt/webdav_uploader.pass`、家里服务器 `/opt/rss/webdav_uploader.env`（均 umask 077）、GitHub secrets `rssReader_webdav_url/user/pass`（仅 CI 可读）；**不入 git**。dufs 加规则要重建容器（`docker inspect` 先取原 `-a` 主账号规则再 run，host 网络/挂载照抄），中断约 5 秒。**dufs 留在 ECS、不迁 thunderbot（2026-12-08 评估后拍板不迁）**：迁移技术上可行（Caddy 反代改指 frp 回程端口、App 零改动、数据仅 ~690MB、ECS 出网上限 800Mbps 不是瓶颈），但 webdav 可用性会绑家里供电/宽带/Windows 重启（onenote 同步、浏览记录、更新镜像三个消费方），ECS 保持 24h 在线；别再提议迁移。同日晚些已建 thunderbot **温备**（standby，不改日常服务形态），见下「WebDAV 温备」节。
- **目录契约**：`/updates/rssreader/<纯版本号>/<产物名>` + 随包 `<产物名>.sha256` 副文件（64 位 hex 纯文本），如 `/updates/rssreader/1.0.72/rssReader_1.0.72.apk{,.sha256}`（2026-12-17 起统一 `/updates/<app小写>/` 子目录，todo/onenote/postbaby 同口径；此前 rssReader 独占根目录，旧版客户端仍扫根目录、靠 GitHub 回落升级，根目录旧版本目录不再更新也不再清理）；**先传包后传副文件，副文件存在=包已传完**（完整性自证，不依赖 GitHub release）。App 镜像探测与收尾 apk 取件优先 GET 副文件→下包→sha256 比对；无副文件的旧包回落「content-length==GitHub asset.size」比对。保留最新 **3** 个版本目录（家里服务器统一 cron 按 app prune，DELETE 整目录）。**占用构成（2026-12-23 实测，清理后 2.3G）**：updates 占 93%（rssreader 614M / onenote 555M / gadou 287M / todo 275M / postbaby 240M / rotate 9M，rssreader 单版 205M = apk 60 + dmg 70 + web 37 + win 37），其余 onenote 同步 93M、todo blobs 42M、img 30M、media 11M、rssReader_history 4.7M。**稳态不涨**（版本数固定、history 每天几 KB）。两处会攒垃圾：① `updates/` 根目录裸版本目录与 `updates/updates/` 双前缀目录**没有任何 prune 覆盖**（已手删，再出现按同法删）；② thunderbot `/opt/rss/update_mirror_cache/` 上传成功即删，**中断会留残包**（12-17 曾留 573M 老版本包，版本早被 prune 故永不会复用，可直接清空目录内容，cron 下轮自建）。
- **CI 直传（日常通道，1.0.102 起恢复）**：release.yml 四端 job 的 `Upload to WebDAV mirror` 步，MKCOL（405=已存在忽略）+ `curl -T` 包 + `sha256sum` 生成副文件再 `curl -T`，`continue-on-error` 不阻塞 GitHub 发布；secrets 未配置自动跳过。**单次尝试 -m 180 + 失速保护（60s <10KB/s 即断）+ 重试 1 次**：实测健康上传 90MB 仅 24s（apk）/13s（dmg），但美国 runner→国内 ECS 偶发跨洋限速（web.zip 曾 14KB/s 爬 15 分钟才断）——慢就快速失败交家里 cron 兜底，别拖住 release job（上传步在 job 内，慢上传=晚发布）。**本地应急通道**：`tool/build_release.sh <ver> [mac apk web ...]` 在 mac 宿主构建三端（**windows 跳过**，mac 构建不了）直传，凭证 `~/.config/webdav/webdav.env`（按序三值 URL/user/pass，允许空行间隔），国内直连（ECS 在国内，同家里 cron「WebDAV 国内不走代理」先例）、单次 -m 900 + 失速保护 + 重试 2 次；**本机 keystore 签名与 CI 不同，应急 apk 覆盖装 CI 签名真机报签名不一致（1.0.99~1.0.101 实证，2026-12-09 曾误判「CI 额度用完」短暂把应急当日常——public 仓 Actions 免费不限量，额度只算私有仓）**；应急上传失败时 cron 只兜 GitHub release 里有的版本，须重跑脚本查明。
- **家里服务器兜底**（`/opt/rss/update_mirror.py` 统一版 + cron */10，flock + docker python:3-alpine + `--network host`，img_warm 先例；2026-12-17 起按序补传 rssreader/todo/onenote/postbaby 四仓到各自 `/updates/<app小写>/` 子目录、各自 KEEP=3，改前脚本备份 `update_mirror.py.bak-unified`）：逐仓拉 `releases?per_page=1`（GitHub 走 Clash `127.0.0.1:1087`，WebDAV 国内**不走代理**）→ 逐资产 HEAD 镜像，缺失才下载（`/opt/rss/update_mirror_cache/` 断点续传，每轮最多 6 次尝试，下不完下轮接着下——「爱慢就慢」）→ PUT → HEAD 复核 → 删缓存 → prune 旧版本。日志 `/opt/rss/update_mirror.log`。**家里 DNS 被 Clash fake-IP 接管（webdav 域名解析成 198.18.x.x，直连必 connection reset，实测）**：docker run 必须带 `--add-host webdav.kekeyuyin.com:121.40.66.234` 钉死真实 ECS IP（国内直连仍成立，ECS 换 IP 要同步改 cron）。手动跑一轮：`flock -n /tmp/update_mirror.lock docker run --rm --network host --add-host webdav.kekeyuyin.com:121.40.66.234 -v /opt/rss:/opt/rss python:3-alpine python /opt/rss/update_mirror.py`。**2027-01-02 注**：镜像主域已迁 `webdav.afreto.top`（beijing-light），本条 kekeyuyin 域名与 ECS IP `--add-host` 钉死为迁移前历史描述；thunderbot cron 已切新域、零 ECS 引用（见「切换实施记录」）。
- **App 侧**（1.0.69 起；1.0.75 sha256 自证；1.0.80 版本检查也走镜像）：**版本检查先 GET dufs `?json` 列举 `/updates/rssreader/` 版本目录取最大号，再列举该版本目录、只认「包+`.sha256` 副文件齐全且 size>0」的资产**（副文件在=包完整，上传方先包后副文件）；当前平台无完整包/列举失败/无版本目录→回落 api.github.com latest；web 恒 GitHub。资产 url 仍指 GitHub download（作下载回落），size 取镜像 listing。下载先 GET 镜像 `<产物名>.sha256` 副文件，有效则 HEAD 包存在即走镜像（**不依赖 release 是否发布/大小**），无副文件回落 HEAD 大小比对，否则/中途失败回落 GitHub 直连（lib/update/update_mirror.dart + SilentUpdateDownload）。收尾 apk 走 `tool/fetch_apk.sh <ver>` 后台轮询：sha256 副文件为权威下包校验，**不等 GitHub release**；旧包无副文件才回落 release asset.size / GitHub 直链断点续传。

## WebDAV 图床 /img 与 PicGo 上传（2026-12-08）

`/img` 是公开图床目录：匿名只读直链 `https://webdav.afreto.top/img/<文件名>`（dufs 按扩展名回 Content-Type），写走 afreto 主账号（uploader 小账号只能写 /updates）；无自动清理，删图 = 带鉴权 DELETE。

上传入口 = 本机 PicGo（2.3.0，默认图床已切「WebDAV图床」）：拖拽/剪贴板/截图都经本地插件 `~/bin/picgo-plugin-dufs-webdav`（零依赖 node https PUT，国内直连不走 Clash，mac TUN fake-ip 下也通）。命名 `YYYYMMDD-HHMMSS-<6位hex随机>.<ext>`（时间戳+随机永不覆盖，同秒批量靠随机后缀防撞，已实测）。

- **装/改插件必须走 npm file 依赖**：在 `~/Library/Application Support/picgo/` 跑 `npm install ~/bin/picgo-plugin-dufs-webdav --save`（软链进 node_modules）。**PicGo 只加载该目录 package.json dependencies 里列出的插件，光放进 node_modules 不会被加载**（PluginLoader.load 只扫 deps；未列名时静默回落 smms，实测）。改插件代码后重启 PicGo 生效。
- **PicGo 真实配置文件 = `~/Library/Application Support/picgo/data.json`**（不是 ~/.picgo/config.json）；图床凭据在 `picBed.dufs-webdav`（文件 chmod 600，不入 git）；`picgo.db` 是 gzip 压缩 JSON 相册库。
- 脚本化上传：PicGo 常驻本地 API `POST http://127.0.0.1:36677/upload`，body `{"list":["/绝对路径.png"]}` → `{success,result:[url]}`；日志在同目录 `picgo.log`。
