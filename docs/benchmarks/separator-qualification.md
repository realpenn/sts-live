# 声源分离模型准入基准报告

（2026年7月16日）

## 一、基准结论

本次准入未形成通过者，PR 3 按书面规范暂停在 Task 9，不下调或绕过任何质量阈值，`Models/manifest.json` 的 `selected_separator` 保持为空。

阻断原因是本机当前仅配置 `/Library/Developer/CommandLineTools`，未安装完整 Xcode，因而缺少 Swift MLX 所需的 Metal shader 编译链和 Core ML 模型编译器。该结论属于环境门禁失败，不代表候选模型质量不合格。

## 二、固定门槛

准入门槛保持为：六类主观样片全部通过；实时系数不高于0.50；对白衰减中位数不低于18 dB；至少90%的对白片段衰减不低于12 dB。`SeparatorQualification.accepted` 以边界测试固化上述数值。

## 三、候选与来源核验

1. HTDemucs v4：Swift MLX 实现固定到 `ed90a439e17be1859ce3831e27d1a1ae3f101270`；转换权重固定到 Hugging Face 提交 `d4519e24ddc2dd4a11d56a193092433d852c3961`，权重 SHA-256 为 `339d267a7a6983a11eedbdc00413c602a65e9b9103f695fb5c2b2a481cd9d297`。
2. Open-Unmix HQ：实现来源固定为 SigSep 官方仓库的 `umxhq`，代码许可为 MIT；Core ML 转换因编译工具链缺失未执行。
3. MDX-Net vocal：实现来源固定为 UVR v5.6；个人使用权重与署名条件、具体权重校验值和 Core ML 转换均保持待审，不以 GUI 运行结果替代 Swift 伴随服务运行时。

## 四、机器与执行证据

- 机器：MacBook Pro（Apple M5 Max，18核CPU，128 GB内存）。
- 系统：macOS 26.5.2。
- Swift：6.2 工具链；当前开发目录为 `/Library/Developer/CommandLineTools`。
- 已通过：分离后端等长、时间范围、代次和重构契约测试；固定准入阈值边界测试；机器可读工具链预检。
- 未执行：实际模型推理、六类样片主观评审、速度和对白衰减测量。

机器可读报告生成命令如下：

```bash
swift run -c release sts-model-bench \
  --fixtures Fixtures/audio/manifest.json \
  --models Models/manifest.json \
  --json .artifacts/separator-report.json
```

当前命令写入报告后以非零状态退出，`stop_reason` 为 `toolchain_unavailable`，三个候选均标记为 `blocked`。

## 五、恢复条件

安装完整 Xcode并将 `xcode-select` 指向其 Developer 目录，确认 `xcodebuild`、`metal` 和 `coremlcompiler` 可执行后，方可恢复 Task 9。恢复后必须生成六类自有或许可清晰的固定样片，依次完成模型准备、Swift 运行时推理、客观指标和主观评审；仅将全部门槛通过且实时系数最低的候选写入 `selected_separator`。
