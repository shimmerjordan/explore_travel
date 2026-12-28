# OneDrive 同步设置（Microsoft Graph + OAuth）

App 通过**微软登录授权**直接读写你 OneDrive 里的一个 App 专属文件夹（`Apps/Explore Journal/`），
不再依赖系统文件选择器（方案 B 在很多机型上选不到 OneDrive 文件夹，已弃用）。

实现：授权码 + PKCE 流程（`lib/services/sync/onedrive_service.dart`）。点「连接 OneDrive」后，
微软登录页在应用内浏览器标签打开，授权后通过自定义 scheme 回跳，App 拿到授权码换取令牌。平时只申请
最小权限 `Files.ReadWrite.AppFolder`（仅能动它自己的文件夹）；只有启用「[与世界迷雾互通](#与世界迷雾互通可选)」
并且选 OneDrive 时，才会再申请一次更大的 `Files.ReadWrite`。

> **客户端 ID 一次性内置，用户无需手填。** 维护者注册 Azure 应用拿到 client ID 后，把它写进
> `OneDriveService.defaultClientId`，或构建时
> `flutter build apk --release --dart-define=ONEDRIVE_CLIENT_ID=<你的id>`。这样发出去的包里用户
> 只要点「连接 OneDrive（跳转微软登录）」就直接跳转，**不用再粘贴 ID**。（没内置时，设置页才会
> 出现一个可选的覆盖输入框。）

---

## 一次性准备（维护者做一次）

### 第 0 步：为什么会「无法注册应用程序」

用个人微软账号（outlook/hotmail/live）登录 Entra 时，你默认待在一个叫
**「Microsoft Services」的租户**里——**这个租户不支持应用注册**。所以哪怕你已经注册了 Azure，在
应用注册页（ApplicationsListBlade）还是会显示「无法注册应用程序」。

解决办法只有一个：**建一个属于你自己的 Entra 租户，再把门户「切换」到那个租户里**。最容易漏的
就是「切换目录」这一步——很多人建完租户但门户还停在 Microsoft Services，于是一直注册不了。

> ⚠️ 别再纠结 M365 开发者计划——它现在基本只发给有 Visual Studio 订阅的人，多数人会被拒
> （“You don't currently qualify…”）。下面这条免费、通常不需要信用卡。

### 第 1 步：创建你自己的 Entra 租户
1. 打开 **https://entra.microsoft.com** ，个人微软账号登录。
2. 左侧 **Identity（标识）→ Overview（概述）→ Manage tenants（管理租户）→ ＋ Create（创建）**。
   （或直接访问 `https://entra.microsoft.com/#view/Microsoft_AAD_IAM/TenantOverview.ReactView`）
3. 类型选 **Microsoft Entra ID**（不是 B2C）→ Next。
4. 填 组织名 / 初始域名（如 `mytravel`）/ 国家 → **Review + create** → 过一下人机验证 → **Create**。
   建免费 Entra ID 租户不需要付费订阅。

### 第 2 步：切换到这个新租户（关键，别漏）
- 右上角**设置齿轮 ⚙ → Directories + subscriptions（目录 + 订阅）**，或 **Manage tenants** 列表里
  勾选刚建的租户 → **Switch（切换）**。
- 切换后确认**右上角显示的是新租户名**（如 “mytravel”），而**不是 “Microsoft Services” / 你的
  @outlook.com 默认目录**。在错误的目录里，注册按钮会一直灰/报错。

### 第 3 步：在新租户里注册应用
1. **App registrations（应用注册）→ New registration（新注册）**。现在能注册了。
2. **受支持的账户类型**：选「**任何组织目录中的帐户 + 个人 Microsoft 帐户**」
   （`AzureADandPersonalMicrosoftAccount`）——这样别人（以及你自己）用个人微软账号也能登录、访问
   各自的 OneDrive。
3. **重定向 URI**：平台选「**移动和桌面应用程序（Mobile and desktop applications）**」，填：
   ```
   com.explorejournal.oauth://auth
   ```
   必须与 `OneDriveService.redirectUri` 完全一致。

   **⚠️ Web 版还需要额外一个平台**：浏览器无法把自定义 scheme 跳回网页（表现为
   微软登录完成后弹「要打开 …oauth 吗？」然后没有任何反应），所以 web 走
   `auth.html` 回调页。在「身份验证 → 添加平台」中再加一个
   「**单页应用程序（Single-page application, SPA）**」平台——**必须是 SPA
   而不是 Web/移动平台**，否则浏览器侧的 token 交换会被拒绝
   （`AADSTS9002326`）。重定向 URI 按你的部署填（可多个）：
   ```
   https://ej-front.<你的域名>/auth.html     ← web-front 经 Cloudflare Tunnel（推荐姿态）
   http://<NAS 或本机>:48080/auth.html       ← web-front 局域网直连（应用在根路径）
   https://<你的域名>/app/auth.html          ← 线上宣传站（build-site.sh 的 /app/ 部署）
   ```

   > 有几种访问方式就加几条，因为回调路径与 origin 都不同：**web-front 镜像**把
   > 应用托管在根路径，所以回调是 `/auth.html`（经隧道访问时 origin 变成那个
   > `https://ej-front.…` 子域，得单独再加一条）；**宣传站**把应用放在 `/app/` 下，
   > 所以回调是 `/app/auth.html`。重定向 URI 必须与页面实际所在的 origin + 路径
   > 逐字一致，Azure 不做前缀匹配。隧道那条见
   > [web-display-deploy.md](web-display-deploy.md#经-cloudflare-tunnel-暴露到公网推荐)。
   >
   > 早先文档里写的 `48082` 是那个已经不存在的独立静态服务的端口——现在 web 由
   > web-front 自己在 **48080** 上托管。
4. **Register** 后，在「**概述（Overview）**」复制 **应用程序(客户端) ID**。

### 第 4 步：权限 + 公共客户端
5. 「**API 权限**」→ 添加 → Microsoft Graph → **委托的权限**，加上：
   - `Files.ReadWrite.AppFolder`
   - `offline_access`（拿 refresh token，长期免重复登录）
   - `User.Read`（仅用于显示登录的是哪个账号）
   - `Files.ReadWrite`（可选，只给「与世界迷雾互通」用；不加也行，App 会在启用时临时申请，加上是为了
     让管理员管着的工作 / 学校账号能提前批准）

   个人账户无需管理员同意。
6. 「**身份验证**」→ 把「**允许公共客户端流（Allow public client flows）**」设为 **是**
   （移动端 PKCE 公共客户端，无 client secret）。

### 第 5 步：内置 client ID
- 把第 3 步拿到的 ID 写进 `lib/services/sync/onedrive_service.dart` 的
  `defaultClientId`（改 `defaultValue`），或构建时用
  `--dart-define=ONEDRIVE_CLIENT_ID=你的id`。
- 重新构建。之后 App 里点「登录微软账号」就直接跳去登录。

---

## App 内使用（终端用户）
1. 更多 → 同步与备份 → **OneDrive** → 点「**登录微软账号**」。车机没有浏览器，打不开登录页：在手机上登录好，再用
   同一页最上面的「和手机同步」搬过去，见 [车机说明](car.md#和手机同步)。
2. 登录好以后：
   - 「**立即同步**」：双向。先把别的设备传上来的并进本机，再把合并的结果传上去。几台设备轮流点，
     内容会互相补齐，不会互相盖掉。
   - 「**从云端恢复**」：只拿回来，不往上传。云端有的都拿回来，在这台设备上删掉的也算。
   - 「**密码口令**」：几台设备填同一个，网盘、图床、AI 这些登录和密钥就加密后跟着同步。
3. 断网、中途退出都不要紧，再点一次会接着传没传完的。没有变化时只花一个请求。

删除会跟着同步：在一台设备上删掉的手账、图层、轨迹，擦掉的迷雾，其他设备同步时也会去掉。反过来，「本机没有」
不算删除 —— 新装的 App、只勾了几个模块、清空过本机数据，都不会让云端的东西变少。

### 云端的样子

`Apps/Explore Journal/Sync/`（中文账号是 `应用/Explore Journal/Sync/`）里：

| 文件 | 内容 |
|---|---|
| `fow/<图层编号>/…` | 迷雾，每个文件就是一个世界迷雾的瓦片文件 |
| `fogindex.zip` | 迷雾的擦除记录 |
| `tracks/<年-月-第几周>.zip` | 轨迹点，一周一份 |
| `chat/<对方>.zip` | 聊天，一人一份 |
| `<模块>.zip` | 手账、图层、收藏、设置……各一份 |
| `.ej_index.json` | 总目录：每个文件现在是什么内容。丢了或坏了会照实际文件自动重建 |

WebDAV 上的结构与此相同。旧版 App 留下的 `meta.zip`、`journal.zip`、按年的轨迹等，新版头一次同步时会读进来、
换成新的样子，确认换好之后才删旧的。**同一个云端目录不要让新旧两个版本的 App 混着同步**：旧版不认识新的
样子，会按它自己的规则删改（新版本机的数据不受影响，下次同步会再补传）。

## 与世界迷雾互通（可选）

让本 App 和世界迷雾（Fog of World）读写同一个 Sync 文件夹，两边走过的路自动补齐。

1. 先在世界迷雾里用**同一个微软账号**打开 OneDrive 同步，并同步一次。它会在 OneDrive 里建出
   `Apps/Fog of World/Sync/`（中文账号是 `应用/Fog of World/Sync/`）。
2. 更多 → 同步与备份 → 「与世界迷雾互通」→ 选 **OneDrive** → 选哪些图层参与、新足迹放进
   哪个图层 → 「保存并同步」。
3. 微软会再问一次授权，这次是「读写你的所有文件」。世界迷雾的文件夹在本 App 的专属文件夹外面，微软没有更小的
   权限可给。本 App 只读写它的 Sync 文件夹，别的都不碰。停用互通后想收回，到
   [微软账号的应用权限页](https://account.live.com/consent/Manage)撤销即可；撤销后本 App 自己的云同步要重新
   登录一次。

规则：

- **两边都只加不减**。世界迷雾的文件少了、没了，本机不动；在本机擦掉的，世界迷雾那边也还在，但不会再被它带回来。
- 送过去的足迹，要等世界迷雾**自己同步一次**之后才看得到。
- 两边**不要同时同步**：世界迷雾可能把它手里旧的一份整个写回去，盖掉刚送过去的。真碰上了，用「互通设置」里的
  「从头对一遍」补齐。
- 几台设备之间已经用云同步的话，只在其中一台上开互通就够了。
- 读不懂、不完整的文件一律跳过，不改不删。

世界迷雾的文件夹也可以在 **WebDAV** 上（路径自己填，默认 `/Fog of World/Sync`），或在**这台设备的文件夹**里
（适合安卓 9 和更早的设备；安卓 11 起系统不让应用读别的应用的文件）。

不想开互通，也可以手工来：「导入世界迷雾数据」认 `Sync.zip`、快照和散着的瓦片文件，「导出给世界迷雾」存成一个
`Sync.zip`。

## 说明
- refresh token 存本地，并已加入备份导出的**敏感字段剥离**名单，不会进导出 zip。
- 超过 4 MB 的文件走**可续传上传会话**（1.25 MiB 一块），断了从没收到的那一块接着传。
- 弱网下的行为：4 路并行，超时按文件大小放宽，断线、限流会自己退避重试，实在不行才停下来说明做到哪儿了。
- iOS 无需额外配置（ASWebAuthenticationSession 直接用回调 scheme）；Android 已在
  `AndroidManifest.xml` 注册 `com.linusu.flutter_web_auth_2.CallbackActivity` 接收回跳。
- 回调 scheme `com.explorejournal.oauth` 不能带下划线（flutter_web_auth_2 的限制），所以没用
  bundle id。
