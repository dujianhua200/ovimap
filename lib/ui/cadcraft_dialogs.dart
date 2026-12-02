// CadCraft 联动对话框（自 dialogs.dart 拆出）：GeoJSON/DXF 导入、桥接发送、实时同步。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../export/geojson.dart';
import '../import/geojson_import.dart';
import '../import/cadcraft_dxf_import.dart';
import '../sync/cadcraft_bridge.dart';
import '../sync/cadcraft_realtime.dart';
import '../state/app_state.dart';
import 'dialogs.dart';


/// 从 CadCraft 导入 GeoJSON（按 ID 回填**当前工程**，往返同步）。
///
/// - 文件：CadCraft 侧 `GEOJSONEXPORT` 导出的同 schema GeoJSON
///   （`ovimap_id` / `ovimap_georef` / `ovimap_meta`，见 `docs/cadcraft-link.md`）；
/// - 匹配：按 `ovimap_id` upsert（已有且内容变化 → 更新；新增 → 追加；
///   内容相同 → 跳过），不重复、不丢 ID；
/// - 删除默认关闭：仅 `ovimap_deletes` + `delete_mode == "sync"` 时删除；
/// - 冲突（MVP，工程级粒度）：文件 `exported_at` ≤ 上次同步戳且内容不同 →
///   保留 ovimap 版本，冲突要素进报告（上次同步戳尚未持久化存储，本对话框
///   暂传 null，即不做冲突判定；见 `GeojsonLabelImporter.importGeojson`）；
/// - 落盘：一次快照覆盖整批改动（Ctrl+Z / 撤销可还原），经 `persistLabels`
///   同步写回草稿与已打开的收藏工程；
/// - 照片只回传文件名，不回传二进制；CadCraft 侧改了坐标/名称后导回即生效。
Future<void> showCadcraftImportDialog(
    BuildContext context, AppState st) async {
  FilePickerResult? picked;
  try {
    picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['geojson', 'json'],
      withData: false,
    );
  } catch (e) {
    if (context.mounted) toast(context, '打开文件选择器失败：$e');
    return;
  }
  if (picked == null || picked.files.isEmpty) return;
  final f = picked.files.first;
  final path = f.path;
  if (path == null || path.isEmpty) {
    if (context.mounted) toast(context, '读取失败：无法获取所选文件的内容');
    return;
  }
  final String text;
  try {
    text = await File(path).readAsString();
  } catch (e) {
    if (context.mounted) toast(context, '读取失败：$e');
    return;
  }
  // 先试算（纯函数，不改数据），供确认框展示。
  final CadcraftImportOutcome outcome;
  try {
    outcome = GeojsonLabelImporter.importGeojson(
      text,
      existing: st.labels,
    );
  } on FormatException catch (e) {
    if (context.mounted) toast(context, '导入失败：${e.message}');
    return;
  } catch (e) {
    if (context.mounted) toast(context, '导入失败：$e');
    return;
  }
  final report = outcome.report;
  if (!context.mounted) return;
  final lines = <String>[
    '文件：${f.name}',
    '将回填到当前工程「${st.projectName.isEmpty ? '当前草稿' : st.projectName}」'
        '（${st.labels.length} 个点）',
    '新增 ${report.added} 个 · 更新 ${report.updated} 个 · '
        '跳过 ${report.skipped} 个（内容相同）· 删除 ${report.deleted} 个',
  ];
  if (report.conflicts.isNotEmpty) {
    lines.add('冲突（已保留 ovimap 版本，未应用）：${report.conflicts.join('、')}');
  }
  if (report.warnings.isNotEmpty) {
    lines.add('警告：\n${report.warnings.join('\n')}');
  }
  lines.add('整批改动可撤销。');
  await showDarkDialog(
    context,
    title: '从 CadCraft 导入 GeoJSON',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          lines.join('\n'),
          style: const TextStyle(color: kTextSub, fontSize: 12),
        ),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('确认回填', () async {
        Navigator.pop(context);
        st.pushUndoSnapshot();
        st.labels = outcome.labels;
        st.persistLabels();
        if (context.mounted) {
          toast(context,
              '已回填：新增 ${report.added} 个 · 更新 ${report.updated} 个'
              ' · 跳过 ${report.skipped} 个 · 删除 ${report.deleted} 个，可撤销回退');
        }
      }, color: kGreen),
    ],
  );
}

/// 从 CadCraft 导入 `.ovimap.dxf`（带地理参照 DXF 回传，按 ID 回填**当前工程**）。
///
/// - 文件：CadCraft 侧导出的带 `OVIMAP_GEOREF` 地理参照的 DXF
///   （无 GEOREF → 整文件拒绝，绝不按错误投影导入，§3.6）；
/// - 流程：选文件 → 调已有 [CadcraftDxfImporter] 试算 → 预览新增/更新/跳过数 →
///   确认导入；失败中文提示；
/// - DXF 语义（§4.6）：不携带业务字段（光缆型号/段长等），导入**不覆盖**
///   现有业务字段；轨迹顶点 ID 依赖 `VERTICES_*` XRECORD，缺失时生成新 ID
///   并记入警告；无 `exported_at`，不做冲突判定、不做删除；
/// - 落盘：一次快照覆盖整批改动（可撤销），经 `persistLabels` 写回。
Future<void> showCadcraftDxfImportDialog(
    BuildContext context, AppState st) async {
  FilePickerResult? picked;
  try {
    picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['dxf'],
      withData: false,
    );
  } catch (e) {
    if (context.mounted) toast(context, '打开文件选择器失败：$e');
    return;
  }
  if (picked == null || picked.files.isEmpty) return;
  final f = picked.files.first;
  final path = f.path;
  if (path == null || path.isEmpty) {
    if (context.mounted) toast(context, '读取失败：无法获取所选文件的内容');
    return;
  }
  final Uint8List bytes;
  try {
    bytes = await File(path).readAsBytes();
  } catch (e) {
    if (context.mounted) toast(context, '读取失败：$e');
    return;
  }
  // 先试算（纯函数，不改数据），供确认框展示。
  final CadcraftImportOutcome outcome;
  try {
    outcome = CadcraftDxfImporter.importDxfBytes(bytes, existing: st.labels);
  } on FormatException catch (e) {
    if (context.mounted) toast(context, '导入失败：${e.message}');
    return;
  } catch (e) {
    if (context.mounted) toast(context, '导入失败：$e');
    return;
  }
  final report = outcome.report;
  if (!context.mounted) return;
  final lines = <String>[
    '文件：${f.name}',
    '将回填到当前工程「${st.projectName.isEmpty ? '当前草稿' : st.projectName}」'
        '（${st.labels.length} 个点）',
    '新增 ${report.added} 个 · 更新 ${report.updated} 个 · '
        '跳过 ${report.skipped} 个（内容相同）',
    '注意：DXF 不携带业务字段（光缆型号/段长等），导入不覆盖现有业务字段；'
        '轨迹顶点 ID 缺失时已生成新 ID，见警告。',
  ];
  if (report.warnings.isNotEmpty) {
    lines.add('警告：\n${report.warnings.join('\n')}');
  }
  lines.add('整批改动可撤销。');
  await showDarkDialog(
    context,
    title: '从 CadCraft 导入 DXF',
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          lines.join('\n'),
          style: const TextStyle(color: kTextSub, fontSize: 12),
        ),
      ],
    ),
    actions: [
      darkTextBtn('取消', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('确认回填', () async {
        Navigator.pop(context);
        st.pushUndoSnapshot();
        st.labels = outcome.labels;
        st.persistLabels();
        if (context.mounted) {
          toast(context,
              '已回填：新增 ${report.added} 个 · 更新 ${report.updated} 个'
              ' · 跳过 ${report.skipped} 个，可撤销回退');
        }
      }, color: kGreen),
    ],
  );
}

/// “发送到 CadCraft”经同步桥接 `PUT /project/:id/cadcraft`（§7.3，复用现有
/// [CadcraftBridge] + [putCadcraft]，GeoJSON 文本进 JSON 信封）。
///
/// - 前置：当前工程须已保存到收藏（须有工程 id）；同步须已配对；
/// - 成功 → 显示服务端 rev；409 → 弹出“滑洲云图优先覆盖 / 取消”二选一，
///   覆盖时按最新 rev 再 PUT 一次（至多一次重试），取消则保留服务端版本；
/// - 失败中文提示（401 令牌无效 / 网络异常等）。
/// - 本入口只发 GeoJSON（完整 ID 与属性）；DXF 请走导出里的文件分享。
Future<void> showCadcraftBridgeSendDialog(
    BuildContext context, AppState st) async {
  if (st.labels.isEmpty) {
    toast(context, '没有可发送的数据');
    return;
  }
  final sc = st.syncController;
  if (sc == null || !sc.configured) {
    toast(context, '同步未配置：请先在同步设置中配对服务器，再发送到 CadCraft');
    return;
  }
  final api = sc.syncApi;
  if (api == null) {
    toast(context, '同步未配置：请先在同步设置中配对服务器，再发送到 CadCraft');
    return;
  }
  final cid = st.activeCollectionId;
  if (cid.isEmpty) {
    toast(context, '请先把当前工程保存到收藏（保存后才有工程 id），再发送到 CadCraft');
    return;
  }
  final geojson = jsonEncode(GeojsonExporter.buildDocument(
    name: st.projectName.isEmpty ? '当前草稿' : st.projectName,
    labels: st.labels,
    sourceCollectionId: cid,
  ));

  var status = '待发送：${st.labels.length} 个点，将经同步桥接 PUT 到服务端'
      '（CadCraft 侧 GET 拉取）。点「发送」开始。';
  var sending = false;

  Future<void> doSend({required bool force}) async {
    if (sending) return;
    sending = true;
    final r = await CadcraftBridge.send(
        api: api, cid: cid, geojson: geojson, force: force);
    if (!context.mounted) return;
    if (r is CadcraftBridgeOk) {
      sending = false;
      toast(context, '已发送到 CadCraft，服务端 rev=${r.rev}');
      return;
    }
    if (r is CadcraftBridgeConflict) {
      sending = false;
      // 409 二选一：关状态框 → 开冲突确认框（showDarkDialog 无返回值）。
      Navigator.pop(context);
      await showDarkDialog(
        context,
        title: '版本冲突',
        content: Text(
          '服务端已有更新（rev=${r.serverRev}，设备 ${r.serverDeviceName.isEmpty ? '未知' : r.serverDeviceName}）'
          '。选「滑洲云图优先覆盖」用当前工程覆盖服务端；选「取消」保留服务端版本。',
          style: const TextStyle(color: kTextSub, fontSize: 12),
        ),
        actions: [
          darkTextBtn('取消', () {
            Navigator.pop(context);
            toast(context, '已取消，服务端版本保留');
          }, color: kTextSub),
          darkTextBtn('滑洲云图优先覆盖', () async {
            Navigator.pop(context);
            final r2 = await CadcraftBridge.send(
                api: api, cid: cid, geojson: geojson, force: true);
            if (!context.mounted) return;
            if (r2 is CadcraftBridgeOk) {
              toast(context, '已覆盖发送到 CadCraft，服务端 rev=${r2.rev}');
            } else if (r2 is CadcraftBridgeConflict) {
              toast(context,
                  '覆盖失败：服务端又有更新（rev=${r2.serverRev}），请稍后重试');
            } else if (r2 is CadcraftBridgeError) {
              toast(context, r2.message);
            }
          }, color: kGreen),
        ],
      );
      return;
    }
    if (r is CadcraftBridgeError) {
      sending = false;
      toast(context, r.message);
    }
  }

  await showDarkDialog(
    context,
    title: '发送到 CadCraft（同步桥接）',
    content: StatefulBuilder(
      builder: (ctx, setSt) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(status, style: const TextStyle(color: kTextSub, fontSize: 12)),
        ],
      ),
    ),
    actions: [
      darkTextBtn('关闭', () => Navigator.pop(context), color: kTextSub),
      darkTextBtn('发送', () async {
        // 状态行由 toast 汇报结果；发送中防重复点。
        await doSend(force: false);
      }, color: kGreen),
    ],
  );
}

/// CadCraft 实时同步（Phase 2，最小可用，`docs/cadcraft-link.md` §8）。
///
/// - 连接：复用同步通道/鉴权（`Authorization: Bearer` 走 WebSocket 握手头）；
/// - 入站：`op`/`snapshot` 按 `ovimap_id` upsert 到当前草稿（快照按 upsert
///   应用，不删除本地多余要素，避免误删未发送的本地改动）；`delete` 删本地
///   对应要素；每批入站改动为一次撤销快照；
/// - 出站：「推送当前工程」把当前草稿全量 Feature 逐条 upsert 到服务端；
/// - 冲突：本端被拒绝时记入日志（滑洲云图优先，CadCraft 侧改动未应用时
///   CadCraft 端会收到同样的 `conflict` 报告）；
/// - 断线：客户端指数退避重连（1s→60s），未 ack 操作重连后原序重发；
/// - 对话框关闭时断开连接；`timestamps` / `updated_at` 恒 null，不编造。
Future<void> showCadcraftRealtimeDialog(
    BuildContext context, AppState st) async {
  final sc = st.syncController;
  if (sc == null || !sc.configured) {
    toast(context, '同步未配置：请先在同步设置中配对服务器，再开实时同步');
    return;
  }
  final cid = st.activeCollectionId;
  if (cid.isEmpty) {
    toast(context, '请先把当前工程保存到收藏（保存后才有工程 id），再开实时同步');
    return;
  }
  final identity = sc.identity;
  var status = '未连接';
  final logs = <String>[];
  CadcraftRealtimeClient? client;

  void log(String s) {
    logs.add(s);
    if (logs.length > 30) logs.removeAt(0);
  }

  void applyRemoteFeatures(
      List<Map<String, dynamic>> features, String what) {
    CadcraftImportOutcome outcome;
    try {
      outcome = GeojsonLabelImporter.importFeatures(features,
          existing: st.labels);
    } on FormatException catch (e) {
      log('远程$what 解析失败：${e.message}');
      return;
    } catch (e) {
      log('远程$what 应用失败：$e');
      return;
    }
    final r = outcome.report;
    if (r.added == 0 && r.updated == 0 && r.deleted == 0) {
      log('远程$what：无变化（跳过 ${r.skipped}）');
      return;
    }
    st.pushUndoSnapshot();
    st.labels = outcome.labels;
    st.persistLabels();
    log('远程$what 已应用：新增 ${r.added} · 更新 ${r.updated}（可撤销）');
  }

  await showDarkDialog(
    context,
    title: 'CadCraft 实时同步（Phase 2）',
    barrierDismissible: false,
    content: StatefulBuilder(
      builder: (ctx, setSt) {
        void safeSetSt(void Function() fn) {
          try {
            setSt(fn);
          } catch (_) {}
        }

        Future<void> doConnect() async {
          if (client != null) return;
          final c = CadcraftRealtimeClient(
            base: identity.serverBase,
            token: identity.token,
            deviceId: identity.deviceId,
            deviceName: identity.deviceName,
            cid: cid,
            sender: 'ovimap',
            onStatus: (s) => safeSetSt(() => status = s),
            onOp: (op) {
              final opKind = op['op']?.toString();
              if (opKind == 'upsert') {
                final payload = op['payload'];
                final feature =
                    payload is Map ? payload['feature'] : null;
                if (feature is Map) {
                  applyRemoteFeatures(
                      [Map<String, dynamic>.from(feature)], '更新');
                }
              } else if (opKind == 'delete') {
                final payload = op['payload'];
                final id = payload is Map
                    ? payload['ovimap_id']?.toString()
                    : null;
                if (id != null && id.isNotEmpty) {
                  final idx = st.labels.indexWhere((l) => l.id == id);
                  if (idx >= 0) {
                    st.pushUndoSnapshot();
                    st.labels.removeAt(idx);
                    st.persistLabels();
                    log('远程删除已应用：$id（可撤销）');
                  } else {
                    log('远程删除：本地无 $id，已忽略');
                  }
                }
              }
              safeSetSt(() {});
            },
            onSnapshot: (features, seq) {
              applyRemoteFeatures(features, '快照');
              safeSetSt(() {});
            },
            onConflict: (conflict) {
              log('冲突：要素 ${conflict['ovimap_id']} 的本端写操作被拒绝'
                  '（${conflict['reason']}）');
              safeSetSt(() {});
            },
            onError: (m) {
              log('实时错误：$m');
              safeSetSt(() {});
            },
          );
          client = c;
          safeSetSt(() => log('正在连接实时同步…'));
          await c.connect();
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('工程：${st.projectName.isEmpty ? '当前草稿' : st.projectName}（$cid）',
                style: const TextStyle(color: kTextSub, fontSize: 12)),
            Text('状态：$status',
                style: const TextStyle(color: kTextSub, fontSize: 12)),
            const SizedBox(height: 8),
            const Text('说明：入站按 ovimap_id upsert；快照不删除本地多余要素；'
                '冲突时滑洲云图优先。',
                style: TextStyle(color: kTextSub, fontSize: 11)),
            const SizedBox(height: 8),
            SizedBox(
              height: 160,
              child: SingleChildScrollView(
                child: Text(
                  logs.isEmpty ? '暂无日志' : logs.join('\n'),
                  style: const TextStyle(color: kTextSub, fontSize: 11),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                darkTextBtn('连接', () async {
                  await doConnect();
                  safeSetSt(() {});
                }, color: kGreen),
                darkTextBtn('断开', () async {
                  final c = client;
                  client = null;
                  await c?.disconnect();
                  safeSetSt(() {
                    status = '未连接';
                    log('已断开');
                  });
                }, color: kTextSub),
                darkTextBtn('推送当前工程', () async {
                  final c = client;
                  if (c == null || !c.isConnected) {
                    toast(context, '请先点「连接」');
                    return;
                  }
                  final doc = GeojsonExporter.buildDocument(
                    name: st.projectName.isEmpty ? '当前草稿' : st.projectName,
                    labels: st.labels,
                    sourceCollectionId: cid,
                  );
                  final features = (doc['features'] as List)
                      .map((e) => Map<String, dynamic>.from(e as Map))
                      .toList();
                  for (final f in features) {
                    await c.sendUpsert(f);
                  }
                  safeSetSt(() => log('已推送当前工程：${features.length} 个要素'));
                }, color: kGreen),
              ],
            ),
          ],
        );
      },
    ),
    actions: [
      darkTextBtn('关闭', () async {
        final c = client;
        client = null;
        await c?.dispose();
        if (context.mounted) Navigator.pop(context);
      }, color: kTextSub),
    ],
  );
}

