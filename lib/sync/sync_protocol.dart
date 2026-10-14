/// 同步服务端/客户端共享协议常量。
///
/// 三端（Windows 服务端、手机客户端、Cloudflare Tunnel 地址）共用，
/// 避免魔法数字散落各处。纯常量，无 IO，可零依赖单测。
library;

/// HTTP 服务默认端口。
const int kSyncServerPort = 47820;

/// UDP 局域网发现端口。
const int kSyncDiscoveryPort = 47821;

/// UDP 发现广播魔串（v1）。
const String kDiscoveryMagic = 'OVIMAP_SYNC/1';

/// 服务端广播间隔。
const Duration kDiscoveryBeaconInterval = Duration(seconds: 5);

/// 手机端监听窗口。
const Duration kDiscoveryListenWindow = Duration(seconds: 3);

// ---- REST 路径（与既有 SyncApi 兼容，新增配对/照片/WS）----

const String kPathPing = '/ping';
const String kPathIndex = '/index';
const String kPathPair = '/pair';
const String kPathWs = '/ws';

String projectPath(String cid) => '/project/$cid';
String projectHistoryPath(String cid) => '/project/$cid/history';
String projectRestorePath(String cid) => '/project/$cid/restore';

/// CadCraft 桥接端点（`docs/cadcraft-link.md` §7.3，Phase 1.5）：
/// `PUT/GET /project/:id/cadcraft`，与现有端点同鉴权、同信封、同 `baseRev`。
String cadcraftPath(String cid) => '/project/$cid/cadcraft';

// ---- Phase 2 实时 socket 双向同步（`docs/cadcraft-link.md` §8）----

///
/// - 端点 `GET /cadcraft/ws`（WebSocket 升级；与现有 `GET /ws` 进度推送分开）。
/// - 鉴权：复用同步中间件 `Authorization: Bearer <token>`（token 只走头，
///   绝不进 URL / 文件 / 日志）。
/// - 消息信封 `{seq?, type, opId, deviceId, sender, cid, updated_at, payload}`，
///   其中 `updated_at` **恒为 `null`**（`MapLabel` 无逐点时间戳，绝不编造；
///   轨迹 Feature 的 `timestamps` 同样恒 `null`，§2.5.2）。
/// - 冲突：滑洲云图（`sender == 'ovimap'`）优先，CadCraft 侧 stale 写被拒绝
///   并收到 `conflict` 报告（本任务裁决；设计文档 §8.3 的要素级 LWW 在此
///   被“ovimap 优先”取代——`updated_at` 恒 null，无法做 LWW 比较）。
/// - 冲突判定键：每要素的服务端 `seq`（`baseSeq`）；CadCraft 写操作须带上
///   该要素最后已知的 `baseSeq`，不符 → 冲突；ovimap 写操作永不因 stale
///   被拒绝。
const String kPathCadcraftWs = '/cadcraft/ws';

/// Phase 2 心跳间隔（设计 §8.4：30s `ping`）。
const Duration kCadcraftWsHeartbeat = Duration(seconds: 30);

/// 连续无 `pong` 次数上限（设计 §8.4：3 次视为断线）。
const int kCadcraftWsMaxMissedPongs = 3;

/// 重连退避：1s → 2s → 4s → … 上限 60s（设计 §8.4，指数退避）。
const Duration kCadcraftWsReconnectMin = Duration(seconds: 1);
const Duration kCadcraftWsReconnectMax = Duration(seconds: 60);

/// 服务端每工程保留的操作日志上限（设计 §8.2 建议 N=1000；超出则只提供快照）。
const int kCadcraftWsMaxLogOps = 1000;

/// CadCraft 桥接请求体上限（字符数；geojson 文本 / dxf base64 各自计）。
/// 超限 → 400 拒绝（防超大 body 撑爆服务端内存）。
const int kCadcraftMaxGeojsonChars = 32 * 1024 * 1024;
const int kCadcraftMaxDxfChars = 32 * 1024 * 1024;
String photoInitPath(String cid) => '/project/$cid/photos/init';
String photoChunkPath(String cid, String uploadId, int index) =>
    '/project/$cid/photos/$uploadId/chunk/$index';
String photoStatusPath(String cid, String uploadId) =>
    '/project/$cid/photos/$uploadId/status';
String photoCompletePath(String cid, String uploadId) =>
    '/project/$cid/photos/$uploadId/complete';

// ---- 配对 ----

/// 配对码位数。
const int kPairCodeDigits = 6;

/// 配对码有效期。
const Duration kPairCodeTtl = Duration(minutes: 5);

/// 二维码载荷版本。
const int kQrPayloadVersion = 1;

// ---- 照片分块 ----

/// 照片分块大小（256KB，弱网友好）。
const int kPhotoChunkSize = 256 * 1024;

/// 上传会话有效期（断点续传窗口）。
const Duration kUploadSessionTtl = Duration(hours: 24);

// ---- 服务端磁盘布局 ----

/// 服务端数据根（相对 AppData）。
const String kServerDataDirName = 'ovimap-sync';

/// 账号清单文件名。
const String kAccountsFileName = 'accounts.json';

/// 日期目录格式（yyyy-MM-dd）。
String dateDirName(DateTime dt) =>
    '${dt.year.toString().padLeft(4, '0')}-'
    '${dt.month.toString().padLeft(2, '0')}-'
    '${dt.day.toString().padLeft(2, '0')}';

// ---- cloudflared ----

/// cloudflared pinned 版本（运行时下载）。
const String kCloudflaredVersion = '2026.1.1';

/// Windows 可执行文件名。
const String kCloudflaredExe = 'cloudflared.exe';

String cloudflaredDownloadUrl(String version) =>
    'https://github.com/cloudflare/cloudflared/releases/download/'
    '$version/cloudflared-windows-amd64.exe';
