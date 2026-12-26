# 发布与上架

发一个新版本、把它放到 Google Play、国内安卓商店和 App Store 上要做的事。只是自己和朋友装着用，看
第一节就够了。

---

## 一、发一个新版本

版本号只有一个来源：`CHANGELOG.md` 里最大的那个版本标题。镜像、网页、APK、IPA 都打同一个号。

1. **写变更记录。** 在 `CHANGELOG.md` 顶上写 `## [0.4.0] — TBD`，发布那天把 `TBD` 换成日期。下面加一节
   「### 更新说明」，几句话说清对用户有什么用：它会原样显示在应用的「更新」页里。
2. **改另外两处版本号**：`pubspec.yaml` 的 `version:` 和 `lib/core/app_version.dart`。对不上时
   `scripts/version.sh --check` 会报错，每次 push 的测试也会拦下来。
   `pubspec.yaml` 里的 `+1` 不用管，发布时的构建号用流水线的运行次数，每次都比上次大。
3. **跑一遍** [数据与隐私](security-data-safety.md#发布前检查) 最后的检查清单。
4. **装上正式版试一遍**（`flutter build apk --release`）：授权 → 开始记录 → 关掉再打开 → 导入一份备份
   → 组队互相看得到。再开着飞行模式试一次。
5. **发布**：GitHub 的 Actions 页 → 「构建与发布」→ Run workflow，三个选项都用默认。测试先跑，过了才
   构建镜像、网页、APK 和 IPA，最后建好 `v<版本号>` 的标签和 Release。不要自己先打标签。

想先验证不发出去，取消勾选「真的发布」；想发个试用版，版本号填 `0.4.0-rc.1`。试用版和勾了「预发布」的，
应用里的「检查更新」看不到，镜像的 `latest` 也不会指过去。

数据库或备份的格式改得旧版读不懂时，第一位版本号加一。

---

## 二、签名

仓库里那把钥匙（`android/keystore/explore-release.jks`）是公开的，只适合直接发安装包：谁都能用它签，
**上架必须换成自己的**。做法见 [README](../README.zh.md#android-签名)；流水线里把它放进
`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`
四个 secret。

已经装着公开钥匙那一版的人换不过来，只能先同步、再卸载重装。所以打算上架的话，越早换越好。

苹果的证书放进 `IOS_CERTIFICATE_BASE64`、`IOS_CERTIFICATE_PASSWORD`、`IOS_PROVISIONING_PROFILE_BASE64`、
`IOS_TEAM_ID`、`IOS_EXPORT_METHOD`。不配也能构建，出来的是没签名的包。

---

## 三、Google Play

### 上架前要改的

- **去掉应用内更新。** Play 只许应用通过它自己更新。从 `AndroidManifest.xml` 删掉
  `REQUEST_INSTALL_PACKAGES`，设置里的「更新」入口也一起去掉。
- **用 AAB**：`flutter build appbundle --release`，产物在
  `build/app/outputs/bundle/release/app-release.aab`。
- `targetSdk` 跟着 Flutter 走，Play 每年会提高最低要求，升级 Flutter 就能跟上。最低支持 Android 7.0
  （API 24）。

### 要申报的权限

在 Play Console 的「应用内容」里逐项填，说法和商店说明里的一致：

| 权限 | 怎么说明 |
|---|---|
| 后台定位 | 锁屏后接着记录走过的路。要附一段录像，拍到开始记录、锁屏、通知里显示「正在记录」 |
| 前台服务（定位） | 同上 |
| 忽略电池优化 | 不加的话，系统会在锁屏后停掉记录 |
| 读取图片、照片的拍摄位置 | 系统的选图器不给拍摄位置，而「从照片点亮」和把照片放到地图上都要用它 |

### 数据安全表

照 [数据与隐私](security-data-safety.md) 填，要点：

- **位置**：收集，不分享，可选，用于应用功能。传到用户自己的云端时走加密连接。
- **姓名**（昵称）、**照片**、**音频**、**其他用户生成的内容**（手账、聊天）：收集，可选，用于应用
  功能。
- **设备标识**：组队和排行榜用一个随机生成的编号，不是硬件编号。
- 崩溃日志、分析数据：没有。
- 用户能自己删除数据。

### 发布节奏

先放 5%，看两三天 Play Console 里的崩溃率，再逐步放到全部。冷门机型上最容易出事的是系统的安全存储。

---

## 四、国内安卓商店

用 APK，不用 AAB。商店多半要单独的 64 位包：

```bash
flutter build apk --release --target-platform android-arm64
```

每家都要实名的开发者账号、APP 备案、隐私政策网址，多数还要软件著作权证书。只连用户自己服务器的应用
不用给服务器备案；自己架了给大家用的排行榜或中继，放在国内就要备案。

| 商店 | 地址 | 留意 |
|---|---|---|
| 小米 | dev.mi.com | |
| OPPO | open.oppomobile.com | 后台定位会人工审核 |
| vivo | dev.vivo.com.cn | 可能要一段后台定位的演示录像 |
| 华为 | developer.huawei.com/consumer | 审得最严，默认底图别用 Google |
| 应用宝 | open.tencent.com | 会自动加固，加固后的包要重新试一遍 |
| 酷安 | developer.coolapk.com | 要求少，适合先放出来试 |

- 每一项权限都要写用途，和 `AndroidManifest.xml` 里声明的一一对应。
- 有的商店不许应用自己下载安装包更新，被驳回就照上一节去掉。

---

## 五、App Store

### 构建

- `ios/Runner.xcworkspace` → Signing & Capabilities：选好 Team 和 Bundle Identifier。最低 iOS 13。
- 每一项用途说明都已经写在 `ios/Runner/Info.plist` 里：定位、相机、相册、麦克风、本地网络。改了功能要
  一起改。
- 后台模式勾了「定位」和「后台获取」。审核会问「后台获取」用来做什么，不用就去掉。
- `flutter build ipa --release`，再用 Xcode 的 Organizer 或 Transporter 上传。

### 商店信息

- **App 隐私**：位置（精确）、照片、音频、用户内容、标识符（随机生成的编号），都「用于 App 功能」。
  设了昵称就算关联到用户。诊断数据选没有。
- **审核备注**：写明 AI、WebDAV、图床的地址都由用户自己填，应用没有自己的服务器；留一组能用的群组 ID
  和口令，方便审核试组队；附一张正在后台记录时的截图。
- **出口合规**：用的是标准加密算法（AES-GCM、Ed25519），选「只使用标准加密」。

先发 TestFlight 用几天再提交审核：内部测试不用审，当天就能发现问题。

### 常见的驳回

| 理由 | 怎么办 |
|---|---|
| 5.1.1 数据收集说明不全 | App 隐私里把每一类都列上，随机编号也算标识符 |
| 2.1 完整性 | 审核时崩了。提交前在一台老手机上从头用一遍 |
| 后台定位理由不足 | 商店说明和审核备注里都写上「锁屏后接着记录走过的路」 |
| 说明里写了没有的功能 | 商店说明只写这一版真有的 |

---

## 六、发布之后

看一周崩溃和无响应，商店里的反馈邮箱要有人看。出了严重问题，先停下放量，修好再发一个小版本——装上去的
版本收不回来。
