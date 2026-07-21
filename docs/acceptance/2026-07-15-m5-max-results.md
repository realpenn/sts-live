# STS Live M5 Max 首版验收记录

（2026年7月20日；2026年7月21日补录 dotenv 凭据方案验收结果）

<!-- sts-live-acceptance
{
  "schema_version": 1,
  "end_to_end_subjective": {
    "status": "PENDING",
    "passed": 0,
    "required": 6
  }
}
-->

## 一、验收结论

根据现有自动化和本机资格测试结果，离线验收已通过，分离、路由、时间线、90分钟等效会话、代次隔离、缓存回看、内存和凭据扫描均满足书面门槛。该90分钟结果来自假服务离线等效会话，是既有运行事实，不代表本次已完成90分钟真实 API 长测。

2026年7月20日凭据实现已从 Keychain 迁移为固定 `.env`。下文保留的 Keychain 检查和首轮冒烟仅为迁移前历史事实，现已废止，不证明现行运行时凭据路径。2026年7月21日使用用户指定的 `Girls.Band.Cry.S01E04` 媒体完成修复后三段隔离、三个不同源片段的严格3分钟真实 API 冒烟，机器报告为 `PASS`，运行期间完全未出现 macOS Keychain 密码框。当前首版发布门禁仍因安静对白等六类端到端中文配音样片人工听审尚未完成而保持“阻断”。用户已明确本次收尾不严格要求90分钟真实 API 长测，该流程保留为可选、待执行项，不作为本次收尾的阻断原因。Task 9 已确认的“6/6通过”仅对应声源分离器听审，不作为本次端到端配音听审结论。

| 验收项 | 当前状态 | 发布门槛 | 结论 |
|---|---:|---:|---|
| 离线自动化验收 | PASS | 全部指标达标 | 通过 |
| 真实 API 冒烟 | PASS | 现行 dotenv 凭据来源、有效源片段绑定及其余机器检查全部通过 | 通过 |
| 真实 API 90分钟长测 | NOT_RUN_OPTIONAL | 如执行，须准备本地媒体并在交互中确认费用 | 不阻断本次收尾 |
| 端到端主观听审 | PENDING（0/6） | 6/6通过 | 阻断 |
| 最终回归与发布 | AUTOMATED_PASS / SUBJECTIVE_PENDING | 自动化回归通过且端到端主观听审6/6通过 | 暂不转 Ready |

## 二、验收环境

| 项目 | 固定环境 |
|---|---|
| 机器 | Mac17,7，MacBook Pro，Apple M5 Max，18核 CPU，128 GB 内存 |
| 操作系统 | macOS 26.5.2（Build 25F84） |
| 开发工具 | Xcode 26.6，Swift 6.2 工具链 |
| 播放器 | IINA 1.4.4 |
| 插件/伴随服务 | 当前 `feat/end-to-end-release` Release 构建及本机开发链接 |
| 模型运行时 | Swift Release 进程内 MLX/Metal、Core ML、ONNX Runtime |
| 现行凭据来源 | 固定 `.env`：源码验收优先仓库根目录，缺失时使用正式路径 |
| 历史凭据来源（已废止） | macOS Keychain：service `sts-live.gemini`、account `api-key` |

## 三、离线自动化验收结果

执行命令如下：

```bash
scripts/run-acceptance.sh \
  --mode offline \
  --duration 90m \
  --report .artifacts/acceptance-offline.json
```

机器可读报告返回 `status=PASS`。资源数据分别采用 macOS `time -l` 的 `maximum resident set size` 作为稳定工作集上界、`peak memory footprint` 作为峰值口径，避免将两个字段混用。

| 指标 | 实测值 | 书面门槛 | 结果 |
|---|---:|---:|---:|
| 分离实时系数 | 0.0511685 | `<= 0.50` | PASS |
| 路由实时系数 | 0.00195590 | `<= 0.10` | PASS |
| 普通对白调度起始误差 | 0 ms | `<= 500 ms` | PASS |
| 等效会话时长 | 90分钟 | `>= 90分钟` | PASS |
| 连接轮换次数 | 10次 | `>= 9次` | PASS |
| 序列完整性 | 无丢失、重复或错序 | 必须保持 | PASS |
| 代次隔离 | 未接收旧代次输出 | 必须保持 | PASS |
| 稳定工作集上界 | 1,562,492,928字节（约1.46 GiB） | `< 4 GiB` | PASS |
| 峰值内存占用 | 5,150,705,320字节（约4.80 GiB） | `<= 8 GiB` | PASS |
| 缓存回看 Gemini 请求 | 0次 | 0次 | PASS |
| 凭据扫描 | 0项发现 | 0项发现 | PASS |

补充证据如下：

1. Release 验收契约共4项，4/4通过。
2. Silero 六类固定样片 Python 参考一致性测试通过。
3. 90分钟假服务会话完成10次主动轮换，并验证恢复句柄、输出序列和代次隔离。
4. 分离器和 YAMNet 路由器均重新执行本机资格基准，未直接以历史报告替代本次测量。
5. 当时的仓库凭据扫描未读取 Keychain 值，扫描结果为零发现；该项仅为迁移前历史证据，已废止为现行凭据路径证明。

## 四、真实 API 验收记录

### （一）迁移前历史事实（已废止为现行凭据证据）

2026年7月20日在沙箱外确认固定 Keychain 条目存在，查询未使用 `security ... -w`，未读取、输出或复制 API Key。其后执行首轮3分钟真实 API 冒烟，脚本仅通过 Keychain 读取凭据，运行期间未出现密码输入提示。首轮机器报告返回 `status=PASS`，12项连通性及资源检查全部通过。上述运行事实保持原样，但 Keychain 路径现已废止，不作为当前 dotenv 实现的发布证据。

| 项目 | 实测结果 | 结论 |
|---|---|---|
| 模型与翻译方向 | 模型有效，日文转简体中文方向有效 | PASS |
| 输入与输出格式 | 输入为16 kHz单声道S16LE；输出为24 kHz单声道S16LE | PASS |
| 转写与音频输出 | 输入转写1112条、输出转写1111条、音频输出1112条 | PASS |
| 故障与协议 | 总故障、断连故障、限流故障、协议违规和无效PCM均为0 | PASS |
| 恢复与代次隔离 | 完成1次恢复连接，序列连续，未接收旧代次输出 | PASS |
| 资源占用 | 稳定工作集上界46,563,328字节；峰值20,939,520字节 | PASS |
| 运行时间 | 目标180秒，实际墙钟205.14秒 | PASS |
| 90分钟真实 API 长片（迁移前记录） | 本地默认媒体不存在，`STS_REAL_API_LONG_MEDIA` 未配置，未触发付费运行 | 当时阻断；现行已调整为可选、待执行且不阻断本次收尾 |

首轮连续翻译模式以音频输出、转写、故障、序列连续性和恢复连接作为可用性判据。Gemini Live Translation 为连续流式处理，服务器未返回逐轮 `turnComplete`，首轮报告记录 `completed_response_count=0`。现行实现不再把客户端静默伪装成服务端完成；生产对白在显式首包、静默和总截止策略后关闭并排空该段连接，以连接隔离阻止晚到输出跨段绑定。现行三分钟 runner 必须提交三个不同片段和互不重叠的媒体范围，逐段关闭并等待收集器完成后再进入下一段；本段历史单片段结果不能证明该约束，且不含现行 dotenv 凭据来源证明，因此仍不作为当前实现的发布证据。

### （二）现行 dotenv 门禁

本次真实 API 门禁固定为3分钟冒烟。源码验收应先无回显配置仓库根目录 `.env`；验收脚本优先读取该文件，仅在其不存在时读取正式路径 `~/Library/Application Support/com.colliderli.iina/plugins/.data/com.realpenn.sts-live/.env`：

```bash
scripts/configure-api-key.sh --project
scripts/run-acceptance.sh --mode real-api-smoke --minutes 3
```

两类 `.env` 的包含目录权限为 `0700`、文件权限为 `0600`。验收程序不从旧 Keychain 条目、进程环境变量或命令行参数回退读取 API Key。

2026年7月21日使用用户指定的 `Girls.Band.Cry.S01E04` 媒体执行修复后命令。runner 将180秒输入划分为三个不同 `segmentID` 和互不重叠的媒体范围，每段独立建连、关闭并等待事件收集器结束；第一段仍完成恢复连接与持续输入并行。外层报告和 runner 报告均返回 `status=PASS`；外层报告记录 `credential_source="fixed dotenv file"`，三个源片段全部被观察且顺序有效，运行期间完全未出现 macOS Keychain 密码框。该无密码框结论来自本次交互运行的直接观察，不以历史 Keychain 冒烟推定。

| 项目 | 实测结果 | 结论 |
|---|---|---|
| 运行时间 | 目标180秒；实际墙钟186.04秒 | PASS |
| 转写与音频输出 | 输入转写932条、输出转写929条、音频输出963条 | PASS |
| 源片段绑定 | 三个不同片段、媒体范围互不重叠且连续覆盖180秒；全部被观察并保持单调顺序 | PASS |
| 恢复连接 | 1次 | PASS |
| 故障与协议 | 总故障、断连、限流、协议违规、无效PCM及无效源绑定均为0 | PASS |
| 资源占用 | 稳定工作集上界43,843,584字节；峰值12,305,128字节 | PASS |
| 凭据与报告安全 | 凭据来源为固定 dotenv 文件；四个真实冒烟报告文件安全扫描零发现；无 Keychain 密码框 | PASS |

同日修复后完整回归通过：Swift 测试316/316（38个 suite），插件测试69/69，插件 typecheck 和 build、Swift Release build、ShellCheck、Task 19、Task 20、仓库安全扫描及 `git diff --check` 均退出0。Swift Release build仅出现 ONNX macOS target warning，不影响构建结果。

90分钟真实 API 长测为可选流程，当前状态仍为待执行，不是本次收尾的必达项。如后续决定执行，凭据仍只按固定 `.env` 优先级读取，不得以进程环境变量或命令行参数传入 API Key，也不得以用户对一般实施步骤的预授权替代脚本内费用确认。执行命令为：

```bash
scripts/run-acceptance.sh \
  --mode real-api-long \
  --duration 90m \
  --require-cost-confirmation \
  --report .artifacts/acceptance-real-long.json
```

## 五、端到端主观样片记录

本节验收对象为“原片输入至中文配音输出”的完整链路，包含分离、内容路由、Gemini 翻译、语音输出、调度、混音和播放，不等同于 Task 9 的分离器样片听审。

| 类别 | 状态 | 客观记录 | 听感记录 | 结论 |
|---|---|---|---|---|
| 安静对白 | PENDING | 待填写起始误差、连续性及回退情况 | 待人工听审 | 待定 |
| 音乐对白 | PENDING | 待填写对白覆盖、配乐连续性及电平 | 待人工听审 | 待定 |
| 战斗 | PENDING | 待填写爆发音效保留、对白可懂度及延迟 | 待人工听审 | 待定 |
| 多人抢话 | PENDING | 待填写重叠段覆盖、错序及丢句情况 | 待人工听审 | 待定 |
| 耳语/喊叫 | PENDING | 待填写动态范围、漏检及回退情况 | 待人工听审 | 待定 |
| 歌曲切换 | PENDING | 待填写歌曲保留、对白恢复及切换毛刺 | 待人工听审 | 待定 |

任何一类不通过，或未形成可核验记录，PR 均保持 Draft，不宜提前承诺首版发布完成。

## 六、后续工作清单

| 序号 | 工作事项 | 前置条件 | 完成标志 |
|---:|---|---|---|
| 1 | 完成六类端到端听审 | 真实链路可运行；固定样片就绪 | 本节逐项填写并达到6/6通过 |
| 2 | 可选：准备90分钟长片媒体 | 决定执行长测；`STS_REAL_API_LONG_MEDIA` 指向不少于90分钟的本地媒体 | 本地媒体可读且时长符合要求 |
| 3 | 可选：执行90分钟真实 API 长片 | 用户在脚本中确认本次费用 | 机器报告 `status=PASS`；不作为本次必达门禁 |
| 4 | 更新 PR 放行状态 | 必达门禁和自动化回归通过 | 提交验收记录；主观听审通过后再决定将 PR 转 Ready |

## 七、依据和证据位置

1. 书面设计规范：`docs/superpowers/specs/2026-07-15-iina-live-chinese-dubbing-design.md`。
2. 实施计划：`docs/superpowers/plans/2026-07-15-iina-live-chinese-dubbing.md`。
3. 分离器资格报告：`docs/benchmarks/separator-qualification.md`。
4. 内容路由资格报告：`docs/benchmarks/router-qualification.md`。
5. 本次离线机器报告：`.artifacts/acceptance-offline.json`。
6. 现行 dotenv 真实 API 冒烟报告：`.artifacts/acceptance-real-api.json`、`.artifacts/acceptance-real-api.runner.json`、`.artifacts/acceptance-real-api.runner.log`、`.artifacts/acceptance-real-api.runner.time`。
7. 迁移前90分钟真实 API 长测未运行状态报告：`.artifacts/acceptance-real-long.json`；该文件不是现行 dotenv 长测通过证据，现行可选长测仍无 `PASS` 报告。
