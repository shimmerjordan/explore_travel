# Explore Journal · 旅行探索

> 一款受 **Fog of World** 启发的零后端旅行/探索 App。
> 走过即点亮迷雾，和世界迷雾双向互通；3D 地球俯瞰足迹、旅行手账、AI 旅伴、回放与统计、
> 和同行的人实时共享位置、聊天、对讲；手机和安卓车机都能装——
> **所有数据完全在你自己手里，没有任何自建后端。**
>
> **同一套 Flutter 代码**还构建出一个**只读的 Web「回忆版」**，在浏览器里重温旅程；
> 可选用一个极小的自建服务 **web-front（Rust + Docker）**：单 admin 登录，只把你的
> **设置**加密保管一份（密钥由你的 admin 口令派生），永远不碰你的原始旅行数据。

![flutter](https://img.shields.io/badge/Flutter-3.32+-02569B?logo=flutter)
![平台](https://img.shields.io/badge/平台-Android%20%7C%20iOS%20%7C%20Linux%20%7C%20Web-success)
![后端](https://img.shields.io/badge/可选后端-Rust%20%2B%20Docker-orange?logo=rust)
![license](https://img.shields.io/badge/license-CC%20BY--NC--SA%204.0-lightgrey)

[English README](README.md)

---

## 功能一览

| 模块 | 内容 |
|------|------|
| 🗺️ 地图 | 高德（默认）/ Google / OSM / 自己的奥维实例 × 标准 / 卫星，在地图左上角直接换 · GCJ-02 ↔ WGS-84 自动换算 · 底图离线优先（有缓存先画缓存，满 60 天再后台换新，最多 10 万块）· 缩放时底下一直垫着粗图，网再慢也不空屏，还差几格会说 · 打开就回到上次看的地方 · 可选双指旋转 + 指北针 · 位置点在移动（>0.5 m/s）时显示朝向箭头 |
| 🌫️ 迷雾 | 与 **Fog of World 兼容**的位图瓦片（512×512 网格、每格 128×128 块、每块 64×64 bit，赤道约 9.55 m/格）· 走过的路在数据里是**一格宽的线**，画到屏幕上是边缘柔和的走廊，各级缩放都和世界迷雾一样粗 · 自己录的、GPX 导回来的、从世界迷雾转一圈回来的，画出来**逐像素相同** · 在后台 isolate 里画成地图瓦片，平移缩放时不重新栅格化 · 黑雾 / 白雾 × 标准 / 浓，或自选颜色 · 轨迹粗细五档 · 图层可着色 · GPS 掉点自动断段 · 暗色地图模式 |
| 🌍 3D 地球 | 在最小缩放再捏一次即进入 · 昼夜纹理球（日照分界线按 UTC 实时计算）· 去过的足迹叠加成热力辉光 · 拖动旋转、捏合缩放、定位飞行 |
| 📍 记录 | Android 前台服务（锁屏 / Doze 持续记录；进程被杀、重启后若在记录则自动恢复并补齐缓冲）· 三档模式 **高性能 1s/2m · 平衡 10s/15m · 省电 30s/40m** · 每个定位先落盘再入库，断电也不丢 · 两台设备一起录同一趟，里程和次数只算一份 · **记录时相机自动跟随**（手动拖动/旋转即暂停，点定位键恢复居中）· GPS 信号格只看「能否拿到定位 + 精度」，静止不动不会掉格 |
| 🚗 车机 | 安卓车机直接装（对着坦克 400 Hi4-T 2024 款做的，还没上过真车）· 一开机自动记录，熄火前后自动分段 · 横屏和分屏各有排法，字和按钮按坐姿距离放大 · 用卫星时间，不怕车机的钟不准 · 应用内更新 · 和手机同步，见下一行 · [车机说明](docs/car.md) |
| 🔗 设备互联 | 手机和车机、手机和手机，足迹、手账、照片、设置（连同密码）**在两台设备之间直接传**，不用流量也不经过云端 · 输一次 6 位数字配对，以后在附近自己连、自己同步 · 手机热点、车机热点、同一个 Wi-Fi 都行 · 两台的日志打成一个压缩包，新版安装包也能直接送过去 · **车机**没打开应用、只要在记录就连得上，在手机上开始、停止它的记录 · **另一台手机**要两边都打开那一页：是自己的，设置全都同步；是别人的，只带服务器、组队、AI、地图这些；足迹要自己打开才并到一起 |
| 🗂️ 图层 | 增删改 / 合并 / 显示隐藏 · 每图层各自的颜色和浓淡，默认不涂色，和世界迷雾一样 · 标签 · 导入 GPX / KML / KMZ / GeoJSON，或从照片点亮 · 导出 GPX / KML |
| 🖋️ 手账 | Quill 富文本 + 内嵌图片 · 新建、看、改是同一页，写到一半自动留草稿 · 批量导入照片（每张一条，位置读 EXIF，没有就按当时的轨迹推算）· 搜标题和正文 · 地图图钉（可单个 / 全局隐藏，**导入后即时刷新**）· 全屏画廊 |
| 🧭 足迹 | 点亮了多少平方公里、占地球多少 · 去过的国家、省、市，走过的迷雾落在谁的边界里就算到过谁，在本机判断 · 去过的市在地图上整块亮起来 · 里程、出门天数、最长的一次、一天里的节律、最常去的地方 · 年度总结卡 |
| 🗓️ 时间轴 | 按天看去过哪里、待了多久、怎么走的 · 自动认出停留，拿不准的先问一句 · 地点可以改名、合并、删掉 |
| 🔥 热图 | 走得越多越亮，倾斜起来是立体的山脊 · 全部 / 今年 / 近 30 天 / 自选日期 · 去过的地方按天数缩放 |
| 🏆 排行榜 | **去中心化、签名**（每台设备一对 Ed25519 密钥）· 同一个人留最新的一份，只认第一次见到的公钥 · 点亮的面积和占地球的比例 · 组队时自动互换 · 也可以自己架服务器：打开页面自动同步一次，只取前 100 名和本机没有的头像 |
| 🤖 AI | OpenAI 兼容（硅基流动 / OpenAI / DeepSeek / OpenRouter…，可自定义 base URL）· 旅伴能看照片、能打电话 · 行程规划流式生成、可中途叫停、断了能接着写、离开页面也会写完 · 规划历史保留 30 天 · 路线画成小地图 + 能量（千卡 / 步数 / 时长）估算 |
| 🎵 歌单 | 搜歌、播放、收藏，走 GD 音乐台这一个接口 · 组队时可以一起听 |
| 🛰️ 组队 | 两种连法：**同一个 Wi-Fi 或手机热点**（设备直接互连，不用服务器）· **自建服务器中转**（`ej-backend`，在哪儿都行）· 实时位置和轨迹 · 群聊 + 私聊，没信号时照样能发 · 对讲 · 一起听歌 · **AES-256-GCM 端到端加密**（PBKDF2-SHA256 5 万轮）· 每人每小时约 0.2 MB |
| ☁️ 同步与备份 | 「更多」里单独的一页：同步、附近的设备、世界迷雾互通、网页版服务器、导入与导出，少用的收在「高级」· **导入只有一个入口**，备份、`Sync.zip`、散着的瓦片文件、GPX / KML / KMZ / GeoJSON 都认得，动手前说清里面有什么、会怎样 · 大备份用到哪份才读哪份，1 GB 的导入只多占约 200 MB 内存 · 默认带上全部内容，也可以挑 · **双向云同步**（OneDrive / WebDAV）：先并后传，只传变化的文件，断了接着传，没有变化只花一个请求 · 新增、修改、删除都会同步（按行 LWW、迷雾逐格三方合并、删除留记录，不复活也不误删）· 跨设备**图层按 uuid 重挂** · 导出会**剔除密钥字段** |
| 🌫️ 世界迷雾互通 | **直接读写世界迷雾自己的 Sync 文件夹**（OneDrive / WebDAV / 本机文件夹），两边走过的路自动补齐，打开应用时自动对一次 · 只加不减：不删它的，也不让擦掉的被它带回来 · 手工导入 `Sync.zip`、快照或散着的瓦片文件（可以先清空图层、以世界迷雾为准）· 导出成 `Sync.zip` |
| 🖼️ 图床 | GitHub 直传（公开 / 私有库）+ jsDelivr / Statically CDN · 自己的图床（兰空 / EasyImage / Chevereto / Telegraph-Image，自动认出网址）· 私有图记成 `gh-private://`，带访问令牌取回并存进磁盘缓存 · 上传前缩到长边 2560 px，去掉拍摄信息（含位置）· 断网留在队里自动续传 · 路径 `self/年/月/洲/国/省/市/标题-id/uuid` |
| 🎞️ 回放 | 一次记录一条（隔 10 分钟以上算下一次，不到 10 个点的不列）· 同一趟记进几个图层、几台设备只列一次 · 几次合起来放，也可以存成一条 · 停着不动的时间自动跳过 · 0.5–4 倍速 · 队友的路线和沿途的手账 · 做成总结卡、导出视频 |
| 👤 个人资料 | 头像（256×256 JPEG ≤30 KB，base64）· 昵称内联编辑 · peerId 复制 · 头像内嵌进排行榜与同行标记 |
| 🐞 调试模式 | 隐藏入口（「关于」页版本号连点 10 次）· 1000 条环形日志缓冲 + 过滤 / 分享 · 迷雾 / 记录诊断 · 模拟行走面板（Release 版也可用） |
| 🔒 安全 | 密钥（PAT / 令牌 / WebDAV 密码 / 群组口令）存 `flutter_secure_storage`（Android Keystore / iOS Keychain）· 备份导出与云同步都**从设置里剔除密钥**；两者都可选把密钥**单独加密**携带（随机盐 + 600k 轮 PBKDF2 + AES-GCM）——备份用导出时现场输入的口令，云同步用一个设一次的「密码口令」（后台跑，没人能输口令）。没有口令就取不出密钥 · 运行时 HTTP 守卫拒绝**明文连公网**（局域网 HTTP 仍可）· 无埋点、无遥测、无第三方分析 SDK |
| 💾 数据可迁移 | 全部数据 = 一个 SQLite（全表 UUID）+ 一个 `journal_media/` 目录 · 标准 GPX / KML / GeoJSON · 无任何厂商绑定 |
| 🌐 Web 回忆版 | 同一套代码构建到浏览器，作为**只读**展示/回忆版 · drift `WasmDatabase`（IndexedDB）· 导入备份 zip → 重温地图/迷雾/手账/3D 地球 · 可选**登录**：自建 Rust+Docker **web-front** 只保管一份**加密的设置**（你的数据仍在自己的 WebDAV/OneDrive）· 支持 **PWA 安装** · 调试模式后门可解锁编辑 · [部署指南](docs/web-display-deploy.md) |

---

## 功能详解

下面挑几个不是一句话能讲清、但很影响体验的模块展开说明。

### 🌫️ 迷雾引擎与轨迹渲染

迷雾按 **Fog of World 的瓦片格式**存储：全球 512×512 个瓦片（zoom 9），每个瓦片 128×128 个 block，每个 block 是 64×64 bit 的位图（512 字节，MSB 在前），赤道处约 **9.55 m/格**。走过的路在这张网格里就是**一格宽的线**，和世界迷雾导入轨迹时画的线一样；看上去有多粗只在画的时候决定。

相邻两个定位点相距不超过 1900 米、间隔不超过 10 分钟、速度也说得通，才连成线；精度差于 100 米的点只留在库里，不画。录制、GPX / KML 导入导出、回放、热图、队友轨迹都用同一条规则（`TrackLink`），哪个页面都不会多出一条别处没有的直线。

画的时候先把格子拉直（每个亮格挪到它与相邻亮格的重心，做两遍），再以它们为圆心画抗锯齿的圆盘：边缘平直、街角是尖的，放多大都没有一格一格的锯齿。走廊在省级视图里约 2 像素宽，16 级 22 像素，17 级 44 像素——量自世界迷雾的官方截图，各处统一从 `TrailWidth` 取。画面只取决于格子，所以同一段路无论是自己录的、GPX 导回来的，还是从世界迷雾转一圈回来的，看上去**逐像素相同**。

迷雾切成和底图一样的瓦片：后台 isolate 持有位图、负责画，界面线程只管贴。新录一个点只重画它碰到的那几张；缩放换级时旧的先顶着，等新的画好；还没画好的地方铺整片的雾，没走过的地方不会露出来闪一下。

### 📍 记录与定位的可靠性设计

- **先落盘再入库**：后台 isolate 每得到一个定位，先写进 `pending_track.jsonl`（`SampleBuffer`），再告诉界面。锁屏、Doze、界面被系统收走时照样在攒；界面回来、冷启动、重新开始记录时整批收进库。
- **两条路，一个结果**：界面实时收到的和事后整批补收的，走同一套判断（`Trail`：是不是噪点、跟不跟上一个点连线），库里已经有结论的以库里为准。所以应用开着录和关着录，库里的点和画出来的迷雾逐格相同，同一批点收几遍也只有一份。
- **自动恢复**：若上次在记录中被杀进程或重启，冷启动会自动重新挂起前台服务并补齐缓冲，无需手动再点开始。
- **停了就是断开**：停止之后再开始是新的一段，中间那截不会连成直线，哪怕只隔了几秒。
- **噪点**：速度说不通的点先存着、标上记号，不画也不算里程。真正的路如果和它接不上，过两三个点就改信真的那边，不会因为开头一个定位偏到外地就把后面全作废。
- **同一趟只算一份**：手机和车机一起录、同一趟记进了两个图层，里程、到访次数、回放列表、热图都只算一份，地图上照样都画。
- **相机跟随**：记录中默认居中跟随你的位置；手动拖动 / 旋转 / 缩放会暂停跟随（定位键图标变为「搜索」样式），点定位键即恢复居中并跟随；开始一次新记录会自动重新打开跟随。
- **GPS 信号格**：只取决于「这次会话有没有拿到过定位」以及该定位的精度（≤10m 满格、≤30m、≤80m、更差 1 格）。**位置长时间不变不代表没信号**——静止时不会因为「没更新」而掉格。

### 🏆 排行榜的信任模型

完全去中心化：每台设备生成一对 **Ed25519** 密钥，每条榜单记录用规范化 JSON（键排序、无空白）签名。合并时按 `statsAt` 时间戳 **LWW（后写覆盖）**，对同一 peerId 采用 **TOFU**（首次见到的公钥即锁定，拒绝换钥）。比的是时间不是大小：面积重算之后变小了，也照样换成新的。成绩有两条路过来：组队时自动互换各自那一条，或者经自己架的服务器（见 [docs/leaderboard-server-api.md](docs/leaderboard-server-api.md)）；不管从哪来，本机都会再验一遍签名。

### 🛰️ 组队的两种连法

两种连法走同一套二进制协议，上层功能完全一样：

1. **同一个 Wi-Fi**：用 UDP 广播（端口 47829）找到彼此，再直接建 TCP 连接（47830 起）。路由器挡住广播时，可以手动填队友的地址。
2. **服务器中转**：每台设备只用一条出站的 WebSocket 连到自己架的 `ej-backend`，手机流量、车机、没有公网 IP 的家里都能用。

内容可以用 **AES-256-GCM** 端到端加密：群组口令经 **PBKDF2-SHA256（5 万轮 + 固定盐）**派生钥匙，每条消息一个随机 nonce，服务器只见密文。位置、资料、正在放的歌只留最新一份；聊天和语音按序送到、只到一次，没信号时先排队，连上自动补。对讲是按住录一段（16 kHz AAC，最长 60 秒），松手发出。

协议和弱网实测（每个方向丢 20%、来回 300 毫秒）见 [backends/README.md](backends/README.md)。

### ☁️ 同步与备份 / 世界迷雾互通

「导出备份」把数据打成一份**分块 zip**：15 个模块（手账、图层、点亮的迷雾、歌曲收藏、轨迹点、到访地点、合并记录、聊天、AI 规划、设置、图床上传记录、查过的地名、去过的省市、排行榜、删除记录——最后两样必含）各自成目录，没传到图床的手账照片也在里面。**迷雾直接是世界迷雾原生瓦片文件**（`fow/<图层uuid>/<混淆文件名>`，解压即可丢进 FoW 的 Sync 文件夹），轨迹按周、聊天按对端分文件。导入是**带比较的增量合并**：新行插入；设置一项一项比，哪台设备后改的听哪台的，新装的设备不会拿出厂设置盖掉你配好的；日记 / 图层等可编辑行按 `updatedAt` 做**行级 LWW**（较新一方胜出，编辑真正传播）；轨迹点、聊天等不可变行按 UUID 去重；所有行经**图层 uuid 重映射**挂到正确图层（各设备的自增 id 并不相同）。导出时自动**从设置里剔除所有密钥字段**，所以泄露的归档不会泄露凭据。但只剔除会让备份
**恢复不了应用**（落到新机器上要手工重填 WebDAV 口令、各家令牌与 API 密钥），所以导出时可以
给一个**口令**，凭据会被**单独加密**成归档里的一个成员（随机盐 + 600k 轮 PBKDF2-HMAC-SHA256
+ AES-GCM-256，KDF 参数一并参与认证，防止被改成低轮次再递回来）。拿到 zip 而没有口令的人，
看到的与这个功能不存在时完全一样：脱敏后的设置，每个凭据都是 null。**口令不会被记住也无法
找回**——忘了它，那份备份里的凭据就取不出来了（数据本身不受影响）。不填口令则不带凭据。
**不管带不带，备份里都有你的全部足迹，别发给别人。**云同步默认不带凭据；几台设备在「同步」里
填上同一个「密码口令」，凭据就按同样的办法加密后跟着同步，打不开的设备会把那份原样传回去，不会盖掉。

**双向云同步**（OneDrive 或任意 WebDAV 服务器，统一走 `SyncStorage` 接口）把上面的条目分成一个个小文件：**迷雾瓦片就是世界迷雾的原生文件，1:1 直传**（`fow/<图层uuid>/`，不套 zip），擦除记录放 `fogindex.zip`；轨迹按周、聊天按对端，其余每个模块一个 zip。云端 `.ej_index.json` 记着每个文件的内容指纹，没有变化时只花一个请求。规则有三条：

- **先并后传**：云端变过的先并进本机，再把合并的结果传上去；写的时候带条件，别的设备抢先改了就重读重并，不会互相盖掉。
- **没有证据不删**：云端的文件只有在本机确实并进来过、之后又没了的时候才删。新装的 App、只勾了几个模块、清空过本机、上次同步到一半，都不会让云端变少。总目录丢了或坏了就照实际文件重建。
- **断了接着来**：每个文件单独记进度，再点一次只做剩下的。4 路并行、超时按体积放宽、断线与限流退避重试，大文件分块续传。

**删除与擦除也会同步（增量减）**：擦除轨迹点、删除手账 / 图层 / 收藏都会记录**墓碑**（随每次导出自动携带）；导入时先应用墓碑（删除本地对应行）再合并、并跳过这些 uuid。迷雾**逐格三方合并**：走过的格子永远取并集；和上次同步时两边共同的样子比，哪边少了格子，必须有橡皮擦留下的记录（`fog_erases`）为证才去掉，没有证据的一律当成意外补回来。擦了之后又走过的照常亮着。真碰上说不清先后的（一台刚擦、另一台同时在走），宁可让格子重新亮起，也不误删走过的路。

**与世界迷雾（Fog of World）互通**：直接读写世界迷雾自己放在网盘里的 `Sync` 文件夹（OneDrive / WebDAV / 本机文件夹）。每个瓦片记着两边都见过的格子：它那边新走的写进指定图层，本机新走的才送过去；见过的就不再管，所以在本机擦掉的不会被它带回来，它那边缺了什么也不会动本机。没变过零下载零上传；读不懂、不完整的文件跳过，不改不删。怎么设置见 [docs/onedrive_setup.md](docs/onedrive_setup.md#与世界迷雾互通可选)。手工导入导出仍然在：文件选择器可以多选，也进得去 **OneDrive 等云盘**；`Sync.zip`、快照、散着的瓦片文件都认，坏文件跳过并说明。备份 zip 里的迷雾同样是原生瓦片文件（`fow/<图层uuid>/`），与世界迷雾可以直接互拷。

---

## 架构

```
┌─────────────────────────────────────────────────────────────┐
│  UI · 20+ 屏幕 · go_router · Material 3                     │
├─────────────────────────────────────────────────────────────┤
│  状态管理：Riverpod 2                                       │
├──────────┬─────────────┬─────────────┬──────────────────────┤
│   定位   │   数据库    │    组队     │    外部 API          │
│ • 前台服务│  • Drift   │  • 局域网   │  • OpenAI 协议       │
│ • EXIF   │ (web:Wasm) │  • 中继     │  • GD 音乐台         │
│          │  • SQLite  │  • AES-GCM  │  • 地图瓦片服务      │
├──────────┴─────────────┴─────────────┴──────────────────────┤
│  迷雾引擎（自研）：64×64 位图瓦片，可压缩                   │
├─────────────────────────────────────────────────────────────┤
│  SyncStorage（与传输解耦）：WebDAV · OneDrive                │
├─────────────────────────────────────────────────────────────┤
│  持久化边界：SQLite + 文件 → 备份 .zip                      │
└─────────────────────────────────────────────────────────────┘
         web 构建（只读） ┄┄┄ 可选 ┄┄┄┐
┌─────────────────────────────────────────────────────────────┐
│  NAS 后端（Rust + Docker，自建，极小）                      │
│  • argon2 单 admin 登录  • 只保管一份加密的设置（不存你的数据）│
│  • SSRF 防护的 WebDAV 代理        （永不接触你的原始数据）   │
└─────────────────────────────────────────────────────────────┘
```

**默认零自建后端。** 移动/桌面端唯一的"服务器"是你自己的 WebDAV
（坚果云 / Nextcloud / AList / Seafile / infinicloud / 自建 dav.sh …）。
**web-front 是可选的**，只为 Web 版做登录、并把*用户的设置*加密保管一份——
你真正的旅行数据从不落在它上面。详见下方 [Web 回忆版](#web-回忆版) 一节。

---

## Web 回忆版

浏览器版是同一个 App 的**只读「回忆」面**——用来在大屏上重温旅程，而不是记录。
手机仍是记录主战场，Web 端是「导入 → 展示」。

- **Web 上能用：** 地图 · 迷雾 · 热图 · 3D 地球 · 手账 · 足迹 · 时间轴 · 回放。
  记录、Android 前台服务、组队在浏览器里是 no-op。
- **存储：** drift 跑在 `WasmDatabase`（IndexedDB），打包 `sqlite3.wasm` + `drift_worker.js`。
- **导入数据：** 导入备份 `.zip`（与手机端同一 schema），或登录后由 App 从你的同步源拉取。
- **只读设计：** 编辑工具隐藏；打开**调试模式**是重新解锁编辑的后门。
- **PWA：** 可安装到桌面 / 主屏。

### 可选自建服务 web-front（Rust + Docker）

一个极小的自建服务 [`web-front/`](web-front/)（每条连接一个线程 + argon2 +
chacha20poly1305 + ureq，无 async 运行时、无数据库）。**单 admin 账号，没有注册、
没有多用户。** 它做四件事：托管 web 产物、保管一份加密的设置、提供运维看板、
以及替浏览器读它自己读不到的 WebDAV。

- 手机把「够用来访问你自己的云」的那部分设置推上来，服务端用 **ChaCha20-Poly1305**
  加密存一份，密钥由 admin 口令派生。**不存你的原始旅行数据**（那些仍在你自己的
  WebDAV / OneDrive）。
- ⚠️ **服务端能解密这份设置。** 这与项目早期的「零知识保险箱」相反，是刻意的改变：
  保密边界从「客户端持有的密钥」换成了 **admin 口令**。换来的是打开网页只要这一个
  口令，登录后设置就交给浏览器。静态状态下服务端不持有明文——只有登录时才派生密钥放进
  那个会话。
  **忘记 admin 口令 = 已存的设置永久读不出来**，出路是从手机端重推一份。
- 语音与音乐凭据**刻意不参与漫游**：只读 web 端不需要，上传只会扩大影响面。
- 它还提供一个**只读**的、有 SSRF 防护的 **WebDAV 代理**，让浏览器能访问没有 CORS
  的 WebDAV；写动词一律拒绝——一次 XSS 不能抹掉你的云备份。**先改掉默认口令**才能用，
  不然任何能连到这个端口的人都读得到你的网盘。
- 存口令的文件坏了会拒绝启动，不会悄悄变回默认口令；修好或者删掉那个文件再起。

```bash
cd web-front
# 不需要任何必填的环境变量
docker compose up -d          # 默认监听 :48080
```

### 部署 Web 版

`scripts/build-site.sh` 会拼出一个静态站——落地页在 `/`、Flutter App 在 `/app/`——输出到
`./dist`。[`.github/workflows/build.yml`](.github/workflows/build.yml) 的 `site` job 负责构建并把
产物发布到 `web-build` 分支，由 Vercel / Cloudflare Pages 直接部署（宿主端无需 Flutter SDK）。
这条流水线**只能手动触发**（Actions 页 → 构建与发布 → Run workflow），所以一次 push 不会
悄悄把公开站点换掉。

📖 **完整部署与测试教程：** [docs/web-display-deploy.md](docs/web-display-deploy.md)

---

## 5 分钟上手

### 依赖

| 工具 | 最低版本 | 安装 |
|------|---------|------|
| Flutter SDK | 3.32 stable | https://docs.flutter.dev/get-started/install |
| Dart | 3.5 | 随 Flutter |
| Android SDK（仅 cmdline-tools） | 35 | https://developer.android.com/tools |
| Xcode | 15 | App Store（仅 iOS 需要） |
| Linux 编译依赖 | — | `sudo apt install xz-utils clang libgtk-3-dev ninja-build cmake` |

**不需要** 完整 Android Studio，只装 cmdline-tools 就够了。

### 1. 拉源码 & 装依赖

```bash
git clone <你的仓库> explore_journal
cd explore_journal
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter doctor   # 除 "Android Studio (not installed)" 之外应该都打勾
```

### 2. ⚡️ 加速首次 `flutter run`（强烈推荐）

`flutter run` 第一次运行会下载 Gradle 缓存、Android 工具链、Flutter 引擎构件，
卡 10-20 分钟是正常的。**提前预热缓存**，正式 `flutter run` 只要几秒：

```bash
# 1) 拉取所有 Flutter 平台构件（dart-sdk、gradle wrapper、engine .so 等）
flutter precache --android

# 2) 拉取 pub 依赖
flutter pub get

# 3) 先 build 一次 debug APK（触发 Gradle 全量下载并缓存）
flutter build apk --debug

# 4) 同时让 Gradle 把 Maven 依赖图全部解析下来（可选，进一步加速）
cd android
./gradlew :app:dependencies --console=plain
cd ..

# 5) 现在 flutter run 几乎瞬间启动
flutter run
```

> 这等价于 SO 上 [这条回答](https://stackoverflow.com/questions/59265825/why-is-flutter-run-taking-forever)
> 的做法：把 "首次依赖下载" 跟 "运行" 解耦。下载只会发生一次，之后命中本地缓存。

### 3. 跑到设备上

#### Android（推荐）

```bash
# 手机：USB 连接 → 开发者模式 → USB 调试 ON
flutter devices                    # 应该能看到设备
flutter run                        # 热重载模式

# 或直接装 APK：
flutter build apk --debug
adb install build/app/outputs/flutter-apk/app-debug.apk
```

#### iOS（仅 Mac）

```bash
cd ios && pod install && cd ..
open ios/Runner.xcworkspace        # Xcode 设置签名团队 → ⌘R
```

#### Linux 桌面

```bash
flutter build linux --release
./build/linux/x64/release/bundle/explore_journal
```

#### Web（只读回忆版 — 见 [Web 回忆版](#web-回忆版)）

```bash
# 纯 App 构建（部署在站点根目录）：
flutter build web --release --no-web-resources-cdn
node web-front/scripts/pack-web.mjs build/web /tmp/web   # 压小，不连第三方网站
cd /tmp/web && python3 -m http.server 8000

# 或整合站点（落地页在 /、App 在 /app/）→ ./dist：
bash scripts/build-site.sh
cd dist && python3 -m http.server 8080   # 打开根路径，不是 /app/
```

### 4. 首次配置

都是可选的，不填也能记路、看地图：

1. **同步与备份**（「更多」里）：登录 OneDrive，或者选 WebDAV 填地址、用户名、密码（点「测试连接」看
   通不通），再点「立即同步」
2. **AI 服务**（「更多 → 设置」里）：填硅基流动 / OpenAI API Key + 选模型
3. **记录模式**（「更多 → 设置」里）：高性能 / 平衡 / 省电。日常用「省电」就够
4. **组队**（底栏）：和朋友约好群组 ID 和群组口令，大家填一样的；发出去的内容都用口令派生的密钥加密
5. **地图供应商**：默认高德。点地图左上角的名字，可以换成 Google、OSM 或自己的奥维

然后回到地图，点最下面中间的按钮开始记录，走起来迷雾就会一点点散开。

---

## 各平台构建产物

| 目标 | 命令 | 输出 |
|------|------|------|
| Android Debug APK | `flutter build apk --debug` | `build/app/outputs/flutter-apk/app-debug.apk`（约 120 MB） |
| Android Release APK | `flutter build apk --release` | `app-release.apk`（约 45 MB）；加 `--target-platform android-arm64` 只要约 20 MB |
| Android AAB（上架 Play） | `flutter build appbundle --release` | `build/app/outputs/bundle/release/app-release.aab` |
| iOS IPA | `flutter build ipa --release` | `build/ios/ipa/explore_journal.ipa` |
| Linux | `flutter build linux --release` | `build/linux/x64/release/bundle/` |
| Web | `flutter build web --release --no-web-resources-cdn` | `build/web/`，再用 `web-front/scripts/pack-web.mjs` 打包（Drift 用 `sqlite3.wasm`；组队与前台服务在浏览器为 no-op，其余可用） |

### Android 签名

自己装着用不用管：仓库里带着一把公开的钥匙（`android/keystore/explore-release.jks`），哪台机器、哪种
构建签出来都一样，新版直接盖上去，数据还在。

要上架，或者想用自己的钥匙，先生成一把：

```bash
keytool -genkey -v -keystore ~/upload.jks -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

再新建 `android/key.properties`（已在 `.gitignore` 里），构建时会自动用它：

```
storeFile=/绝对/路径/upload.jks
storePassword=...
keyAlias=upload
keyPassword=...
```

换了钥匙，用旧钥匙签的那个版本就盖不上去，只能先卸载。**卸载会清空这台设备上的记录**，先同步或者
导出一份备份。

---

## 权限说明

App 只申请**真正用到的**权限：

| 权限 | 用途 |
|------|------|
| `ACCESS_FINE_LOCATION` / `ACCESS_BACKGROUND_LOCATION` | 记录轨迹、点亮迷雾、手账定位 |
| `FOREGROUND_SERVICE_LOCATION` | 锁屏后继续记录 |
| `POST_NOTIFICATIONS` | 显示「正在记录」常驻通知 |
| `READ_MEDIA_IMAGES` / `READ_MEDIA_VISUAL_USER_SELECTED` / `ACCESS_MEDIA_LOCATION` | 从相册选照片（Android 14 起可以只给几张）、读照片里的拍摄位置 |
| `RECORD_AUDIO` | 和 AI 旅伴打电话、组队对讲 |
| `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` / `RECEIVE_BOOT_COMPLETED` / `WAKE_LOCK` | 锁屏后不被系统掐断；重启后接着没停的记录，车机上车自动开始 |
| `ACCESS_WIFI_STATE` / `CHANGE_WIFI_MULTICAST_STATE` | 在同一个 Wi-Fi 里找到队友、车机和另一台手机 |
| `REQUEST_INSTALL_PACKAGES` | 应用内更新，只在你点「安装」时用。上架 Google Play 要去掉，见 [发布与上架](docs/publishing.md#三google-play) |
| `INTERNET` | 地图瓦片、AI、音乐、WebDAV |
| iOS `NSLocalNetworkUsageDescription` | 和同一个 Wi-Fi 下的队友直接互连 |

拍照直接打开系统相机，不需要相机权限。

---

## 数据存放位置

```
<应用支持目录>/explore_journal.sqlite   # 主数据库（Drift）
<应用支持目录>/pending_track.jsonl      # 还没入库的定位
<应用支持目录>/recorder_log.txt         # 录制的大事记，不含位置
<应用文档目录>/journal_media/*          # 手账照片
<应用文档目录>/admin_regions/*          # 去过的省市的边界
<应用文档目录>/group_voice/*            # 组队时的语音
<应用缓存目录>/explore_map_tiles/*      # 底图缓存，删了会重新下
Android Keystore / iOS Keychain         # 全部凭据（PAT、密码、API key）
```

导出的 GPX / KML、备份、视频先写在临时目录，由你选存到哪里或者分享给谁。

除了底图缓存和 Keystore，以上路径都在系统自动备份的范围内（`backup_rules.xml`），覆盖安装与换机迁移
都不会丢数据。登录和密钥系统搬不走，两个办法：

- **旧手机还在手边**：两台连同一个 Wi-Fi，都打开「更多 → 同步与备份 → 和车机或手机同步」，在新手机上点一下
  旧的那台、输入它屏幕上的 6 位数字，选「也是我的」，再点「现在同步」。设置连同密码一起过来，要带足迹就把
  那一项也打开。
- **旧手机不在了**：在新手机上重新登录网盘、填回「密码口令」，再点「立即同步」，其余的就从云端加密的那份里
  回来了。

WebDAV 远端镜像：

```
/explore_journal/Sync/                               # 云同步
/explore_journal/explore_journal_backup_<时间>.zip   # 旧版本留下的整份备份，
                                                     # 「同步与备份 → 高级」里还能恢复
```

---

## 音乐 API 说明

搜歌和放歌都走 GD 音乐台 `https://music-api.gdstudio.xyz/api.php`，只用到两个请求：

- 搜索：`types=search&source=netease&name=...`
- 播放地址：`types=url&source=...&id=...&br=320`

地址是 `lib/app/providers.dart` 里 `musicServiceProvider` 的一个常量。任何兼容此协议的服务都行，
自己构建时换成你的。

---

## ZeroTier 设置（可选）

不想架服务器，又不在一起？虚拟局域网能让「同一个 Wi-Fi」这种连法在哪儿都能用：

1. 注册 https://my.zerotier.com，创建一个 Network（免费）
2. 每台设备装 ZeroTier 客户端，用同一个 Network ID 加入，在网页后台 **Authorize**
3. 打开 App 的「组队」，选「同一个 Wi-Fi」，大家填一样的群组 ID 和群组口令，点「连接」
4. 一般几秒内就能看到彼此。看不到的，在页面最下面手动填他的 ZeroTier 地址

---

## 故障排查

| 现象 | 处理 |
|------|------|
| `Some Android licenses not accepted` | `flutter doctor --android-licenses`，一路 `y` |
| 地图加载不出来，或者国外一片空白 | 在地图左上角换一家：国内用高德，国外用 Google 或 OSM（高德在国外放大后没有地图） |
| 登录网页版报 404，或者说地址不对 | 两个服务器的地址填反了。「网页版地址」填浏览器打开能看到足迹的那个（`ej-front`），组队和排行榜填另一个（`ej-backend`），后者在浏览器里打开就是 404 |
| 锁屏后轨迹断了 | 到「设置 → 权限与后台」，把没打勾的几项给上，尤其是「始终允许」定位和电池优化白名单 |
| 通知写着「轨迹没有在记了」 | 照它说的改：没有权限、系统定位开关关着，或者只给了大概位置 |
| WebDAV 报 530 / InRelease 错误 | 确认 URL 以 WebDAV 根结尾（如 `https://dav.jianguoyun.com/dav/`） |
| `pub get` 报 `Could not find package _macros` | 移除 `custom_lint` / `riverpod_lint`（与当前 Dart SDK 不兼容） |
| iOS `pod install` 失败 | `cd ios && pod repo update && pod install` |
| Web 构建卡在 `tree-shake-icons` | 加 `--no-tree-shake-icons` 参数 |
| `flutter run` 一直卡在 `Running Gradle task 'assembleDebug'…` | 先按上面"加速"步骤预热缓存 |

### 关于 `flutter run` 慢

参考 [Stack Overflow 上的解释](https://stackoverflow.com/questions/59265825/why-is-flutter-run-taking-forever)，
慢的真实原因是：

1. **首次 Gradle 同步** —— 从 Maven Central / Google Maven 下载 50+ 个 jar/aar
2. **首次 Flutter Engine 下载** —— 当前 channel 对应的 `.so` 构件
3. **Kotlin / KSP / AGP 元数据解析** —— Gradle 第一次会构建整个依赖图

**这些只发生一次**。按上面"加速"四步预热后，热重载启动 < 5 秒。

---

## 项目结构

```
lib/
├── main.dart / main_native.dart / main_web.dart   入口 + go_router（平台分流）
├── app/
│   ├── providers.dart            Riverpod 全局服务
│   ├── recording_controller.dart 记录管线
│   ├── device_controller.dart    这台设备自己的设置（界面大小、上车自动记录）
│   └── startup_maintenance.dart  启动时的数据库整理
├── core/prefs.dart               全局设置 + SharedPreferences
├── models/models.dart            DTO（含 RecordingMode 等枚举）
├── data/db/
│   ├── database.dart             Drift 表结构 + 读写 helper
│   └── database.g.dart           自动生成
├── services/
│   ├── ai/                       AI 旅伴 · 通话 · 行程规划（OpenAI 兼容）
│   ├── backup/                   分块 zip 备份 / 恢复 · 加密携带的凭据
│   ├── debug/                    应用日志 · 出错记录
│   ├── device/                   是不是车机 · 设备信息 · 应用内更新 · 说话时借声音
│   ├── export/                   轨迹文件和照片导入 · GPX / KML 导出
│   ├── fog/                      迷雾位图引擎 + 世界迷雾互通
│   ├── geo/                      坐标换算 · 分层地理编码 · 省市边界
│   ├── group/                    局域网/中继两种连法 · 聊天 · 对讲 · 一起听歌
│   ├── heat/                     热图的取数、瓦片和立体山脊
│   ├── imghost/                  GitHub/自定义图床 · 上传队列 · 私图加载
│   ├── leaderboard/              Ed25519 签名榜单 + LWW 合并 + 同步
│   ├── link/                     和车机、另一台手机互联：找、配对、加密、同步、日志
│   ├── location/                 前台服务 · 落盘缓冲 · 噪点判断 · 连线规则
│   ├── map/                      瓦片源 · 下载排队和磁盘缓存 · 缩放时垫的粗图 · 迷雾瓦片（后台 isolate 里画）
│   ├── media/                    手账照片：存放 · 缩小 · 读拍摄信息 · 草稿
│   ├── music/                    GD 音乐台：搜歌、放歌
│   ├── playback/                 回放取数 · 合并记录 · 导出视频
│   ├── security/                 安全存储 · HTTP 明文守卫
│   ├── stats/                    里程 · 面积 · 记录分段 · 同一趟只算一份 · 总结卡
│   ├── storage/                  占了多少空间、清理
│   ├── sync/                     云同步：OneDrive · WebDAV · 本机文件夹
│   ├── vault/                    网页版登录 + 把设置推到自己的服务器
│   ├── visits/                   认出停留、归到地点
│   └── webdav/                   WebDAV 客户端
└── ui/                           一个功能一个目录；common/ 是共用的主题、
                                  排版和小组件

web-front/                        可选 Rust + Docker 服务（登录 + 加密配置 + 看板 + 静态托管 + 只读 WebDAV 代理）
backends/                         可选 Node 服务（排行榜 + 组队中继）
```

单一功能模块单一目录。

---

## 路线图

- [x] 瓦片化迷雾引擎
- [x] 图层、标签、颜色、合并、编辑
- [x] OneDrive / WebDAV 双向同步 + 单文件备份
- [x] AI 旅行规划 + 能看照片、能打电话的旅伴
- [x] 组队实时共享 + 端到端加密
- [x] 照片 EXIF GPS 自动定位
- [x] GPX / KML 导入导出
- [x] 与世界迷雾双向增量互通
- [x] 安卓车机：自动记录、应用内更新
- [x] 手机和车机、两台手机直接互联：足迹、照片、设置双向同步，日志一起导出
- [x] Web 目标：迁移 `NativeDatabase` → `WasmDatabase` + 打包 `sqlite3.wasm` + `drift_worker.js`
- [x] 3D 地球俯瞰 + 足迹热力
- [x] 去中心化签名排行榜（组队互换 / 可选自建服务器）
- [x] GitHub / 自定义图床 + 私有图加载
- [x] 组队走同一个 Wi-Fi 或自建中继，扛得住高丢包的手机网络
- [x] 地图瓦片离线缓存
- [x] Quill 富文本内嵌图片
- [x] 只读 Web「回忆版」（导入 → 展示，支持 PWA）
- [x] 加密的设置保管 + 可选 Rust/Docker web-front（看板 / 导出 / 只读 WebDAV 代理）
- [x] CI：手动触发 → 构建 Web → `web-build` 分支 → Vercel / Cloudflare Pages
- [x] 移动端「把设置推送到 NAS」的 UI（同步与备份 → 网页版服务器）
- [ ] Apple Watch / Wear OS 配套
- [ ] 实时共享地图中显示其他人的移动光标

---

## 文档地图

`docs/` 下就是全部，没有第四个地方要找：

- **[docs/car.md](docs/car.md)** — 装到安卓车机上（坦克 400 Hi4-T 2024 款）：怎么装、第一次设置、
  怎么更新、怎么和手机同步、已知限制，以及出了问题把什么发给开发者。
- **[docs/self-host.md](docs/self-host.md)** — `ej-backend`（社区排行榜 + 组队中继，48081）：
  用 GHCR 镜像或源码部署、直连端口 / frpc / Cloudflare Tunnel 三种暴露方式、按模块开关、
  数据存哪；以及三条客户端接入（排行榜同步、组队中继、把配置推给 `web-front`）。
- **[docs/web-display-deploy.md](docs/web-display-deploy.md)** — Web 展示版：NAS 上部署
  `web-front`（48080）、宣传站那条 `web-build` → Vercel/Cloudflare 流水线、反代、局域网 http
  下的安全上下文限制，以及一整套排错。
- **[docs/security-data-safety.md](docs/security-data-safety.md)** — 数据存在哪、什么时候会离开
  这台设备、发给谁，备份和云同步怎么保护密码，以及可以直接抄进隐私政策的条款。
- **[docs/publishing.md](docs/publishing.md)** — Google Play、国内各安卓商店、App Store +
  TestFlight 的逐步流程，含签名、版本号、权限申报与审核驳回应对。
- **[docs/leaderboard-server-api.md](docs/leaderboard-server-api.md)** — 想自己写排行榜服务端
  （而不是跑 `ej-backend`）时的接口契约。
- **[docs/onedrive_setup.md](docs/onedrive_setup.md)** — OneDrive 同步背后的 Azure 应用注册
  （授权码 + PKCE、SPA 重定向 URI），云端的文件结构，以及怎么与世界迷雾互通。
- **[docs/PRODUCT.md](docs/PRODUCT.md)** / **[docs/DESIGN.md](docs/DESIGN.md)** — 产品与视觉
  上下文（定位、用户、品牌性格、当前主题的真实取值）。设计技能按这两个文件名读取，别改名。

组件级说明就放在各自代码旁边：[web-front/README.md](web-front/README.md)（端点、配置项、
威胁模型）与 [backends/README.md](backends/README.md)（模块 API）。

---

## 协议

[**CC BY-NC-SA 4.0**](https://creativecommons.org/licenses/by-nc-sa/4.0/) — 见 `LICENSE`。

可自由使用、修改、分享，**仅限非商业用途**，且衍生作品须以相同协议发布（署名—非商业—相同方式共享）。商业使用需另获作者授权。

---

## 致谢

- [flutter_map](https://docs.fleaflet.dev/) — 地图基础
- [Drift](https://drift.simonbinder.eu/) — SQLite ORM + 响应式查询
- [flutter_foreground_task](https://pub.dev/packages/flutter_foreground_task) — Android 持久定位
- [flutter_quill](https://pub.dev/packages/flutter_quill) — 富文本编辑器
- [cryptography](https://pub.dev/packages/cryptography) — 纯 Dart AES-GCM
- [GD 音乐台](https://music.gdstudio.xyz) — 公共音乐接口
- Fog of World (com.ollix.fogofworld) — 灵感来源
