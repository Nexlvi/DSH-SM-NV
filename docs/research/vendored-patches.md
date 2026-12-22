# vendored 脚本补丁记录

`engine/scripts/*.ps1` 是上游 `dsh-cvc` 仓库 `scripts/*.ps1` 的**副本**（正本只读，未改动；可用 `DSH_CVC_SOURCE` 指向本机检出）。
任何对副本的改动都必须记在这里，并在 `npm run vendor` 重新拉取后**重新应用**——否则下一次 vendor 会静默冲掉补丁。

所有补丁都以 `# PATCH(dsh-computer-control) #N` 注释标记，可用
`Select-String -Path engine/scripts/*.ps1 -Pattern 'PATCH\(dsh-computer-control\)'` 一次列出。

行号是**打过补丁之后**的副本行号。

| # | 文件 | 副本行 | 一句话 |
|---|---|---|---|
| 1 | `act.ps1` | 950 | step 结果字段白名单补齐 `gettext.text/via`、`setvalue.value`、`activate.is_foreground`、`focus.focused` 等 20 个字段 |
| 2 | `act.ps1` | 142 | step 级失败不再 `exit 2` 丢整批结果：新增 `Fail-Step`，先输出 `{ok:false,results:[…]}` 再退出 |
| 3 | `capture.ps1` | 302 / 396 | 帧签名（32×32）供 node 侧差分 + `foreground` 快照（句柄/类名/标题/pid） |
| 3b | `act.ps1` | 1044 | 把 `frame.foreground` 透传到批次结果顶层 |
| 4 | `inspect.ps1` | 190 | `$Patterns.Count` → `@($Patterns).Count`（单 pattern 元素在 StrictMode 下必崩） |
| 5 | `input.ps1` | 见下 | **授权闸门覆盖所有注入动词**（原先只有元素寻址的 4 个动词受检） |
| 6 | `act.ps1` | 见下 | `run` 拒绝启动永不接受的应用（硬拒绝表 + 用户 deny 列表里的 exe） |
| 7 | `input.ps1` | 见下 | `target`/`name` 寻址在未显式给句柄时回落注入瞬间的前台窗口（同批 `activate` 后可用） |
| 8 | `inspect.ps1` | 389 | 树输出顶层新增 `focused_element` / `selected_text`（Codex 式结构化 AX 上下文）；只报告归属目标窗口的焦点，密码框脱敏且不取选中文本 |
| 9 | `input.ps1` | 1387 | `text` 注入前检查 UIA `IsPassword`，密码框硬拒绝（剪贴板与 SendInput 之前），交还用户输入 |

## PATCH #5 — 授权闸门覆盖全部注入路径

**为什么**：`Assert-TargetAllowed` 原先只在 `click(element)` / `setvalue` / `gettext` / `focus` 里被调用，
而 `text`、`key`、`click(x,y)`、`drag`、`scroll`、`activate` 完全不查策略。工具描述写着"输入只送到已授权应用"，
实际上是假话：未授权的窗口照样能打字、能坐标点击。实测未授权 notepad 上 `text` 成功、`gettext` 被拒。

**怎么改**：在每个动词注入**之前**解析目标窗口并 `Assert-TargetAllowed`：

| 动词 | 目标解析 | 位置 |
|---|---|---|
| `click`（坐标模式） | `Resolve-PointWindow $X $Y` → `.root`（给了 `-Hwnd` 就用它） | `input.ps1` click 坐标分支开头 |
| `drag` | 同上（起点） | `input.ps1` drag 开头 |
| `scroll` | 同上 | `input.ps1` scroll 开头 |
| `text` | `[DshCvcInput]::GetForegroundWindow()`（SendInput 只送到前台） | `input.ps1` text 开头 |
| `key` | 同上 | `input.ps1` key 开头 |
| `activate` | 解析出的目标 hwnd | `input.ps1` activate 解析完标题/句柄之后 |

`move` 不检（只移动合成指针，不产生输入事件）。
`policyChecked` 按 hwnd 缓存，每个不同窗口只付一次 `policy.ps1` 调用（约 400ms）；同一次 act 里重复点同一窗口不再付。

**副产物**：`text`/`key` 在前台是 DSH 自己（`deepseek harness.exe`，硬拒绝表）时会被拒——
这正好挡住"按键被静默丢弃到 DSH 输入框"的最坏情况。实测：notepad 关掉后前台回落到 DSH，`key N` 立刻被拒。

## PATCH #6 — `run` 的启动前检查

`run` 是唯一会改变系统状态的动词，且被启动的程序在启动前无法授权。改为启动前比对
`ALWAYS_DENY`（DSH、密码管理器、锁屏/UAC）**加上**用户在 `policy.json` 里 deny 的 exe 名，
命中就 `Fail-Step`。命令行首 token 尽力解析（`start foo` 这种解析不到 `foo`，属已知盲区）。

---

## 已知约束（不是补丁，但决定插件层怎么写）

1. **`capture.ps1` 把观测记录写死在包目录内**：`$PSScriptRoot\..\runtime\_last-observation.json`，没有参数可改。
   所以插件包目录**必须可写**才能用坐标溯源；只读安装时 capture 的写入会被它自己的 `try{}catch{}` 吞掉，溯源静默失效。
   `engineInfo().observationFile` 暴露了这个路径。
2. **`policy.ps1` 的策略文件写死在 `%USERPROFILE%\.dsh-cvc\policy.json`**，与正本 dsh-cvc **共享**。
   这是刻意的：`input.ps1` 用同一份做强制，指到别处会造成"已授权"与"被强制"脱节。
3. **PowerShell 5.1 的 `-Encoding UTF8` = 带 BOM**。`_last-observation.json` 以 BOM 开头，`JSON.parse` 会抛错；
   node 侧读它必须先 `replace(/^\uFEFF/, '')`（`engine.mjs` 已处理）。
4. **`npm run vendor` 会覆盖以上全部补丁**，vendor 后必须重新应用，或把补丁折进正本再 vendor。
5. **授权闸门的边界**：补丁 #5 之后，注入类动词全部受检；`Assert-TargetAllowed` 在拿不到 hwnd（`IntPtr.Zero`）时
   仍会直接放行——这是"解析不出目标就不阻断"的保守选择，插件层不能把"授权通过"当成安全边界。
6. **`element:"0"` 是根元素路径**，在部分窗口上会让 `$t.name` 在 StrictMode 下抛"找不到属性 name"。用 `inspectUi`
   给的真实 id，不要手写 `"0"`。
7. **两个 `changedPercent` 基线不同**：`screenshot()` 的基线在进程内存（首帧为 `null`），`act().frameDiff` 的基线在磁盘
   `_last.png`。混用会得到"什么都没变"的假结论；插件只使用 `screenshot()` 的那一个。
