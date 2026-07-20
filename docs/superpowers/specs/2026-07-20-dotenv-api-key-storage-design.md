# STS Live `.env` API 密钥存储修订设计

**日期：**2026年7月20日

**状态：**待书面确认

**适用范围：**STS Live 本地 sidecar、IINA 密钥设置入口、真实 API 验收脚本

**修订目的：**消除开发和验收过程中因二进制反复构建、Keychain 访问控制重新确认而产生的密码弹窗。

# 一、现状与目标

## （一）现状

现行设计将长期 Gemini API Key 存储在 macOS Keychain。开发阶段的 sidecar 和真实 API 验收程序会反复重建，Keychain 可能把新产物视为新的调用方，导致系统持续要求输入登录密码。该行为已明显妨碍调试和验收。

## （二）目标

1. 取消运行时对 Keychain 的读取、写入和回退，不再触发 Keychain 授权弹窗。
2. 使用固定位置的 `.env` 文件保存 Gemini API Key，配置一次后可供 IINA sidecar 和真实 API 验收复用。
3. 保留现有 `Secret` 内存清零、日志脱敏、短期令牌兑换和费用确认机制。
4. 防止 `.env` 被 Git 跟踪、被打包进插件、进入诊断包或出现在日志中。

# 二、方案比较与决策

| 方案 | 使用体验 | 安全边界 | 实施成本 | 结论 |
|---|---|---|---|---|
| 固定 `.env` 文件 | 配置一次，不弹系统密码框 | 本机账户权限、文件权限和 FileVault | 低 | 采用 |
| 仅内存凭据服务 | 每次进程或系统重启后需重新输入 | 不持久化长期密钥 | 中 | 不采用 |
| 签名辅助程序加 Keychain | 配置后可长期使用 | Keychain 与稳定代码签名 | 高，开发构建仍需维护签名和 ACL | 不采用 |

本次采用固定 `.env` 文件。该方案不追求 Keychain 的逐应用访问控制；风险边界明确调整为：同一 macOS 用户账户下、具备读取该文件权限的进程可以读取 API Key。对当前个人本机使用场景，此取舍可接受。

# 三、文件位置与格式

## （一）正式运行位置

正式 sidecar 使用以下固定文件：

```text
~/Library/Application Support/com.colliderli.iina/plugins/
└── .data/com.realpenn.sts-live/.env
```

目录权限保持 `0700`，`.env` 文件权限为 `0600`。文件不得是符号链接，所有者必须是当前用户。

## （二）源码开发位置

从源码运行真实 API 验收时，允许使用仓库根目录 `.env`：

```text
<repository>/.env
```

验收脚本按以下顺序解析：

1. 仓库根目录 `.env`；
2. 正式运行位置 `.env`。

正式 sidecar 只读取正式运行位置，不遍历当前目录、父目录或其他用户目录。

## （三）文件内容

文件采用单行 dotenv 变量：

```dotenv
GEMINI_API_KEY=用户的Gemini_API_Key
```

解析器只读取 `GEMINI_API_KEY`，允许空行和以 `#` 开头的注释；不执行 shell 展开、命令替换、引号转义或其他变量。缺失、重复或空值均视为未配置。API Key 不通过命令行参数或进程环境传递。

# 四、配置与运行流程

## （一）命令行配置

新增 `scripts/configure-api-key.sh`。脚本使用无回显输入读取 API Key，默认写入正式运行位置；`--project` 写入仓库根目录，便于源码验收。脚本通过同目录临时文件原子替换目标 `.env`，并设置目录 `0700`、文件 `0600`。密钥不得出现在命令参数、shell 历史或脚本输出中。

## （二）IINA 配置

保留“设置或更新 Gemini API Key…”菜单和安全输入框，但保存目标从 Keychain 改为正式运行位置 `.env`。界面应明确显示存储位置和本机文件权限，不再声称使用 Keychain。

## （三）凭据使用

sidecar 或验收程序读取 `.env` 后，将值立即包装为现有 `Secret`。长期 Key 仅用于通过官方 AuthTokenService 兑换受约束的 ephemeral token；Live WebSocket 仍只发送短期令牌。使用结束后继续清零可变内存缓冲。

# 五、安全与隐私控制

1. 仓库 `.gitignore` 必须包含根级 `/.env`，同时保留可提交的 `.env.example`。
2. 安装、打包和诊断包流程不得复制仓库 `.env`；正式位置 `.env` 由配置脚本或 IINA 设置入口单独创建。
3. 仓库安全门禁必须确认 `.env` 未被 Git 跟踪；凭据扫描不得读取固定 `.env` 文件本身，避免扫描日志或错误上下文间接暴露密钥。
4. 日志、错误、测试报告只允许记录“已配置”“未配置”“权限不安全”或稳定错误码，不得记录值、长度、前后缀或哈希。
5. 真实 API 长片验收继续要求当次人工确认费用；`.env` 的存在不得绕过确认。
6. 删除插件数据目录会同时删除正式 `.env`。卸载和故障排查文档必须提示用户按需备份或重新配置。

# 六、异常处理

| 情形 | 处理方式 | 用户提示 |
|---|---|---|
| 文件不存在 | 不尝试 Keychain 或环境变量 | API Key 尚未配置，并给出配置命令 |
| 文件权限宽于 `0600` | 拒绝读取 | 执行 `chmod 600 <path>` |
| 文件为符号链接或所有者不符 | 拒绝读取 | 删除异常文件后重新配置 |
| 变量缺失、重复或为空 | 拒绝读取 | 重新运行配置脚本 |
| 原子写入失败 | 保留原文件 | 报告稳定错误码和目标路径，不包含值 |

# 七、迁移安排

1. 不自动读取或迁移原 Keychain 条目，避免再次出现授权弹窗。
2. 用户首次使用新版时，通过 IINA 菜单或 `scripts/configure-api-key.sh` 重新输入一次 API Key。
3. 新版验证通过后，文档可提示用户自行在“钥匙串访问”中删除旧的 `sts-live.gemini` 条目；程序不主动删除。
4. README、安装说明、安全说明、故障排查、原始设计规范和 Task 20 验收说明统一修订为 `.env` 方案。

# 八、测试与验收

1. 先用单元测试覆盖 `.env` 的正常读取、缺失值、重复值、空值、过宽权限、符号链接、所有者检查和原子覆盖。
2. 用脚本测试覆盖无回显配置、目标路径、权限、Git 忽略、打包排除和缺凭据状态。
3. 更新 token broker、IINA 安全输入框、假 Gemini 和真实 API 验收的依赖注入测试，删除对系统 Keychain 的运行时依赖。
4. 运行完整 Swift、插件、脚本、安全扫描和 Task 20 门禁；确认日志与报告不包含 API Key。
5. 只在上述离线门禁通过后进行一次真实 API 冒烟，确认不再出现 Keychain 密码弹窗；随后继续原定三分钟冒烟和九十分钟长片验收。

# 九、提交与 PR 安排

建议将本次修订拆分为以下独立提交：

1. `docs: revise API key storage design for dotenv`：书面设计及原始规范修订；
2. `test: specify dotenv credential behavior`：先提交失败测试和脚本门禁；
3. `feat: store Gemini API key in dotenv`：文件存储、配置脚本、broker 和 IINA 入口；
4. `docs: document dotenv credential setup`：README、安装、安全、排障和验收说明；
5. `test: record dotenv release acceptance`：完整验证结果和 Task 20 记录。

上述提交继续进入现有 `feat/end-to-end-release` 分支和草稿 PR，不另开并行 PR。真实 API 验收产生的运行日志和 `.env` 均不得提交。
