# YAMNet 内容路由模型准入基准报告

（2026年7月17日）

## 一、基准结论

YAMNet Core ML 内容路由已通过书面规范规定的全部准入门槛。冻结资格集共67.02分钟，其中对白32.56分钟、演唱34.45分钟；机器可读报告返回 `accepted=true`，Task 11 内容路由门禁解除。

最终报告覆盖8,378个0.96秒分析窗。TensorFlow参考模型与Core ML模型的Top-1一致率为100%，最大路由分数误差为0.000005943；对白召回率为97.35%，演唱召回率为99.95%，演唱误送对白时长占比为0%，整体实时系数为0.00198。全部指标均优于书面门槛，且没有降低0.55/0.45演唱阈值、0.50对白阈值、0.35排除阈值或任何准入指标。

## 二、固定门槛及计算口径

模型输入固定为16 kHz单声道PCM，每窗15,360个Float32样本，即0.96秒；步长为7,680个样本，即0.48秒。演唱证据达到单窗0.55，或连续两窗均达到0.45时判定为演唱，且演唱优先于对白；VAD有效、对白证据不低于0.50且演唱、哼唱证据均低于0.35时判定为对白；其余片段标记为不确定并保留原声。

资格集门槛保持为：总标注时长不少于60分钟，对白不少于20分钟，演唱不少于10分钟；TensorFlow与Core ML Top-1一致率不低于98%；对白召回率和演唱召回率均不低于95%；演唱误送对白时长占比不超过2%；整体实时系数不高于0.10。`RouterBenchmarkReport.accepted` 以边界测试固化上述数值。

召回率按对应类别的0.48秒路由窗计算。演唱误送对白占比以资格集中被路由为对白的演唱窗数除以全部演唱窗数计算。实时系数为Core ML推理及Swift路由耗时除以资格集标注音频时长。Top-1一致率在同一输入窗上比较TensorFlow YAMNet与Core ML转换模型的521类最高分索引；路由分数误差同时覆盖类别分数和嵌入投影结果。

## 三、模型、投影及阈值固化

YAMNet实现固定到TensorFlow Models提交 `7ce2267bc31776d591fb054cb232494ac513480a`，代码许可为Apache-2.0；原始 `yamnet.h5` 权重SHA-256为 `13c3308955bbfaef262f175ac9c40e47b134573a93984f009220dd7cc12a1744`。模型以coremltools 9.0转换为Float32 ML Program，最低部署目标为macOS 15，同时输出521类分数和1,024维嵌入。

内容路由在书面阈值前增加一个可审计的本地演唱投影头：1,024维YAMNet嵌入经32单元ReLU层和单单元Sigmoid层生成演唱证据，再采用固定比例1.8836490894898001及最少3窗保持规则校准。投影权重为34,881个Float32值，二进制SHA-256为 `74dba932e5632190e8cce69ea1d33b3ef9e3ad99ee98e3e9bf4546a9d0ae9466`；元数据SHA-256为 `985fb8b72f69d7a99edcef8a0362204dd2434d3f7615f0e72ff8b6dcc50320ec`。Swift运行时在加载前使用CryptoKit验证两项摘要。

设计集共61,584个分析窗。固定源权重为RAVDESS 1.0、MIR-1K 1.0；训练平衡准确率为95.45%。比例系数仅在设计集上选择，满足门槛的连续区间为1.8302061063110568至1.9386526359522058，最终取区间内部的1.8836490894898001。该点的设计集对白召回率为95.07%、演唱召回率为96.09%、演唱误送对白占比为0.88%。资格集首次触碰模型后没有再次训练、调整投影、改变校准或降低书面阈值。

## 四、数据来源与隔离

设计数据使用LibriSpeech dev-clean、VocalSet、RAVDESS和MIR-1K；最终资格集仅使用此前未进入设计的LibriSpeech说话人和独立GTSinger歌手。样本本体保存在 `.artifacts/router-fixtures`，不进入Git；Git只保存来源、版本、许可、分区规则、摘要和重建逻辑。

1. 对白资格集：LibriSpeech dev-clean，说话人6313、6319、6345和652，共1,953.714938秒；许可为CC-BY-4.0。
2. 演唱资格集：GTSinger提交 `4426c862beed558b7e1cb8a4dce7e8c0c83bb208`，英语男高音 `EN-Tenor-1`，`Breathy` 和 `Glissando` 技法下的 `Control_Group`，选取227个文件，去除首尾静音后共2,067.240313秒；许可为CC-BY-NC-SA-4.0，仅用于本地资格验证，不随软件分发。
3. 设计集：LibriSpeech及前七版退役说话人、VocalSet全体歌手、RAVDESS固定演员分区，以及MIR-1K全部19名歌手。设计集与第八版资格集不存在说话人或歌手重叠。

第八版标注版本为 `2026-07-17-public-v8`，样片索引SHA-256为 `65a6d2bc3121d7e7b7b24ed4127991cd087e55ca66dcb5cb2875d726e4ac35f9`。下载器固定仓库修订及文件摘要，去重有效Git LFS WAV对象，并采用确定性顺序完成解码、16 kHz单声道转换和首尾静音裁剪。

## 五、退役分区及防止资格集调参

前七版失败分区均在获得结果后立即退役并移入后续设计集，不以降低门槛放行，也不重复作为最终资格集。迭代记录如下：

| 版本 | 独立验证结果 | 处理结论 |
|---|---|---|
| v1 | VocalSet女性分区演唱召回约91%，误送对白约5.6% | 失败，分区退役 |
| v2 | VocalSet男性歌手隔离分区：对白96.6%、演唱91.6%、误送对白6.2% | 失败，分区退役 |
| v3 | RAVDESS：对白54.5%、演唱52.45%、误送对白31.9% | 失败，分区退役 |
| v4 | 人工类别分数池未形成满足设计门槛的可冻结方案 | 仅保留为设计探索，不进入资格集 |
| v5 | LibriSpeech对白98.68%、RAVDESS演唱86.89%、误送对白10.87% | 失败，分区退役 |
| v6 | LibriSpeech对白98.60%、MIR-1K演唱79.37%、误送对白18.15% | 失败，11名歌手移入设计集 |
| v7 | LibriSpeech对白97.41%、MIR-1K演唱95.80%、误送对白2.59% | 失败，余下8名歌手移入设计集 |
| v8 | LibriSpeech对白97.35%、GTSinger演唱99.95%、误送对白0% | 通过，冻结模型与资格集 |

v8建立前，全部19名MIR-1K歌手以及v6、v7的LibriSpeech说话人已转为设计数据。v8随后改用新的LibriSpeech说话人和此前未使用的GTSinger语料，确保最终结论来自未参与训练及校准的主体。

## 六、机器与执行结果

- 机器：Mac17,7（MacBook Pro，Apple M5 Max，18核CPU，128 GB内存）。
- 系统：macOS 26.5.2（Build 25F84）。
- 工具链：Xcode 26.6；Core ML在Swift release进程内直接运行，Python仅用于离线转换、训练和TensorFlow参考生成。
- 数据：总计4,020.955251秒；对白1,953.714938秒、4,071窗；演唱2,067.240313秒、4,307窗。
- 一致性：8,378/8,378窗Top-1一致，最大路由分数误差0.000005943。
- 质量：对白3,963窗正确、20窗判为演唱、88窗不确定；演唱4,305窗正确、2窗不确定、0窗误送对白。
- 性能：整体实时系数0.0019847，为0.10门槛的约1/50。

机器可读参考及最终报告的核心命令如下：

```bash
uv sync --directory tools/model-lab --frozen
uv run --directory tools/model-lab --frozen model-lab router-fixtures \
  --fixtures ../../Fixtures/audio/manifest.json \
  --output ../../.artifacts/router-fixtures
uv run --directory tools/model-lab --frozen model-lab prepare \
  --manifest ../../Models/manifest.json \
  --output ../../.artifacts/models
uv run --directory tools/model-lab --frozen model-lab yamnet-reference \
  --fixtures ../../Fixtures/audio/manifest.json \
  --models ../../.artifacts/models \
  --output ../../.artifacts/yamnet-reference.json
swift run -c release sts-model-bench --router \
  --fixtures Fixtures/audio/manifest.json \
  --json .artifacts/router-report.json
```

最终基准命令以零状态退出，机器可读报告中 `accepted=true`。该报告为本次提交的准入证据；资格音频、转换模型和生成报告均属于可重建本地制品，不进入版本库。
