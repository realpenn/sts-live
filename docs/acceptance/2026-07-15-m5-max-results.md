# STS Live M5 Max 首版验收记录

（2026年7月20日）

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

根据现有自动化和本机资格测试结果，离线验收已通过，分离、路由、时间线、90分钟等效会话、代次隔离、缓存回看、内存和凭据扫描均满足书面门槛。

当前首版发布门禁仍为“阻断”。原因有二：一是本机 Keychain 未配置 Gemini API Key，真实 API 冒烟和90分钟长片抽验均未运行；二是安静对白等六类端到端中文配音样片尚未完成人工听审。Task 9 已确认的“6/6通过”仅对应声源分离器听审，不作为本次端到端配音听审结论。

| 验收项 | 当前状态 | 发布门槛 | 结论 |
|---|---:|---:|---|
| 离线自动化验收 | PASS | 全部指标达标 | 通过 |
| 真实 API 冒烟 | NOT_RUN_MISSING_USER_CREDENTIAL | 已配置时通过；未配置时如实记录 | 已记录，未运行 |
| 真实 API 90分钟长测 | NOT_RUN_MISSING_USER_CREDENTIAL | 必须在交互确认费用后通过 | 阻断 |
| 端到端主观听审 | PENDING（0/6） | 6/6通过 | 阻断 |
| 最终回归与发布 | BLOCKED | 上述必达项完成后执行 | 暂不转 Ready |

## 二、验收环境

| 项目 | 固定环境 |
|---|---|
| 机器 | Mac17,7，MacBook Pro，Apple M5 Max，18核 CPU，128 GB 内存 |
| 操作系统 | macOS 26.5.2（Build 25F84） |
| 开发工具 | Xcode 26.6，Swift 6.2 工具链 |
| 播放器 | IINA 1.4.4 |
| 插件/伴随服务 | 当前 `feat/end-to-end-release` Release 构建及本机开发链接 |
| 模型运行时 | Swift Release 进程内 MLX/Metal、Core ML、ONNX Runtime |
| 凭据来源 | 仅 macOS Keychain：service `sts-live.gemini`、account `api-key` |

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
5. 仓库凭据扫描未读取 Keychain 值，扫描结果为零发现。

## 四、真实 API 验收记录

2026年7月20日仅查询固定 Keychain 条目是否存在，查询未使用 `security ... -w`，未读取、输出或复制 API Key。当前条目不存在，结果如下：

| 项目 | 结果 | 后续动作 |
|---|---|---|
| 3分钟真实 API 冒烟 | `NOT_RUN_MISSING_USER_CREDENTIAL` | 用户通过 IINA 安全输入框配置 Key 后运行 |
| 90分钟真实 API 长片 | `NOT_RUN_MISSING_USER_CREDENTIAL` | 配置 Key 后，在脚本交互中明确确认费用再运行 |

长测不得通过环境变量、命令行参数或其他文件获取凭据，也不得以用户对一般实施步骤的预授权替代脚本内费用确认。实际执行命令为：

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
| 1 | 配置 Gemini API Key | 用户在 IINA 安全输入框操作 | 固定 Keychain 条目存在 |
| 2 | 执行3分钟真实 API 冒烟 | 已配置 Key；本机网络可用 | 模型、方向、PCM、短期令牌、转写和恢复全部通过 |
| 3 | 执行90分钟真实 API 长片 | 用户在脚本中确认费用；`STS_REAL_API_LONG_MEDIA` 指向不少于90分钟的本地媒体 | 机器报告 `status=PASS` |
| 4 | 完成六类端到端听审 | 真实链路可运行；固定样片就绪 | 本节逐项填写并达到6/6通过 |
| 5 | 执行最终回归 | 前四项完成 | `scripts/run-acceptance.sh --mode final` 返回 PASS |
| 6 | 提交并更新 PR | 最终回归通过 | 提交验收记录，PR 转 Ready 后合并 |

## 七、依据和证据位置

1. 书面设计规范：`docs/superpowers/specs/2026-07-15-iina-live-chinese-dubbing-design.md`。
2. 实施计划：`docs/superpowers/plans/2026-07-15-iina-live-chinese-dubbing.md`。
3. 分离器资格报告：`docs/benchmarks/separator-qualification.md`。
4. 内容路由资格报告：`docs/benchmarks/router-qualification.md`。
5. 本次离线机器报告：`.artifacts/acceptance-offline.json`。
6. 本次真实 API 状态报告：`.artifacts/acceptance-real-api.json`、`.artifacts/acceptance-real-long.json`。
