# 声源分离模型准入基准报告

（2026年7月16日）

## 一、基准结论

HTDemucs v4 已通过全部准入门槛。六类样片完成6/6人工听审，机器可读报告返回 `accepted=true`，`Models/manifest.json` 的 `selected_separator` 已固化为 `htdemucs-mlx-f32`，Task 9 准入门禁解除。

最终机器可读报告的总实时系数为0.0117；首次构建 Metal shader 后的最冷一次观测值为0.0934。对白衰减中位数为50.48 dB，90%覆盖下限为25.49 dB。当前值和最保守观测值均优于不高于0.50、不低于18 dB和不低于12 dB的书面门槛。

## 二、固定门槛及计算口径

准入门槛保持为：六类主观样片全部通过；总实时系数不高于0.50；对白衰减中位数不低于18 dB；至少90%的有效对白片段衰减不低于12 dB。`SeparatorQualification.accepted` 以边界测试固化上述数值。

客观测量以1秒为窗口，排除对白参考能量为零的窗口。对白残留通过伴奏输出在对白参考上的最小二乘投影系数计算，衰减值为该系数绝对值的负20倍常用对数。报告字段 `p90_dialogue_attenuation_db` 表示可覆盖至少90%有效片段的保守下限，不采用会掩盖尾部失败的高位百分数。

## 三、样片与模型来源

六类固定样片分别覆盖安静对白、对白叠加配乐、对白叠加效果音、重叠对白、混响对白和对白叠加密集配乐。对白由 macOS 系统语音合成本地生成，配乐和效果音由 FFmpeg 合成信号生成，不包含第三方作品。媒体本体按书面计划保存在 `.artifacts/audio-fixtures`，不进入 Git；`Fixtures/audio/manifest.json` 仅保存类别、路径、时长和人工评审状态。

1. HTDemucs v4：Swift MLX 实现固定到 `ed90a439e17be1859ce3831e27d1a1ae3f101270`；转换权重固定到 Hugging Face 提交 `d4519e24ddc2dd4a11d56a193092433d852c3961`。权重 SHA-256 为 `339d267a7a6983a11eedbdc00413c602a65e9b9103f695fb5c2b2a481cd9d297`，配置 SHA-256 为 `9258499513944fc062fbca0f11be425a446ec5702869a87e225323d7a57d2a01`。
2. Open-Unmix HQ：实现来源固定为 SigSep 官方仓库的 `umxhq`，代码许可为 MIT；Core ML 转换后端尚未实现，保持阻断。
3. MDX-Net vocal：实现来源固定为 UVR v5.6；个人使用权重与署名条件、具体权重校验值和 Core ML 转换均保持待审，不以 GUI 运行结果替代 Swift 伴随服务运行时。

## 四、机器与执行结果

- 机器：Mac17,7（MacBook Pro，Apple M5 Max，18核CPU，128 GB内存）。
- 系统：macOS 26.5.2（Build 25F84）。
- 工具链：Xcode 26.6，Developer 目录为 `/Applications/Xcode.app/Contents/Developer`；`xcodebuild`、`metal` 和 `coremlcompiler` 预检通过。
- 运行时：Swift release 进程直接调用 MLX/Metal；未使用 Python 或独立推理服务作为运行时。
- 速度：最终报告中48秒音频总推理耗时0.562秒，总实时系数0.0117；各例耗时为0.116、0.089、0.089、0.090、0.090和0.089秒。首次构建 Metal shader 后的最冷一次总耗时为4.483秒、实时系数为0.0934，仍满足门槛。
- 质量：44个有效1秒对白窗口的衰减中位数为50.48 dB，90%覆盖下限为25.49 dB。
- 契约：分离输出与输入等长，并保持时间范围和代次；声乐候选与伴奏相加可重构输入。

机器可读报告生成命令如下：

```bash
scripts/generate-audio-benchmark-fixtures.sh
uv sync --directory tools/model-lab --frozen
uv run --directory tools/model-lab --frozen model-lab prepare \
  --manifest ../../Models/manifest.json \
  --output ../../.artifacts/models
scripts/build-mlx-metallib.sh release
swift run -c release sts-model-bench \
  --fixtures Fixtures/audio/manifest.json \
  --models .artifacts/models \
  --json .artifacts/separator-report.json
```

最终基准命令以零状态退出；机器可读报告中 `accepted=true`、`selected_separator=htdemucs-mlx-f32`、`selection_reason=fastest_qualifying_candidate`，`stop_reason` 为空。

## 五、主观评审结果

2026年7月16日完成六类样片人工评审。评审逐例对比原始混音、对白候选和伴奏输出，确认伴奏中的对白不可辨识，且配乐、环境声和效果音没有不可接受的断裂、抽吸、金属音或整体静音，结论为6/6通过。

`Fixtures/audio/manifest.json` 的六个 `subjective_passed` 均为 `true`，`subjective_review_status` 为 `passed`。HTDemucs 是当前唯一完成全部门槛的候选，也是通过者中实时系数最低者，因此按书面规范获选。
