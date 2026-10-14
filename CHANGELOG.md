# CHANGELOG

> 版本记录：每次发布一个版本一条。更早的历史见 git log（提交信息体即变更记录）。

## [4.0.24+50] - 2026-10-14

滑洲云图 ↔ CadCraft 联动：剩余项 + Phase 2（分支 `feature/cadcraft-link`）。

- 导入对话框：选 `.ovimap.dxf` → 调已有 `CadcraftDxfImporter` → 预览新增/更新/跳过数 →
  确认导入，失败中文提示（DXF 不覆盖业务字段，顶点 ID 缺失时生成新 ID 并警告）。
- “发送到 CadCraft”UI：经同步桥接 `PUT /project/:id/cadcraft`（复用 `putCadcraft`），
  成功显示 rev，409 提示“滑洲云图优先覆盖 / 取消”二选一（覆盖至多一次重试），失败中文提示。
- Phase 2 实时 socket 双向同步（最小可用）：新端点 `GET /cadcraft/ws`，复用同步通道/鉴权；
  稳定 ID upsert；冲突 = 滑洲云图优先并报告；`timestamps` / `updated_at` 恒 null；
  断线重连指数退避（1s→60s），未 ack 操作重连后原序重发（服务端按 `opId` 去重）。
- 验收清单：`docs/cadcraft-acceptance-checklist.md`（真机像素验收步骤 + 预期截图点，
  全部条目未验收，不编造结论）。
- 测试：新增 22（DXF 字节导入 4 + 桥接发送 5 + 实时同步 13）；相关回归 77 通过；
  `flutter analyze` 0 error / 0 warning（本分支改动文件）。
- 未做：真机像素验收（待用户按清单验收）；outbox 进程重启后不重发（已知限制）；
  快照按 upsert 应用，不删除本地多余要素（防误删未发送的本地改动）。
