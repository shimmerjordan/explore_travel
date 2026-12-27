# explore_journal — web-front (Rust)

一个薄服务，把「在浏览器里回看自己的足迹」这件事变成可能。它做四件事，
并且**不存任何用户内容**（手账、轨迹、迷雾、照片都不在这里）：

1. **单管理员登录** —— 一个 admin 账号，没有注册流程。口令用 **Argon2id** 校验，
   会话是服务端内存里的一张表（进程重启即全部失效），不是 JWT。
2. **配置保管** —— 手机端把「够用来访问你自己的云」的那部分设置推上来，服务端
   **加密存一份**（ChaCha20-Poly1305，密钥由 admin 口令派生），登录后交给 web 端。
3. **只读 WebDAV 代理** —— 浏览器没办法直接读你的 WebDAV（几乎没有 WebDAV 服务端
   发 CORS 头），网页版都从这里读，账号口令由服务端填上。写动词一律 405。
4. **静态托管 + 管理看板** —— 镜像里带着 Flutter web 产物，`/admin` 是运维看板；
   `/app/` 给手机和车机的应用内更新用。

技术栈：自己写的同步 HTTP/1.1（`src/http.rs`，每条连接一个线程，带时限和名额）+
`argon2` + `chacha20poly1305` + `ureq`。
**没有** async 运行时、**没有** 数据库、**没有** 任何系统依赖。数据是 `/data` 下的
两个小文件加一个指标文件。

## 一分钟理解安全边界

> **服务端能解密你的配置。** 这与项目早期的「零知识保险箱」设计相反，是刻意的改变：
> 保密边界从「客户端持有的密钥」换成了「admin 口令」。换来的是 web 端不必在
> JavaScript 里持有任何云凭据，也不需要用户在浏览器里再记一套口令。
>
> 具体后果：
> - **静态状态下服务端不持有明文。** 只有登录时才由口令派生出密钥放进那个会话；
>   进程重启后，没人登录就没人能解密。
> - **改 admin 口令会顺带把配置重新加密一遍**，并吊销全部会话。
> - **忘记 admin 口令 = 已存的配置永久读不出来**（没有恢复通道，这是加密的定义）。
>   出路是从手机端重新推一份配置覆盖它——服务不会卡住，只是那份旧内容没了。
> - 谁能读到 `/data`，谁就拿到了密文 + Argon2 哈希；口令弱的话可以离线爆破。

## 默认口令是 `admin` / `admin`，必须尽快改

新部署起来就是这个口令，而且**任何能连到这个端口的人都能用它登录并读走你全部
云凭据**。所以：

- 登录响应与 `/api/metrics` 都会带 `is_default_password`，看板上是一条不可关闭的
  红色横幅，改密表单就内联在横幅里。
- 手机端「更多 → 同步与备份 → 网页版服务器」也会显示同一条提醒。
- 服务端只在改密时校验长度（≥ 8 位），别把它当成口令强度策略。

## 在 NAS 上用现成镜像部署（推荐）

> **2026-09-05 起，本服务与 `ej-backend` 合并进同一个镜像同一个容器**（仓库根的
> `Dockerfile` + `deploy/supervisord.conf`，两个进程仍各自以 UID 65532 / 1000
> 运行、各写自己的数据目录）。对外端口没变（48080 / 48081）。
> **部署请用仓库根的 `docker-compose.ghcr.yml`**，不要用本目录下那份——它只保留
> 作回退与单独调试用。
>
> 从两个容器升级过来时，容器内数据目录从 `/data` 变成了 `/data/web`，第一次启动
> 会自动迁移（幂等、目标已存在时不覆盖）。**迁移前备份数据目录。**

镜像由「构建与发布」流水线**手动触发**发布（Actions 页 → Run workflow）：全部测试
通过、两套容器级冒烟（本服务的完整 API + 后端的 E2E）在 amd64 与 arm64 上各过一遍、
再验过旧数据布局的迁移之后，才把双架构 manifest 推到 GHCR。改成手动是刻意的——
每次发正式版，`latest` 都会指过来，而 NAS 上 `compose pull` 拉的正是它。预发布不动 `latest`。

有新的正式版时 `/admin` 顶部会提示。想让 NAS 自己升级，见
[docs/self-host.md](../docs/self-host.md) 的「自动升级（可选）」。

NAS 上不需要源码、不需要编译器：

```bash
sudo mkdir -p /volume1/docker/explore-journal/data && cd /volume1/docker/explore-journal
# 把仓库根的 docker-compose.ghcr.yml 拿过来，然后：
cat > .env <<'EOF'
EJ_DATA_PATH=/volume1/docker/explore-journal/data
EOF
sudo docker compose up -d
curl localhost:48080/healthz          # {"status":"ok"}
curl localhost:48081/healthz          # ok
# 浏览器打开 http://<NAS>:48080/ 看数据，/admin 是运维看板
```

合并前那句 `sudo chown -R 65532:65532 …` **不再需要**：entrypoint 每次启动都会
纠正两个子目录的属主，bind mount 也零配置可用。

**不需要任何必填的环境变量**——早先那个必填的 JWT secret 已经不存在了。

「构建与发布」这条 workflow 里 `image` job 的**运行摘要**会把同样的步骤、compose
文件内容、从两个容器升级过来的操作顺序、以及那次提交的确切镜像 tag 一起打出来，
从那里复制就是真正的一键部署。

### 端口为什么是 48080

家宽运营商普遍封禁**入方向**的 80 / 443 / 8080。改回这三个端口，家里/NAS 部署
会从公网完全连不上。兄弟服务 `ej-backend` 用 48081。

## 从源码构建

```bash
cd web-front
docker compose up -d            # 就地构建，监听 :48080

# ……或者不用 Docker
cargo build --release
EJ_DATA_DIR=/tmp/ejdata EJ_LISTEN=127.0.0.1:48080 ./target/release/web-front
```

> `EJ_DATA_DIR` 不设的话默认是 `/data`——在本机直接跑会往那个目录写 `admin.json`，
> 所以本地调试务必显式指定。

## 数据放在哪

`EJ_DATA_PATH` 选存储位置，两个 compose 文件里是同一个变量：

| `EJ_DATA_PATH` | 结果 |
|---|---|
| 不设（默认） | Docker **命名卷** —— 零宿主配置，继承镜像里 nonroot 拥有的 `/data` |
| 绝对路径 | **bind mount** —— 数据在你自己的目录里；首次启动前先 `chown -R 65532:65532 <path>`，否则容器起不来 |

里面有三个文件，都很小（总计通常不到 1 MB；自己另外放安卓安装包的话在 `app/` 下，见下）：

| 文件 | 内容 | 丢了会怎样 |
|---|---|---|
| `admin.json` | 用户名、Argon2 口令哈希、派生盐 | 退回默认 `admin`/`admin`，且**配置再也解不开**。文件还在但坏了时不会退回：服务拒绝启动，日志里写着怎么处理 |
| `config.json` | 加密后的配置密文 | 从手机端重推一份即可 |
| `metrics.json` | 计数器与 24 小时采样序列 | 只丢历史曲线 |

放在**本地文件系统**上。不要指向 NFS/SMB：落盘用的是「写临时文件 → fsync →
原子改名 → fsync 目录」，而网络文件系统对这套语义不可靠。

自检：

```bash
BUILD=1 ./scripts/docker-smoke.sh
```

它会真起容器，跑完整链路：默认口令登录 → 未鉴权全部 401 → 配置往返字节一致 →
导出脱敏 → 改密后配置仍可读（验重加密）→ 重启后会话消失而数据还在 →
代理的两种姿态。amd64 与 arm64 都跑得动（arm64 走 QEMU）。

## 配置项

两个通道：环境变量**覆盖**一个可选的 JSON 文件。改文件 + `docker compose restart`，
不用重建。

`EJ_CONFIG` 默认是**绝对路径** `/data/server.json`，不随 `data_dir` 变——它没法随，
因为 `data_dir` 本身就来自这个文件。容器里 `data_dir` 就是 `/data`，所以默认即正确；
在本机直接跑并改了 `EJ_DATA_DIR` 时，要自己显式给 `EJ_CONFIG`。

> **注意别把它和加密配置搞混。** `<data_dir>/config.json` 是 `PUT /api/config`
> 写的**用户配置密文**，不是服务端设置。早先这两者的默认路径是同一个，而且因为
> 设置里每个字段都可选，加密信封会被**解析成功**并静默退回全默认值。现在设置文件
> 改名为 `server.json`，并且未知键会让启动直接失败——指错文件或拼错键名都会当场报错
> 并告诉你差别在哪。

| 环境变量 | 文件键 | 默认 | 说明 |
|---|---|---|---|
| `EJ_LISTEN` | `listen` | `0.0.0.0:48080` | 高端口，别改回 80/443/8080 |
| `EJ_DATA_DIR` | `data_dir` | `/data` | 上面那三个文件所在目录；本地文件系统 |
| `EJ_WEB_ROOT` | `web_root` | `/web` | 静态产物目录。镜像里已经有一份；挂载同名目录可覆盖（直接挂 `build/web` 也行，先用 `scripts/pack-web.mjs` 处理一遍会小得多） |
| `EJ_APP_DIR` | `app_dir` | `/app-dist` | 镜像自带的安卓安装包与更新清单 |
| `EJ_TOKEN_TTL_SECS` | `token_ttl_secs` | `3600` | 会话有效期，**每次使用都滑动续期** |
| `EJ_TRUST_PROXY` | `trust_proxy_header` | `false` | 信任 `X-Forwarded-For`。**经 Cloudflare、自己的反代或 frp 的 `http` 类型暴露时必须开**，否则所有访客共享一个限流桶。frp 的 `tcp` 类型不会添来源，开了等于让来访者自己报家门，要保持 `0` |
| `EJ_METRICS_INTERVAL_SECS` | `metrics_interval_secs` | `60` | 采样间隔（上限 86400）。落盘是每 10 个采样点一次 |
| `EJ_MAX_CONNS` | `max_conns` | `256` | 最多同时开着多少条连接。一条一个线程，绝大多数在睡觉，100 条约占 6 MB |

`server.json` 示例：

```json
{ "listen": "0.0.0.0:48080", "trust_proxy_header": true, "token_ttl_secs": 3600 }
```

## 端点

```
GET    /                     静态产物（Flutter web）；没有这一页就回首页，缺文件回 404
GET    /app/latest.json      应用内更新的清单，免登录；格式见 docs/car.md
GET    /app/<安装包>          可断点续传
GET    /admin                运维看板（HTML，免 session —— 它自己渲染登录表单）
GET    /healthz              {"status":"ok"}

POST   /api/session          {username, password} → {ok, is_default_password, token}
DELETE /api/session          登出（并让 ej_session cookie 过期）
PUT    /api/password         {old, new}  改密 + 重加密配置 + 吊销全部会话

GET    /api/config           → 配置明文 JSON（尚无配置时是 200 {}）
PUT    /api/config           配置 JSON 对象，≤ 256 KiB
GET    /api/metrics          → 指标快照 + is_default_password
GET    /api/export?what=config|metrics|all[&secrets=1]
                             脱敏是默认；只有精确 secrets=1 才输出明文凭据
GET    /api/export-all       整台打成一个 JSON（换服务器用；配置仍是密文，含排行榜）
PUT    /api/import-all       用那个文件换掉本机数据；成功后用原来那台的口令登录

PROPFIND|GET|HEAD|OPTIONS /proxy/dav/<path>   只读 WebDAV 代理（写动词 405）
```

会话凭据两种都认：`Authorization: Bearer <token>`（原生端）或 `ej_session` cookie
（浏览器）。**两者等价**——所以在公用设备上登出失败时要清 cookie。

限流按「重放这个请求对攻击者有无收益」分桶，每 IP 每分钟：登录与改密 10 次
（爆破防护），其余 `/api/*` 120 次，`/proxy/*` 600 次，`/healthz` 120 次，
`/admin` 与 `/app/` 各 60 次，静态 1200 次。

## 弱网与省流量

- **网页产物在构建镜像时就处理好**（`scripts/pack-web.mjs`）：预先压成 br 和 gzip，文件名后面带内容编号，
  浏览器留着就不再问；画图组件和补字用的字体都在自己站上，不连任何别的网站。
- **入口页每次都问一遍**，没变只回一个空的 304；断网或服务器关着时，来过的浏览器照样打得开。
- **升级完可能先看到旧版**：来过的浏览器会先把新版下全再换过去。3 秒内下不完就先开上一版，在后台接着下，
  再打开一次就是新的。
- **能用 https 就用 https**：浏览器在 http 地址下（localhost 除外）不收 br，也不让网页自己留离线缓存。
  局域网里用 http 打开，第一次要下约 5.6 MB（https 是 3.9 MB），服务器关着就打不开。
- **WebDAV 代理边收边发**，不整份读进内存；浏览器带来的条件请求和断点原样转给你的 WebDAV。上游 25 秒没回话就报错。
- 列表、配置这类文字超过 1 KB 才压。

`/app/` 先找 `<data_dir>/app/`（容器里是 `/data/web/app/`），没有再用镜像自带的那份。只给
`latest.json` 和 `.apk`。自己放过一份就会一直盖住镜像里的，不用了记得删。

## 威胁模型

**能读到 `/data` 的人**拿到 Argon2 口令哈希与配置密文。口令够强则密文无用；
口令弱则可离线爆破后解密。这里没有任何手账/轨迹/迷雾/媒体内容。

**代理是最大的残留面**，还是默认口令时一律不代读。`/proxy/dav/*` 的目标来自**管理员自己的配置**，所以它
**允许**私网地址——家用 WebDAV 通常就在局域网里：

- 仍然拒绝环回与链路本地（云元数据 169.254.169.254 在其内），路径被约束在配置的 `webdavUrl`
  前缀内。
- 只拨校验过的 IP，连接钉在上面（挫败 DNS rebinding），重定向一律不跟随。

**慢的人拖不垮别人。** 每条连接一个线程；请求头 30 秒没发完、收发 3 分钟一点没动、两分钟后平均还不到
1 KB/s 的都会断开。大文件另有名额（总连接数的四分之三，同一个来源五分之一），占满了也还有连接留给登录、
接口和健康检查；连接满了先断让服务等得最久的那条（一直没说话、正文说好了不来、回答不收）。没登录的人
除了登录框，发什么正文都不收。

**挡不住的**是从很多地址一起来的洪水——那要靠前面的 Cloudflare 或反代。直接对外开着时
`EJ_TRUST_PROXY` 必须是 0，不然来源地址由对方说了算，上面按来源算的限制等于没有。

## 与项目早期设计的偏离

- **没有多用户、没有注册、没有 JWT。** 单 admin + 服务端会话表。
- **服务端能解密配置。** 见上面「安全边界」一节的取舍。
- **没有 SQLite。** 数据是几个小 JSON 文件，原子改名 + fsync 落盘。
- **配置是 JSON**（不是 YAML），不引额外依赖。
