# 排行榜服务器接口

想自己写一个 App 能连的排行榜服务端，照这份来。现成的在
[backends/](../backends/README.md)，部署见 [self-host.md](self-host.md)。

排行榜不靠服务器也能用：成绩可以扫码、组队互换。服务器只是让碰不到面的人也能看到彼此。

## 一条成绩

```jsonc
{
  "avatarBase64": "…",                    // 头像 JPEG，没有就是 ""；这串字最长 48 KB
  "displayName": "小明",
  "globalKm2": 1234.567891,               // 点亮的面积
  "globalPercent": 0.0000024204821,       // 占地球表面的几分之几，0 到 1
  "monthKm2": {},                         // 按月的面积，旧版 App 才有；现在一律交空的
  "peerId": "…",                          // 这个人的编号
  "publicKey": "…",                       // Ed25519 公钥，32 字节，base64
  "signature": "…",                       // Ed25519 签名，64 字节，base64
  "statsAt": "2026-12-25T10:11:12.345Z"   // 什么时候签的
}
```

**签名盖住除 `signature` 以外的每一个字段**，差一个字符都验不过，所以服务器存的、发的都要
原样。签的是这样拼出来的一串 UTF-8：

- 字段按名字从小到大排，`monthKm2` 里也一样，中间没有空格和换行；
- 字符串照 JSON 的写法；
- 数字用能还原的最短写法：`0.0024204821`、`1e-7`；整数不带小数点，`3.0` 写成 `3`。

App 那头在 `lib/services/leaderboard/leaderboard_model.dart` 的 `canonicalBytes()`，服务端在
`backends/server/lib/canonical.js`，两边由同一份夹具 `backends/test/fixtures/lb_vector.json`
锁着。改一边就要改另一边，旧版 App 签的也要还能验过。

## 服务器要守的规矩

App 拿到之后会自己再验一遍，所以服务器放松了只会害用它的人看不到成绩。

1. 签名不对的不收。
2. 一个 `peerId` 认准第一次见到的公钥，换了的不收。
3. 每人只留 `statsAt` 最新的一份。**比时间，不比大小**：面积重算之后变小了，也要换成新的。
4. `statsAt` 比现在晚 24 小时以上的不收，不然它会一直压着后来的。也不能替他改成现在，
   那样签名就不对了。

## 接口

都是 UTF-8 的 JSON，能压缩就压缩，带 `ETag`；请求带着 `If-None-Match` 又没变化时回 304。

### `GET /entries?top=100&me=<peerId>`

App 平时用的：前 `top` 名（最多 500），按面积从大到小；`me` 排在后面的话，单独加在最后。
每条多一个 `rank`（第几名）；头像只给编号 `avatar`，不带 `avatarBase64`：

```json
[ { "peerId": "…", "globalKm2": 1234.5, "rank": 1, "avatar": "0f3c…（32 位）", "…": "…" } ]
```

没有头像、或者 base64 写得不规范（拆开再拼对不上原来那串）的没有 `avatar`，照旧带
`avatarBase64`。响应头 `x-total-count` 是一共多少人。

App 拿 `avatar` 对应的图片填回 `avatarBase64` 再验签名；本机已经有的头像不再下。

### `GET /avatars/<编号>.jpg`

一张头像。编号是图片内容 SHA-256 的前 32 位十六进制，内容永远不变，可以让浏览器和 CDN 一直
留着：`cache-control: public, max-age=31536000, immutable`。没有这张回 404。

### `GET /entries`

全部成绩，头像写在每条里，顺序随意。旧版 App 只会这么取。

### `GET /entries/<peerId>`

一个人的，带头像。没有这个人回 404。

### `POST /entries`

交一条。头像和服务器上的一样时，可以不带 `avatarBase64`，只写 `"avatar": "<编号>"`；服务器
没有这张就回 409，App 会带上头像再交一次。

| 回应 | 含义 |
|---|---|
| 200 `{"accepted":true,"reason":"","rank":3,"total":120}` | 收下了，或者早就有同一份 |
| 200 `{"accepted":false,"reason":"…"}` | 没收：比已有的旧、公钥换了、时间太靠后、榜单满了 |
| 400 | 不是 JSON，或者缺字段、字段不对 |
| 401 | 要口令 |
| 409 | 没有这张头像，请整份再交 |
| 422 | 签名不对 |
| 429 | 太频繁 |

`rank` 和 `total` 可以不给，App 会用 `GET` 时得到的。`reason` 里写上 `publicKey`、`future` 或
`is full`，App 就能告诉用户是身份换了、手机的时间不准，还是榜单满了。

## 口令和限流

服务器设了口令时，App 交成绩会带 `Authorization: Bearer <口令>`；看榜单不用口令。

自带的服务端按来源 IP 限流，每分钟看榜单 60 次、交成绩 10 次、取头像 600 张，一条成绩最大
96 KB。整份榜单默认最多 16 MB，满了不收新人，已经在榜上的照样更新。

## 只实现一部分行不行

行。最少要有 `GET /entries` 和 `POST /entries`：App 发现不认 `top`（没有 `x-total-count`）就
按整份来收，也总是交整份。
