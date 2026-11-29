# 上游功能与修复筛选及移植（2026-11-29）

## 按建议移植的结果

5 项 Linux 修复已移植到现有单文件后端：`42da544a`、`e5ec4ba4`、`e9a3b45e`、`4f92ee8d`、`1627398b`。没有引入上游拆文件重构、版本/依赖调整、license 改动或其他平台代码变更。

保留本地可注入 BlueZClient、共享初始化 Future 和初始化失败后的重试行为。删除已无调用者的 Linux 内部 `stream_utils.dart`，由每个设备的一组原生监听向共享广播流发布事件。

移植时增加的边界处理：

- 服务发现只完成当前待处理请求，断连/移除后清除等待状态，不因迟到的 `ServicesResolved` 再次回包。
- 以底层流识别 characteristic，保留服务树中未变化的订阅，避免拓扑更新时丢掉已排队通知；断连/服务重置/设备替换时撤销旧订阅。
- BlueZ 可能在发出移除事件前删除 Device1 接口，导致已移除 wrapper 的地址为空、属性流不可读。缓存存活流并与当前设备集合比较完成清理；忽略已失效的排队新增事件。适配器也缓存流身份，避免读取已移除接口。
- 扫描先完成 service UUID 过滤，再计数/降采样；每轮重置计数，启动失败与停止调用均关闭结果发布。

新增测试位于 `packages/flutter_blue_plus_linux/test/transport_regression_test.dart`，覆盖重复 service/characteristic UUID、重复/连续扫描、service 过滤、启动失败和停止失败、事件驱动发现、断连/移除/重连、服务晚解析、多个订阅者、排队通知、服务重置、设备替换，以及 BlueZ 接口先移除的时序。旧实现首轮回归为 2 通过 / 13 失败；审查时补充的接口移除用例也先复现失败，再修复。

验证结果：

- 主包及 Linux / 平台接口 / Android / Darwin / OHOS / permission 的 Dart 回归：**115/115 通过**；其中 Linux **22 项**（新增 20 项，保留 2 项初始化测试）。
- Linux `flutter analyze --no-pub lib test`：无问题；`git diff --check`：通过。
- 本轮复查覆盖回调入口、共享广播、服务发现请求/响应、订阅增删、初始化/失败重试和扫描状态；未发现剩余阻断问题。
- 未验证真实 Linux / BlueZ / BLE 外设行为，未测量传输延迟或 p99；测试以模拟 BlueZ 事件与 wrapper 行为验证逻辑。没有修改 Android / Darwin / OHOS 原生代码，未重跑其原生构建。

复现（回归命令在 `packages/flutter_blue_plus`，静态分析在 `packages/flutter_blue_plus_linux`）：

```sh
/Users/shingo/fvm/default/bin/flutter test --no-pub test ../flutter_blue_plus_linux/test ../flutter_blue_plus_platform_interface/test ../flutter_blue_plus_android/test ../flutter_blue_plus_darwin/test ../flutter_blue_plus_ohos/test ../flutter_blue_plus_permission/test --reporter expanded
/Users/shingo/fvm/versions/3.41.9/bin/flutter analyze --no-pub lib test
```

以下筛选证据与行号基于修改前的 `d8ec6b8f`，保留为移植依据。

## 范围与结论

只筛选，不合并生产代码，不引入 license / 商业授权变更。GitHub、AtomGit 均已实际 fetch；依据提交 diff 与本地实现判断，不以未合并提交数或 patch-id 代替功能比较。

- 本地：`master` / `d8ec6b8f`。
- GitHub 主线：`59a7505c68706a6b8b41abbcea96df227cc66550`（2.3.16）。共同祖先 `70134845`。相对本地有 27 个未进入祖先链的提交，相对 2026-11-16 检查新增 4 个。
- AtomGit：`br_2.1.0_ohos=83185cfa`、`br_2.1.0_ohos_dev=5b8e7070`、`br_v2.3.14_ohos_dev=3b1f3908`、`br_3.41_dev=16653683`。
- 值得移植的功能修复共 5 项，全部在 Linux；其中 2 项为本次新增。Android / Darwin / Dart 公共层的既有修复已有等价实现；OHOS 的连接优先级、PHY 和扫描修复已移植。
- 未发现本轮可以据以宣称降低 Android / iOS / OHOS native↔Dart 传输延迟的新补丁或测量数据。

## 建议移植：Linux 的 5 项修复

| 提交 | 修复与本地证据 | 移植方式与风险 |
|---|---|---|
| `42da544a`（旧候选） | BlueZ 重建 characteristic wrapper 时，使用对象身份比较会给重复 UUID 分配错误 instanceId。本地 `localInstanceId` 与 `_instanceId` 仍使用 `identical`（`flutter_blue_plus_linux.dart:19,72`）。 | 高价值、小改动：两处改为比较底层 `propertiesChanged` stream。该提交发生在上游拆文件之前，不能以“目录重构”排除。补充同一底层对象对应不同 wrapper、同 UUID 不同对象的定位回归。 |
| `4f92ee8d`（2026-11-29 新增） | 重复扫描仍能发现已缓存设备，并支持连续扫描更新、按 divisor 降采样。本地 `onScanResponse` 只映射 `deviceAdded`（`:298`），不从 RSSI / 广播属性更新发布结果；`startScan` 也未保存当前扫描设置。 | 移植扫描状态、每轮计数和属性更新发布逻辑；停止/失败时清理状态。上游补丁依赖新后端的设备监听结构，不能直接 cherry-pick 到旧布局。验证两轮扫描、连续扫描、停止后无回调、启动失败恢复。 |
| `1627398b`（2026-11-29 新增） | 在结果发布前再次执行 service UUID 过滤。BlueZ 的多客户端过滤合并可能返回不符合本次扫描设置的设备；本地只有 `setDiscoveryFilter`（`:856`），没有结果侧过滤。 | 配合上一项扫描状态移植；过滤在计数与降采样之前执行，避免不匹配设备占用计数。验证匹配/不匹配、空过滤列表和重新扫描。 |
| `e5ec4ba4`（旧候选） | 服务发现改为监听 `ServicesResolved`，并处理设备移除/失效。本地仍为 `while (!device.servicesResolved)` 每 100ms 无期限轮询（`:430`）。公共 Dart 超时机制不能取消该后端循环。 | 值得单独移植行为，去掉后端永久等待；不要照搬整个设备状态重构。验证发现成功、未完成时断连/移除、超时后重试和重连旧响应。上游标题称“阻塞断连”，本轮未在本 fork 真机复现该具体表现。 |
| `e9a3b45e`（旧候选） | 显式管理适配器、设备和 characteristic 订阅，减少重复事件与服务发现后漏通知。本地通知流依赖 `devicesChanged.switchMap`（`:166` 起）；服务树后续解析完成时，未必伴随设备增删事件，已有订阅可能不覆盖新特征。 | 与上一项联合评估，保留本地初始化行为。验证服务晚于设备出现、服务重置重绑、移除设备清理、单次 Value 事件不重复、多个 Dart 订阅者。属于订阅生命周期修复，不是可直接承诺收益的性能补丁。 |

文件位置均指 `packages/flutter_blue_plus_linux/lib/flutter_blue_plus_linux.dart`。筛选时 Linux 测试仅覆盖初始化共享与失败重试，尚无上述场景的回归覆盖；移植后已新增上述测试。

移植顺序建议：先完成独立的 `42da544a`；再移植 `e5ec4ba4` / `e9a3b45e` 的订阅行为；最后接入 `4f92ee8d` / `1627398b` 的扫描发布与过滤。无需引入 `5ebfd259` / `1e3bd095` 的拆文件、重命名重构。

### 必须保留本地初始化修复

上游当前 `linux_backend.dart` 仍在 `await _client.connect()` 前设置 `_initialized = true`。本地使用共享 `_initializing` Future，且连接成功后才标记完成，支持并发启动与失败重试（本地 `:1075` 起，测试 `test/startup_test.dart`）。直接覆盖成上游版本会丢失这些保障。移植任何 Linux 修复时都要保留此逻辑及可注入 BlueZClient 的测试入口。

## 已有等价实现：无需重复合入

| 上游提交 | 内容 | 本地核对结果 |
|---|---|---|
| `23469211`（分支对应 `0bee5040`） | Darwin MTU 轮询优化 | 本地已有自适应轮询、稳定计数与断连清理，不逐字覆盖。 |
| `e750e798` | Android 无 CONNECT 权限读取名称不崩溃 | 本地已有 `safeDeviceName` 及权限处理。 |
| `6f3960e5` / `fcf66c06` | Android 重复/过期连接回调 | 本地已有 GATT 身份检查，且进一步隔离数据回调和 UI 队列投递。 |
| `8da57955` | Darwin 跳过受限 UUID 继续发现 | 本地已有 `CBErrorUUIDNotAllowed` 分支。 |
| `2a0079e1` | mutex 仅唤醒下一等待者 | 本地已有 `Queue<_MutexWaiter>` FIFO 队列。 |
| `50eabf44` | `setLogLevel` 的 color 标注 bool | 当前本地已是 `{bool color = true}`（`flutter_blue_plus.dart:548`）。 |
| `ec2d2572` | characteristic write 去掉 `Future.value()` | 当前本地已是 `return;`（`bluetooth_characteristic.dart:252`）。 |

## OHOS 与其他分支

- `br_2.1.0_ohos` 与合入基线相同；`br_2.1.0_ohos_dev` 相对基线只改 OpenHarmony 文档与主包依赖路径，原生 `.ets` 无变动；`br_3.41_dev` 原生 `.ets` 与基线也无差异。
- `br_v2.3.14_ohos_dev` 的实质原生实现仍集中在 `c78bc9b4`，其后该包无新增提交。扫描 JS 数组解码、短 UUID 展开、连接优先级和 PHY 已由本地 `82bb3466` 移植；当前与上游的相关实现 diff 主要体现本地会话/服务版本隔离等增强，不能整包回退。
- `c78bc9b4` 的重复 service UUID 算法使用全局位置；本地已有处理重复 service / characteristic 的实现及过期句柄防护，暂不替换。该提交还含 Hypium / Dart / 真机测试和宿主构建配置；可按测试需求单独评估，不能将这些内容算作未合入的新传输功能。
- GitHub `feature/native-bluetooth-packages=ab6b2f21`，相对当前主线独有 5 个提交，新增 `AndroidBluetooth` / `CoreBluetooth` 包并替换后端；不作为常规补丁合入，暂无本轮实测证据支持其降低传输延迟。
- `feature/semi-federated=2b8bfc78` 为目录/API 结构迁移，暂不合入。`fix/ios-mtu-poll-lifecycle` 已有等价逻辑；`patch-1=220cadfa` 仅删注释，无新功能。

## 排除与低优先级内容

- `3a2c0606`：商业 license 1.6 / Global tier，按用户既有要求排除。本地蓝牙 permission 包属于设备权限，继续保留其定制逻辑。
- `5ebfd259` / `1e3bd095`：Linux 拆文件与重命名，不单独合并；并不因此排除其前后的真实修复。
- `23261064` / `49154276` / `d04db72f`：Windows pub.dev 依赖约束。本地使用 fork 的 git ref，不能照搬覆盖依赖配置，当前不建议合入。
- `9d653a73`：issue 模板补充 Linux / Windows，可选文档维护；本次 4 个新提交之一。
- `af251490` / `65494c2b`：注释整理，无运行时收益。
- `9d3c2180` / `b9078b40` / `e6174b33` / `f8bcf30a` / `59a7505c`：版本发布，不覆盖本地 tag 与 federated git ref。`59a7505c` 为本次 4 个新提交之一。

## 对旧记录的纠正与验证边界

2026-11-16 记录的“实质修复本地已全部移植”范围过宽：Linux 的上述 3 个旧修复仍有实际缺口，其中重复 UUID 修复无需引入后端重构。旧表中“write 冗余 Future 本地无”和“color 标注可选”也已与当前源码不符；OHOS 新 API 的“尚待移植”结论同样应以本次代码核对为准。

筛选阶段仅执行远端拉取、提交 diff 与本地实现/现有测试的静态核对；随后按用户指令完成上述移植与回归验证，未测真机 BLE 或延迟。临时 `refs/check-gh/*` 与 `refs/check-atomgit/*` 在检查后清理，remote 配置不变。
