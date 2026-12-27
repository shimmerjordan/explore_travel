# explore_journal backends

自建后端，一个进程、一个端口，承载两个模块：

| 模块 | 协议 | 作用 |
|---|---|---|
| **leaderboard** | HTTP JSON | 排行榜服务器，接口见 [`docs/leaderboard-server-api.md`](../docs/leaderboard-server-api.md)。收签名成绩、只认第一次见到的公钥、按时间取新，头像单独取 |
| **group** | WebSocket | 组队中继：转发位置、聊天、对讲、正在放的歌和排行榜条目，断线的人回来能补上。内容端到端加密，服务器看不懂 |

**零运行时依赖**（纯 Node ≥20 标准库，含手写 RFC6455 WebSocket），无 node_modules。
常驻内存 ~40 MB、空闲 CPU≈0，适合最小规格 ECS。

## 目录

```
backends/
├─ server/
│  ├─ server.js            入口：HTTP 路由 + WS upgrade + 模块注册
│  ├─ lib/                 router / ws / store / ratelimit / canonical / log
│  └─ modules/
│     ├─ leaderboard.js    排行榜（HTTP）
│     └─ group.js          组队中继（WebSocket）
├─ test/                   node --test 套件（含 Dart 签名跨语言向量）
├─ deploy/                 frpc / cloudflared 配置样例
├─ Dockerfile
├─ docker-compose.yml         从源码现编
├─ docker-compose.ghcr.yml    用 GHCR 上编好的镜像部署（NAS/服务器推荐）
```

## 快速开始

```bash
# 本地跑（开发）
node server/server.js                      # http://localhost:48081

# 测试
npm test                                   # 单元/集成，含 Dart 交叉验签
./scripts/docker-e2e.sh                    # 容器级 E2E：构建镜像→全 API/数据正确性/
                                           # 中继/重启持久化（开放+鉴权两轮）

# 跑外来架构的镜像（CI 就是这么跑 arm64 的）：核对镜像架构确为目标架构，并放宽
# 依赖宿主内核如实上报的断言（QEMU 下 /api/status 的 rssMb 恒为 0）。
SKIP_BUILD=1 E2E_IMAGE=ej-app:smoke-arm64 PLATFORM=linux/arm64 ./scripts/docker-e2e.sh

# Docker（生产）
docker compose up -d --build
curl http://localhost:48081/healthz         # → ok
curl http://localhost:48081/api/status      # 模块状态/内存/在线人数
```

## 配置项（环境变量）

| 变量 | 默认 | 说明 |
|---|---|---|
| `PORT` / `HOST` | `48081` / `0.0.0.0` | 监听地址 |
| `DATA_DIR` | `/data` | 排行榜持久化目录（compose 已挂 volume） |
| `EJ_INTERNAL_TOKEN` | 空 | 合并镜像里 entrypoint 每次启动随机生成，不用设。有它时多出 `GET/PUT /internal/data`（整份榜单拿走、换上），只认本机回环来的、带这个口令的请求，给 `/admin` 的「换服务器」用；单独部署没有这两个接口 |
| `EJ_MODULE_LEADERBOARD` / `EJ_MODULE_GROUP` | 都开 | 只想跑其中一半时设 `0`（也接受 `false`/`no`/`off`）。关掉的模块**不会被构造**，不占内存也不注册路由：排行榜关了 `/entries` 返回 404，组队关了 WS 升级被拒。两个都关会**拒绝启动并以非零码退出**——带零个模块占着端口会通过健康检查却对一切真实请求返回 404，那是最难排查的一种故障。值拼错时保持启用并告警，因为「你想关的还在跑」比「你想要的悄悄没了」容易发现 |
| `TRUST_PROXY` | 关 | 限流按来源 IP 分桶。从本机或内网连过来的（cloudflared、frpc、同一台机器上的 nginx）不用设，总会看 `CF-Connecting-IP`/`X-Forwarded-For`；反代在公网另一台机器上时才要设 `1`。端口直接放到公网时**别设**，否则谁都能自己编一个来源 |
| `LB_WRITE_TOKEN` | 空 | 设置后 `POST /entries` 需 `Authorization: Bearer`；读接口始终公开 |
| `LB_READS_PER_MIN` / `LB_WRITES_PER_MIN` / `LB_AVATARS_PER_MIN` | 60 / 10 / 600 | 每个 IP 每分钟最多看几次榜、交几次成绩、取几张头像 |
| `LB_MAX_MB` | 16 | 榜单总共最多占多少内存（带头像的约六百人，不带的几万人）。满了不收新人，已经在榜上的照样更新 |
| `GROUP_TOKEN` | 空 | 设置后组队要带口令才能连（App 里「服务器的访问口令」填同一个值，可以是中文） |
| `GROUP_MAX_ROOM_SIZE` | 32 | 一个房间最多同时在线几人 |
| `GROUP_MAX_CLIENTS` | 200 | 整台服务器最多同时在线几人，满了回 503 |
| `GROUP_MAX_MEMORY_MB` | 64 | 所有房间暂存的消息和状态总共占多少内存，超了先丢最久没动静的房间 |
| `GROUP_BYTES_PER_SEC` | 131072 | 单条连接每秒最多收多少字节。超了只是读得慢一点，不断线也不丢 |
| `GROUP_CONNECTS_PER_MIN` | 30 | 每个 IP 每分钟最多连几次，超了回 429 |
| `LOG_LEVEL` | info | trace/info/warn/error |
| `EJ_UPDATE_CHECK` | 开 | 启动约 30 秒后、之后每 6 小时查一次有没有新的正式版，结果在 `GET /api/status` 的 `update` 字段。只提示不升级。`0`/`false`/`no`/`off` 关掉 |
| `EJ_UPDATE_URL` | GitHub Release 上最新正式版的 `latest.json` | 查哪个清单。够不着 GitHub 时指向镜像站 |
| `EJ_SELF_MANIFEST` | `/app-dist/latest.json` | 自己是哪一版（合并镜像自带）。读不到就报 `package.json` 的版本、`build` 为 `null`，这时没法比较，不检查 |

### 只跑一半的两个例子

```yaml
# 只要排行榜
services:
  backend:
    environment:
      EJ_MODULE_GROUP: "0"
# /entries 正常；WebSocket 升级被拒；/api/status 里只有 leaderboard
```

```yaml
# 只要组队中继
services:
  backend:
    environment:
      EJ_MODULE_LEADERBOARD: "0"
# /group/v2/ws 正常；/entries 返回 404
```

启动日志会报告实际启用了哪些模块（`modules=leaderboard+group`），
`GET /api/status` 的 `modules` 字段里也只会出现启用的那些。

## 部署

**推荐：用 GHCR 上编好的镜像**（不需要源码，不需要在目标机器上编译）。在 Actions 页手动
跑一次「构建与发布」，容器级 E2E 通过后就会发布 amd64 + arm64 双架构镜像，
`docker-compose.ghcr.yml` 就是给这种部署用的：

```bash
sudo mkdir -p /share/Web/ej_data/backend
sudo chown -R 1000:1000 /share/Web/ej_data/backend   # 容器以 node（UID 1000）运行
cd /share/Web/ej_data/backend
# 放好 docker-compose.ghcr.yml（改名 docker-compose.yml），把两个令牌填进它的
# environment（openssl rand -hex 24 生成），然后：
sudo docker compose up -d
curl localhost:48081/healthz
```

> compose 文件放在**这个服务自己的目录**里，别放到公共的 `/share/Web/ej_data`：
> 兄弟服务 web-front 的部署指引长得一样，两份 `docker-compose.yml` 落到同一个目录会
> 互相覆盖；而且 compose 用目录名当项目名，两个服务挤进一个 project 后，在那里
> `docker compose up -d --remove-orphans` 会把另一个容器当孤儿删掉。

那条 `chown` 是必须的：docker 会把不存在的挂载点自动建成 root 所有，排行榜就写不
进去。这份 compose 刻意**不使用 `${变量}`**（也因此不需要 `.env`），所以它能整段
粘进 QNAP Container Station / 群晖 Container Manager 的 YAML 框——那些图形界面不做
变量插值。

「构建与发布」流水线的**运行摘要页**会把上面这套命令连同 compose 文件内容
和本次提交对应的镜像标签一起打印出来，直接复制粘贴即可。

**数据存哪**：GHCR 那份默认是上面那个宿主目录，源码构建那份（`docker-compose.yml`）
默认是 Docker 命名卷 `ej-backend-data`。改 compose 里挂载那一行的左边就能互换：
绝对路径 = 宿主目录，名字 = 命名卷（命名卷下 `docker compose down -v` 会连数据一起
删掉）。两种都别指向 NFS/SMB。备份与迁移命令见
[docs/self-host.md](../docs/self-host.md) 的「数据存哪」。

**或者从源码现编**：

```bash
scp -r backends/ user@ecs:/opt/ej-backend
ssh user@ecs 'cd /opt/ej-backend && docker compose up -d --build'
```

三种公网暴露方式（可叠加，详见 [docs/self-host.md](../docs/self-host.md)）：

1. **直接开安全组**：放行 48081/tcp，客户端填 `http://ECS公网IP:48081`。
2. **frpc**：填 `deploy/frpc.toml` 后 `docker compose --profile frp up -d`。
3. **Cloudflare Tunnel**（推荐，免公网 IP + 自动 HTTPS/WSS）：
   `export TUNNEL_TOKEN=... && docker compose --profile cloudflare up -d`。

前面自己套反向代理的话，要让它转发 WebSocket 升级，否则 App 会说「服务器在，但它前面
的反向代理没有转发 WebSocket」。Nginx 和 Caddy 的写法、丢包高时该调什么，都在
[docs/self-host.md](../docs/self-host.md) 的「弱网与省流量」。

## 客户端对接

- **排行榜**：排行榜页 → 右上角「排行榜服务器」→ 服务器地址填
  `https://ej.yourdomain.com`，有 `LB_WRITE_TOKEN` 时把它填进访问口令。之后每次打开
  排行榜页自动同步。
- **组队**：组队页 → 连接方式选「服务器中转」→ 服务器地址填同一个 URL → 大家填一样的
  群组 ID 和群组口令 → 连接。连不上先点「测试连接」，它会说清楚是地址、证书、反向代理
  还是口令的问题。

## 组队中继协议（v2）

一条 WebSocket，全是二进制帧，整数大端。服务器只认两样东西：**状态**每人每种只留最新
一份，新的盖掉旧的；**消息**按序、送到为止、只到一次，进房间的环形缓冲。每条连接只记
两个游标（状态到哪、消息到哪），断线重连带着游标回来就能接上，没有别的补发机制。

### 端点

| 端点 | 说明 |
|---|---|
| `GET /group/v2/ws?group=&peer=&since=` | 进房间。`group` 只能是小写字母和数字（App 用的是群组 ID 去空白、转小写后 SHA-256 的前 20 位）；`peer` 是可见 ASCII，最长 128 |
| `GET /group/v2/info` | 普通 GET 回 `{"service":"explore_journal-group-relay","v":2,"auth":true\|false}`；也接受 WebSocket 升级，随即关闭，不占席位，给「测试连接」用 |
| `GET /group/v1/*` | 旧版 App，回 426「请升级 App」 |

口令放请求头 `Authorization: Bearer <口令>`，不放 URL，免得进了反向代理的访问日志；
含中文时先做百分号编码。

`since=<boot>.<stateSeq>.<msgSeq>` 是上次收到哪了。不带就是第一次来：给所有人的最新
状态，不补聊天记录。`boot` 是房间的随机号，服务器重启后会变；对不上时从头给，客户端按
（来源身份, cid）去重，并把自己的状态和没确认的消息重发一遍。

| 被拒绝 | 含义 |
|---|---|
| 400 | `group` 或 `peer` 不合法 |
| 401 | 口令不对 |
| 409 | 房间满了 |
| 426 | 旧版 App，或反向代理没有转发升级 |
| 429 / 503 | 连得太频繁 / 服务器满了 |

| 关闭码 | 含义 |
|---|---|
| 4001 | 同一个身份在别处上线了，别再自动重连 |
| 1001 | 服务器在重启 |
| 1002 / 1009 | 帧不合法 / 太大 |

### 帧

| 方向 | 帧 | 内容 |
|---|---|---|
| 客户端 → | `0x01` STATE | `[key u8][载荷]`。这种状态的最新值。一个人所有状态加起来 ≤64 KB |
| | `0x02` MSG | `[to u8][cid u32][载荷 ≤8 KB]`。`to` 是对方席位，`0xFF` 是全员。同一个 cid 重发只回 ACK，不会再转一遍 |
| | `0x03` RATE | `[秒 u8]`。别人的位置最多隔这么久给我一次，默认 2；App 退到后台时是 60 |
| 服务器 → | `0x10` WELCOME | `[boot u32][stateSeq u32][msgSeq u32][我的席位 u8]`，后面是每个队友的 `[席位 u8][在线 u8][长度 u8][身份]` |
| | `0x11` PEER | `[席位 u8][在线 u8][长度 u8][身份]`。有人来了或走了 |
| | `0x12` STATES | `[stateSeq u32]`，后面是若干个 `[席位 u8][key u8][长度 u16][载荷]` |
| | `0x13` MSG | `[msgSeq u32][来自 u8][cid u32][载荷]` |
| | `0x14` ACK | `[cid u32]`。这条已经进了房间，不用再发 |

状态的 key：0 资料、1 位置、2 正在放的歌、3 排行榜条目。只有位置受 RATE 限制，别的变了
就发。

### 载荷（服务器不看）

一层信封：没设群组口令是 `[0][明文]`；设了是 `[1][nonce 12][密文][tag 16]`，
AES-256-GCM，钥匙由口令经 PBKDF2-HMAC-SHA256 推出（5 万轮，盐 `explore_journal/v1`）。
附加认证数据：状态是 `s<key>|<身份>`，消息是 `m<cid>|<身份>`，密文挪到别处就解不开。

| 明文 | 内容 |
|---|---|
| 资料 | `[1][颜色 u32][名字 UTF-8]` |
| 位置 | `[1][时刻 u32 秒][纬度 i32 ×10⁻⁶][经度 i32 ×10⁻⁶][速度 u8 ×0.5 米/秒][方向 u8 ×360/256 度]`，后面带最近几个轨迹点，从新到旧，每点是与前一点的时间差、纬度差、经度差（变长整数，经纬度差 ×10⁻⁵ 度）。丢一两帧，轨迹也不断 |
| 文字 | `[1][时刻 u32 秒][UTF-8]`；私聊时第一个字节再加 `0x80` |
| 语音块 | `[2][时刻 u32 秒][第几块 u8][共几块 u8][时长 u16，0.1 秒][≤8000 字节]`。一段录音切成几块，每块一条消息 |

逐字节的定义在 `lib/services/group/group_wire.dart`，两边的测试（`backends/test/group.test.js`、
`test/group/group_wire_test.dart`、`test/group/relay_transport_test.dart`）锁着它。

### 上限与存活

- 每个房间暂存最近 500 条或 8 MB 消息，最久 24 小时；只在内存里，服务器重启就没了。
- 每个房间 64 个席位（含暂时离线的人），同时在线 32 人。
- 发送缓冲低于 16 KB 才接着发。慢的人只是游标落后，不占服务器内存；新的位置也不会排在
  一大段语音后面。
- 120 秒没收到任何字节就断开。App 前台每 20 秒、后台每 45 秒发一次 ping。
- App 发出消息 15 秒没等到 ACK 就换一条连接：连着丢几个包之后，TCP 重发的间隔会越拖
  越长，新连接反而快。

### 流量与弱网实测

三台客户端（开车、步行、停着各一）经真服务端跑 9 分钟：20 句聊天、两段 8 秒对讲，中途
开车的人断网 60 秒。网络单程 150±30 ms、**每个方向各丢 20%** 的包。流量按手机网卡算，
含重传和 TCP/IP 头，不含 TLS；按时长折算成每小时。旧版是中继 v1 + JSON，同一剧本。

| | 旧版 | 现在 |
|---|---|---|
| 聊天送达 | 75% | **100%**，不重复 |
| 对讲送达 | 67% | **100%** |
| 聊天延迟（两边都有网） | 中位 0.9 秒，p95 11 秒 | 中位 1.1 秒，p95 5.7 秒 |
| 断网 60 秒期间的聊天 | 全丢 | 恢复后中位 6 秒、p95 22 秒补齐 |
| 对讲从松手到对方收齐 | 18～49 秒 | 5.5～32 秒，中位 9 秒 |
| 每人每小时，照这个剧本 | 1.5～2.3 MB | 0.6～0.7 MB |
| 每人每小时，只有位置 | 660～700 KB | 190～240 KB |
| 同上，记录模式选「高性能」 | 3.4～4 MB | 310～390 KB |

不丢包时只有位置约 150～190 KB。App 退到后台后，停着的人每小时约 45 KB。

## 架构与扩展

模块签名：`(cfg) => ({ name, routes?, onUpgrade?, status?, shutdown? })`。
加新模块 = 在 `server/modules/` 放一个文件 + 在 `server.js` 的 `MODULES`
数组里加一行；路由按 `/<module>/v1/…` 命名空间（排行榜因协议文档要求
保留根路径）。

CI：`.github/workflows/build.yml` 的 `image` job（Actions 页显示为「**构建与发布**」，
**只能手动触发**；每次 push 自动跑的是 `test.yml`）。
**2026-09-05 起本服务与 `web-front` 合并进同一个镜像同一个容器**——两个进程由
supervisord 带起，仍各自以 UID 1000 / 65532 运行、各写自己的数据目录，对外端口
不变（48081 / 48080）。原先的 `backend.yml` 与 `web-front.yml` 两条流水线已合并
成一个 job：`npm test` + `cargo test` + Flutter 门禁由 `test.yml` 统一跑（红了这个
job 不启动），随后交叉编译双架构，对两个架构**各跑两套**容器级验证（本服务的完整
Docker E2E + web-front 的完整 API 冒烟），再加一步验证从旧数据布局升级的迁移，
全过之后才把双架构 manifest 推到 GHCR（`ghcr.io/<owner>/<repo>/app`）。没有任何
未经真容器验证的镜像会进 registry。
PR 只验证不发布。摘要页会列出镜像标签、digest、验证项、升级顺序与部署命令。

部署用仓库根的 `docker-compose.ghcr.yml`；本目录下那份只保留作回退与单独调试。
容器内数据目录从 `/data` 变成 `/data/backend`，第一次启动自动迁移（幂等、目标
已存在时不覆盖）。**迁移前备份数据目录。**

带宽/资源取向的取舍：

- 排行榜只给前 100 名，头像按内容编号单独取、取过就不再取。100 人各带 12 KB 头像时，
  看一次 19 KB（整份要 1.2 MB），没变化 0.2 KB，交一次成绩 0.4 KB；
- 组队消息编成一帧，发给多少人都是同一块内存；私聊只发给对方；
- 中继不解析、不重编码载荷，端到端加密不增加服务器成本；
- 数据就是一个 JSON 文件：攒 5 秒写一次，先写临时文件再改名，不引入数据库进程。
