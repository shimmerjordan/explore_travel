# 自建服务器 · 部署与接入

Explore Journal **不强制任何后端**：排行榜能靠二维码和组队互换，同一个 Wi-Fi 或手机
热点下组队直接互连。自建一台后端，不在一起的人也能同步排行榜，组队在任何网络下都能连通。

项目有**两个功能上互不相关的自建服务**，别把地址填串：

| 服务 | 默认端口 | 干什么 | 本文对应部分 |
|---|---|---|---|
| `ej-backend` | **48081** | 社区排行榜 + 组队中继 | 第一、二部分 |
| `web-front` | **48080** | 浏览器里回看足迹（配置保管 + 看板 + 静态托管） | 只在本文第三部分「Web 展示版接入」出现；部署见 [web-display-deploy.md](web-display-deploy.md) |

App 里排行榜和组队的「**服务器地址**」填 ej-backend（如 `http://1.2.3.4:48081`），「**网页版地址**」
填 web-front（如 `http://<NAS>:48080`）。分不清就用浏览器打开看看：能看到登录页或足迹的是
web-front；ej-backend 没有网页，打开是 404，在末尾加上 `/healthz` 会回一个 `ok`。填反了 App 也会
认出来，告诉你该填哪个。

> **2026-09-05 起两者合并进同一个镜像同一个容器**（仓库根的 `Dockerfile`，
> supervisord 带起两个进程，各自仍以 UID 1000 / 65532 运行、各写自己的数据目录）。
>
> **想两个一起要**：用仓库根的 `docker-compose.yml` / `docker-compose.ghcr.yml`
> 一条命令起完，端口仍是 48080 + 48081。容器内数据目录从 `/data` 变成
> `/data/backend` 与 `/data/web`，宿主挂载点不变，第一次启动会自动迁移旧布局
> （幂等、目标已存在时不覆盖）。**迁移前备份数据目录。**
>
> **只想要本文这一个**（例如 ECS 上只跑排行榜与中继）：下面这套流程仍然有效——
> `backends/docker-compose.yml` 保留着，起出来就是一个只有后端的容器。合并镜像里
> 另一个服务闲着也几乎不占资源（Rust 常驻十几 MB），两条路都行。

后端代码在仓库 `backends/` 目录：**一个 Node 进程、一个端口、零依赖**，
同时提供两个模块：

| 模块 | 协议 | 端点 | 开关 |
|---|---|---|---|
| 排行榜 | HTTP JSON | `/entries` `/avatars/<编号>.jpg` | `EJ_MODULE_LEADERBOARD` |
| 组队中继 | WebSocket | `/group/v2/ws` | `EJ_MODULE_GROUP` |

资源占用极小：常驻内存 ~40 MB、空闲 CPU≈0，最低配 ECS（1核1G 甚至更小）即可长期运行。

---

# 第一部分：部署 ej-backend

两条路，选一条：

- **用现成镜像**（NAS / 不想装编译环境）：`backends/docker-compose.ghcr.yml`
  直接拉 GHCR 上的多架构镜像。那份文件刻意不含 `${变量}`，可以整段粘进 QNAP
  Container Station / 群晖 Container Manager 的 YAML 框。「ej-backend 镜像（GHCR）」
  这条 workflow 的运行摘要会把它连同那次提交的确切 tag 一起打出来，从那里复制最省事。
- **从源码构建**（ECS / 想改代码）：见下面「一、准备」。

## 一、准备（源码路线）

- 一台 ECS / VPS（任何架构，能跑 Docker 即可）
- 已安装 Docker + docker compose 插件

```bash
# 把 backends/ 传到服务器
scp -r backends/ user@your-ecs:/opt/ej-backend
ssh user@your-ecs
cd /opt/ej-backend
```

## 二、启动服务

```bash
# 可选：写访问令牌（推荐公网环境设置）
cat > .env <<'EOF'
LB_WRITE_TOKEN=换成你的排行榜写入令牌
GROUP_TOKEN=换成你的组队房间令牌
EOF

docker compose up -d --build

# 验证
curl http://localhost:48081/healthz      # → ok
curl http://localhost:48081/api/status   # 模块状态 / 内存 / 在线人数
```

用现成镜像那条路不需要 `.env`：令牌直接填在 `docker-compose.ghcr.yml` 的
`environment:` 里，然后 `docker compose up -d`。

### 数据存哪

排行榜数据是 `/data/leaderboard.json`：有变化就攒 5 秒写一次，正常停容器时会先写完再退；
突然断电最多丢这 5 秒，下次有人刷新又会交上来。备份它等于备份全部服务端状态。两份 compose 的默认位置**刻意不同**：

| compose | 默认 | 首次启动前要做的事 |
|---|---|---|
| `docker-compose.ghcr.yml`（NAS 部署） | 宿主目录 `/share/Web/ej_data/backend` | `sudo mkdir -p` 它，再 `sudo chown -R 1000:1000` 它。容器以 `node`（UID 1000）运行，而 docker 会把不存在的挂载点建成 root 所有 —— 不改权限排行榜写不进去 |
| `docker-compose.yml`（源码构建 / 本地开发） | Docker 命名卷 `ej-backend-data` | 无。命名卷继承镜像里的所有权 |

两种都能换成另一种：改 compose 里挂载那一行的左边即可（绝对路径 = 宿主目录，
名字 = 命名卷）。命名卷方案下 **`docker compose down -v` 会连数据一起删掉**，
停服务请用不带 `-v` 的 `down`。

```bash
# 备份 —— 宿主目录方案
sudo tar czf ej-backend-backup-$(date +%F).tgz -C /share/Web/ej_data/backend .

# 备份 —— 命名卷方案
docker run --rm -v ej-backend-data:/data -v "$PWD":/backup busybox \
  tar czf /backup/ej-backend-data.tgz -C /data .

# 从命名卷迁到宿主目录
sudo mkdir -p /share/Web/ej_data/backend
docker run --rm -v ej-backend-data:/from -v /share/Web/ej_data/backend:/to \
  busybox sh -c 'cd /from && cp -a . /to'
sudo chown -R 1000:1000 /share/Web/ej_data/backend
```

宿主路径只能指向本机文件系统，别指向 NFS/SMB：落盘依赖原子改名 + fsync 语义，
网络文件系统对这套语义不可靠。

`/share/Web/...` 是 QNAP 上共享文件夹的真实路径（`/share/<共享文件夹名>/…`），
群晖一般是 `/volume1/docker/…`，换机器记得改。

### 主要环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `EJ_MODULE_LEADERBOARD` / `EJ_MODULE_GROUP` | 都开 | 设 `0`（或 `false`/`no`/`off`）只跑其中一半。见下方「只跑一半」 |
| `LB_WRITE_TOKEN` | 空 | 设置后提交成绩需令牌；读取始终公开 |
| `GROUP_TOKEN` | 空 | 设置后组队要带口令才能连，对应 App 里的「服务器的访问口令」 |
| `GROUP_MAX_ROOM_SIZE` | 32 | 一个房间最多同时在线几人 |
| `TRUST_PROXY` | `1`（compose 内） | 限流按来源 IP 分桶，`1` 是不管谁带来的转发头都信。直接放行端口时改成 `0`，原因见第三节方式 3 的说明 |
| `LOG_LEVEL` | info | trace / info / warn / error |

组队的其余几项（总人数、内存、限速）见 [backends/README.md](../backends/README.md) 的
「配置项」，一般不用动。

### 只跑一半

两个模块相互独立，可以只启用需要的那个。关掉的模块**不会被构造**——不注册路由、
不开文件、不起定时器，而不只是被路由绕过。

```yaml
# 只要排行榜（不需要组队中继）
environment:
  EJ_MODULE_GROUP: "0"
# 结果：/entries 正常；WebSocket 升级被拒；/api/status 里只有 leaderboard
```

```yaml
# 只要组队中继（不需要排行榜）
environment:
  EJ_MODULE_LEADERBOARD: "0"
# 结果：/group/v2/ws 正常；/entries 返回 404
```

两个都关会**拒绝启动并以非零码退出**：带零个模块占着端口会通过所有健康检查，却对
一切真实请求返回 404，那是最难定位的一类故障。

值拼错（比如 `flase`）时模块**保持启用**并在日志里告警——「你想关的还在跑」是吵闹
且可恢复的，「你想要的服务悄悄没了」才难发现。

## 三、暴露到公网（三选一，可叠加）

### 方式 1：直接放行端口

安全组放行 `48081/tcp`，客户端填 `http://ECS公网IP:48081`。
最简单，但没有 TLS——建议只在设了群组口令（组队端到端加密）时使用，
或前面自套 Nginx / Caddy 做 HTTPS，两种写法都在下面「弱网与省流量」里。

家宽 / NAS 部署要注意：运营商普遍封禁**入方向**的 80 / 443 / 8080，
所以本服务固定用高端口 48081（web-front 用 48080），别改回那三个。

### 方式 2：frpc（复用你现有的 frps）

适合 ECS 没有公网入方向、或想统一走 frps 的场景：

```bash
cp deploy/frpc.toml.example deploy/frpc.toml
vi deploy/frpc.toml          # 填 frps 地址 / 端口 / token
docker compose --profile frp up -d
```

样例里提供两种代理：
- `tcp`：客户端填 `http://frps主机:18080`。它不会告诉后端来的是谁，按来源的限流挡不住有心人，
  只给自己人用就行；地址要公开就用下面的 `http`
- `http` 虚拟主机（frps 需开 `vhostHTTPPort`）：客户端填 `http://ej.example.com`

建议开 `transport.tls.enable = true` 保护 frpc→frps 链路。这一段丢包高时换个传输方式能快
好几倍，见下面「弱网与省流量」。

### 方式 3：Cloudflare Tunnel（推荐）

免公网 IP、自动 HTTPS/WSS、自带 CDN 抗量，走的是**出**方向 443，不受入方向封禁影响。

**如果你同时也在跑 web-front**（NAS 上的常见情形）：**一条 tunnel 就能带两个服务**，
不要起两个 cloudflared。完整步骤（建 tunnel、cloudflared 的 compose、两条 public
hostname 怎么填、Cloudflare 的几条硬限制）写在
[web-display-deploy.md 的「经 Cloudflare Tunnel 暴露到公网」](web-display-deploy.md#经-cloudflare-tunnel-暴露到公网推荐)
一节，本仓库的命名约定是：

| Subdomain | 指向 | 服务 |
|---|---|---|
| `ej-front` | `localhost:48080` | web-front（浏览器回看足迹 + 看板） |
| `ej-backend` | `localhost:48081` | 本服务（排行榜 + 组队中继） |

**只跑 ej-backend** 的话，本目录的 compose 自带一个 cloudflared 旁路容器：

```bash
export TUNNEL_TOKEN=eyJ...
docker compose --profile cloudflare up -d
```

它用 `network_mode: "service:backend"`，所以面板里的 Public hostname 填
`HTTP://localhost:48081`。

客户端侧：排行榜和组队的**服务器地址**都填
`https://ej-backend.<你的域名>`（Cloudflare 默认放行 WebSocket，不用额外配置）。

> 限流按来源 IP 分桶，隔着反代要看转发头才知道来的是谁。从本机、内网连过来的
> （cloudflared、frpc、同一台机器上的 nginx）后端总会看转发头；`TRUST_PROXY=1`（compose
> 里的默认值）是连公网直接进来的也看，反代在公网另一台机器上时才非它不可。**直接放行端口时
> 应设 `0`**：那时转发头谁都能伪造，信它等于让每个来访者自选限流桶。
> 看的是 `x-forwarded-for` 里最后一个公网地址：每过一层代理就在末尾添上它看到的来源，最前面
> 的是来访者自己写的，可以随便编。里面只有内网地址时才看 `cf-connecting-ip`。IPv6 按前 64 位
> 算一家。

### 弱网与省流量

两个服务自己会压缩、会告诉手机和浏览器哪些不用再下，大文件断了能接着下，慢的人也占不住
别人的位置，这些都不用配。能不能再快一点，看丢包出在哪一段、那一段是谁在发数据：

| 你的走法 | 直接和手机说话的 | 用得上的 |
|---|---|---|
| 直接放行端口 | 跑服务的这台 | BBR |
| 自己的 Nginx / Caddy | 反向代理那台 | BBR、反向代理怎么写 |
| frp | frps 那台；frpc 到 frps 另算一段 | BBR、frp 换传输方式 |
| Cloudflare Tunnel | Cloudflare | 下面 Cloudflare 那一条 |

下面的数字是在一台机器上模拟丢包量的，你的线路会有出入，看倍数就好。

**BBR：丢包时别把速度降得太狠。** 开在往手机发数据的那台 Linux 上，只管从它发出去的 TCP：

```bash
sudo tee /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
sudo sysctl --system
cat /proc/sys/net/ipv4/tcp_congestion_control    # 要显示 bbr
```

不是 `bbr` 就是这台机器的内核没带它，删掉这个文件即可。新进来的连接马上就用它，不用重启
服务；Docker 容器另算，要重启一下容器。

**反向代理：原样转发就好。** 压缩和缓存两个服务已经做了，反向代理只要把 `Accept-Encoding`、
`If-None-Match`、`Range` 送过去，把 `Content-Encoding`、`ETag`、`Cache-Control`、`Vary` 带
回来。下面两份就是这样。端口 48081 是排行榜和组队，48080 是网页版，各写一份：

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      '';
}
server {
    listen 443 ssl;                                 # 别加 http2，原因见下
    server_name ej-backend.example.com;
    ssl_certificate     /path/fullchain.pem;
    ssl_certificate_key /path/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:48081;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header Upgrade $http_upgrade;     # 组队靠这两行
        proxy_set_header Connection $connection_upgrade;
        proxy_read_timeout 120s;                    # 默认 60 秒，对组队太紧
    }
}
```

```caddyfile
{
    servers {
        protocols h1 h3    # 去掉 h2，原因见下
    }
}
ej-backend.example.com {
    reverse_proxy 127.0.0.1:48081
}
```

- **别开 `proxy_cache`**，它会把 `If-None-Match` 和 `Range` 拦下来，「没变就不下」和断点续传
  都没了。也别写 `proxy_set_header Accept-Encoding ""`，网页会从 1.5 MB 变回 7 MB。
- **HTTP/2 在丢包时反而慢**：所有东西挤在一条 TCP 里，丢一个包后面全得等。往返 300 毫秒、
  每个方向丢 5% 时第一次打开网页，HTTP/1.1 要 45～65 秒，HTTP/2 要 92～123 秒，HTTP/3 要
  63 秒；网络好时三种一样快。HTTP/3 走 UDP，记得放行 443/udp。
- **WebSocket**：App 在前台每 20 秒、后台每 45 秒问一次「还在吗」，中间这层的读超时要比它长，
  120 秒够用。Caddy 没有这个超时，不用写；它重新加载配置时会断开所有人，App 会自己连回来。

**frp：frpc 到 frps 这段丢包时，换 `transport.protocol`。** 默认的 `tcp` 把所有人的流量放进同
一条 TCP，一起变慢。frp 0.69 实测下载速度（一个人下，和六个人一起下的总和）：

| 往返、每个方向丢包 | `tcp` | `quic` | `kcp` |
|---|---|---|---|
| 100 毫秒、不丢 | 1.3～14 MB/s | 1.6～11 MB/s | 1.4～1.6 MB/s |
| 50 毫秒、2% | 200～240 KB/s | 480～680 KB/s | 2300～2600 KB/s |
| 100 毫秒、5% | 60～80 KB/s | 150～200 KB/s | 1350～1470 KB/s |
| 300 毫秒、10% | 14 KB/s，会断开 | 12 KB/s，会断开 | 230～390 KB/s |
| 多花的流量 | 3% | 4% | 26～38% |

不丢包就别动，`kcp` 反而封了顶（往返 100 毫秒时约 1.5 MB/s）；丢一点用 `quic`；丢得多、又不
心疼那三成流量，用 `kcp`。frps 那头写上 `quicBindPort = 7000` 或 `kcpBindPort = 7000`，防火墙
和安全组放行 7000/udp，再改 frpc 的 `transport.protocol`。换成这两种以后走的是 UDP，这一段就
不归 BBR 管了。

**Cloudflare Tunnel**：和手机说话的是 Cloudflare，自己机器上的 BBR 管不到那一段。

- 面板里 Speed → Settings → Protocol Optimization，把 **HTTP/3** 打开，免费版就有，道理同上。
- cloudflared 自己默认先走 QUIC，UDP 连不通才改用 HTTP/2，一般不用动。要是老断、又怀疑宽带
  压 UDP，给那个容器加环境变量 `TUNNEL_TRANSPORT_PROTOCOL: http2` 比一比；那时走的是 TCP，
  这台机器上的 BBR 就用得上了。

## 四、运维

```bash
docker compose logs -f backend                        # 日志（只跑后端那条路）
curl -s localhost:48081/api/status                    # 在线房间/人数/转发计数/内存
docker compose pull && docker compose up -d           # 升级（现成镜像）
docker compose up -d --build                          # 升级（源码构建）
```

用合并镜像时两个服务的日志都在 `ej-app` 一个容器里（`docker compose logs -f app`），
也可以只重启其中一个而不动另一个：

```bash
docker exec ej-app supervisorctl -c /etc/supervisor/conf.d/supervisord.conf restart backend
```

钉版本（可复现、可回滚）：把 compose 里 `image:` 那行的 `:latest` 换成
`:sha-<7位提交号>`，再 `up -d`。

### 新版本提示

用合并镜像时，后端启动约 30 秒后、之后每 6 小时，取一次 GitHub Release 上最新正式版的
更新清单，和镜像自带的那份比构建号。有新版时：

- `/admin` 看板顶部出现提示条，带升级命令；
- `/api/status` 的 `update` 字段不再是 `null`；
- 容器日志里对每个新版本告警一次。

它只提示，不会自己升级。在 compose 的 `environment:` 里可以调：`EJ_UPDATE_CHECK: "0"`
整个关掉（不再出网）；`EJ_UPDATE_URL` 换一个清单地址（NAS 够不着 GitHub 时指向镜像站）。
仓库根的两份 compose 没有透传这两个变量，只写进 `.env` 不生效，要在 `environment:` 下
加一行。

单独部署的 `ej-backend` 镜像里没有更新清单，不知道自己的构建号，所以不检查也不提示。

### 自动升级（可选）

[`deploy/docker-compose.watchtower.yml`](../deploy/docker-compose.watchtower.yml) 起一个
watchtower，每天看一次 `ej-app` 的镜像有没有更新，有就拉取、重建容器、删掉旧镜像：

```bash
docker compose -f docker-compose.ghcr.yml -f deploy/docker-compose.watchtower.yml up -d
```

取舍：

- 省掉手动升级；代价是升级时间不由你挑，容器会重启一次（正在组队的会短暂掉线重连）。
- 只对 `:latest` 这类会移动的 tag 有意义。要可复现、可回滚就钉版本 tag，别起它。
- watchtower 要挂 `/var/run/docker.sock`，等于给了它宿主机的 root。
- 旧镜像会被删掉，回退要按版本 tag 重新拉。数据目录请放进 NAS 的备份任务。

安全模型速记：

- 排行榜条目自带 **Ed25519 签名**，服务器验签 + TOFU 公钥锁定 + LWW 时间戳，
  客户端拉取时还会再验一遍——服务器作恶只会被客户端丢弃数据；
- 组队在 App 里设了群组口令就是 **端到端加密**：服务器只看得到房间号（群组 ID 的
  哈希）、每个人的身份号、消息的长短和时间；
- 双令牌 + 每 IP 限流（读 60/分、写 10/分、连接 30/分）+ 单连接限速，
  防止公网扫描和滥用。

## 五、扩展新模块

模块签名 `(cfg) => ({ name, routes?, onUpgrade?, status?, shutdown? })`，
在 `server/modules/` 加文件 + `server.js` 的 `MODULES` 数组加一行即可，
路由按 `/<module>/v1/…` 命名空间。测试跑 `npm test`（含与 App 逐字节
一致的 Dart 签名交叉验证向量）。

想自己从零写一个兼容的排行榜服务端，接口契约见
[leaderboard-server-api.md](leaderboard-server-api.md)。

---

# 第二部分：客户端接入

前提：你（或朋友）已经按上面跑起后端，拿到一个地址。

## 六、排行榜接入

1. 打开 **排行榜** 页 → 右上角 **排行榜服务器**
2. **服务器地址** 填到端口为止（`http://1.2.3.4:48081`），后面不带路径
3. 服务器设置了 `LB_WRITE_TOKEN` 的话，填进 **访问口令**

以后每次打开排行榜页自动同步一次：先把别人的成绩取回来，再把自己的交上去。右上角的
**刷新** 可以随时再来一次。

- 只取前 100 名和你自己这一行，没变化就不重新下。100 个人都带头像时，第一次约 19 KB 加
  头像 0.9 MB，以后没变化 0.2 KB；交一次成绩 0.4 KB。
- 每条成绩都由本人手机上的钥匙签名，服务器和别人都改不了；取回来的每一条 App 都会再验一遍。
- 换手机请用备份功能搬过去，否则新手机的钥匙和第一次上榜时不一样，服务器不收。真丢了钥匙，
  请管服务器的人停掉服务，从 `leaderboard.json` 里删掉你那一条，再打开排行榜页就行。

> 排行榜私钥是**刻意不参与备份脱敏**的——备份是把这个身份带到新手机的唯一途径。
> 其余凭据（WebDAV 口令、各家令牌、地图与 AI 的 API 密钥）则相反：它们会从设置里
> 被剔除，只在有钥匙时才以单独加密的成员随文件走。两条路各有各的钥匙：
>
> - **备份 zip** —— 导出时现场输入的口令。换手机时记得设，否则新机器上要手工重填。
> - **云同步** —— 备份页「凭据的旅行方式」里的**同步凭据口令**。同步是后台跑的、
>   没人能输口令，所以用这个设一次的值；两台设备填同一个，凭据就会加密后随同步
>   旅行。留空则同步不带凭据。
>
> 这个同步口令本身也算凭据：不随明文设置外传，但**会**被封进带口令的备份——所以
> 在新设备上恢复一次带口令的备份，等于把这把钥匙也带过去了，不用两边各输一遍。

## 七、组队接入

1. **组队** 页 → 连接方式选 **服务器中转**
2. **服务器地址** 填同一个地址
3. 服务器设置了 `GROUP_TOKEN` 的话，填进 **服务器的访问口令**
4. 所有人填 **一样的群组 ID**。**群组口令**也要一样，强烈建议设一个：内容端到端加密，
   服务器只见密文
5. 点 **连接**。以后打开 App 会自己连上，点「断开」才停

| 能做什么 | 说明 |
|---|---|
| 看到彼此的位置 | 队友和他走过的轨迹画在你的地图上 |
| 群聊 / 私聊 | 断网时照样能发，连上自动补；对方暂时不在，24 小时内回来也收得到 |
| 对讲 | 按住说话，松手发出，最长 60 秒 |
| 一起听歌 | 把正在放的歌发给队友，开了跟播的人一起听 |
| 排行榜 | 自动互换各自的签名成绩，不用填排行榜服务器 |

同一个 Wi-Fi 或同一个手机热点下，连接方式选「同一个 Wi-Fi」就不用服务器。

连不上先点 **「测试连接」**，它走的就是真正连接时那整条路，会直接说是哪里的问题：

| 提示 | 怎么办 |
|---|---|
| 访问口令不对 | 和服务端的 `GROUP_TOKEN` 对一下，两边要一字不差 |
| 服务器在，但它前面的反向代理没有转发 WebSocket | 给反向代理加上 `Upgrade` 那几行，见「方式 1」 |
| 服务器版本太旧 | 更新服务端镜像。App 和服务端要一起升级 |
| 这是网页版的地址 | 填成 web-front 了，换成 ej-backend 的地址 |
| 连不上服务器 / 安全证书有问题 | 查地址、端口、域名和证书 |
| 队友名字下写着「群组口令和你不一样」 | 两边改成同一个，再重新连接 |

## 八、Web 展示版（web-front）接入

这条链路的方向和上面两节相反：**手机是配置的权威，往服务端推**；浏览器只读。

1. **更多 → 同步与备份 → 「网页版服务器」**
2. **网页版地址** 填 web-front 的地址（`http://<NAS>:48080`）
3. **用户名** 默认 `admin`；**密码**是服务端的 admin 口令（新部署是 `admin`）
4. 点 **「登录并推送当前配置」**

几件需要先知道的事：

- **密码不会存在手机上**，只有会话令牌会。换设备或重装要重新输入。
- 登录时会先拿一次服务器上已有的配置，**只补这台手机上没设过的**，手机自己填过、选过的
  不动，再整份上传。
- **服务端仍是默认口令 `admin`/`admin` 时会显眼提醒你去改**。手机端没有改密入口，
  改密在浏览器打开 `http://<NAS>:48080/admin` 里做（顶部横幅内联了表单）。
- 会话是绑定到某一台服务器的。改了服务器地址，界面会自动要求重新登录——这是刻意的，
  否则凭据会被推到旧主机上还显示成功。
- **语音和组队的密钥不上传**：只读的网页用不到它们，传上去只会让 admin 口令一旦失守丢得更多。

推完之后刷新浏览器，web 端登录就能拉到这份配置。**WebDAV 用户**记得先改掉默认口令：
浏览器无法直连 WebDAV（没有 CORS 头），由服务端代读，而默认口令下它不代读。
web-front 的部署、排错、安全上下文限制详见 [web-display-deploy.md](web-display-deploy.md)。

## 九、流量与省电

- 只共享位置时，每人每小时约 0.2 MB；每个方向丢两成包的烂网里也不到 0.25 MB。记录模式选
  「高性能」时约 0.4 MB。聊天几乎不占，对讲一分钟约 200 KB
- 走动时位置最快 5 秒发一次，停着不动 5 分钟一次；没在记录、也没开着地图时不发
- 切到后台后，别人的位置改成一分钟收一次，心跳放慢到 45 秒
- 断网了照样能说话，恢复后几秒到二十几秒自动补齐，不丢不重

怎么测的、和旧版比省多少，见 [backends/README.md](../backends/README.md) 的
「流量与弱网实测」。

## 十、多人共用一台服务器

- 不同群组之间完全隔离（按群组 ID 分房间）
- 一个服务器可同时服务排行榜与任意多个组队房间
- 一个房间默认最多 32 人同时在线（服务器 `GROUP_MAX_ROOM_SIZE` 可调）
