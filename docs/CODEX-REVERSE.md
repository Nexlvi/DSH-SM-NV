# Codex AI 控制电脑行为逆向与融合记录

逆向对象：本机安装的 Codex 桌面版 `26.1215.41732`（`config.toml` 记录）。
时间：2026-12-22。只在本机读取已安装的插件、运行库与进程命令行，不联网、不复制其专有实现代码；下面的融合是**行为与交互契约**的等价重写。

## 1. 实际跑的是什么

进程命令行（`Win32_Process` 实测）：

```
codex.exe ... app-server ... --plugin-mcp-launch-cwd unified-computer-use@openai-bundled cua_repl ... node_repl.exe ...
codex-computer-use-swift.exe --parent-pid 32248
```

- 当前入口是 `%USERPROFILE%\.codex\plugins\cache\openai-bundled\unified-computer-use\26.1215.41732\.mcp.json`：通过 `codex-repl` 暴露一个 `js` 工具，`NODE_REPL_JS_BANNER` 预加载 `@oai/cua/tinyskyAlt`，环境变量 `CUA_REPL_ENABLED_SURFACES=browser,computer`。
- 旧入口 `computer-use@...` 仍在缓存里（`docs/guidance.md`、`docs\api.md`、`docs\confirmations.md`、`skills\computer-use\SKILL.md`），描述的是 `sky` window2 API（`@oai/sky` 0.8.8）；当前统一入口底层仍走同一套 `@oai/sky` 原生管道 + `@oai/cua` 0.2.10 的 tinyskyAlt 封装。
- 原生侧：`@oai/sky/bin/windows/codex-computer-use.exe` 与 `swift/x64/codex-computer-use-swift.exe`（Windows.Graphics.Capture / UIA / SendInput 由原生 helper 实现）。
- `node_repl.exe` 是持久化的 JS 状态机，`globalThis` 跨 cell 保留，这决定了它的"两拍循环"写法。

关键文档位置：

- `...\@oai\cua\docs\tinysky-alt-core-cua-repl-windows.md`（当前 Windows API 与工作流）
- `...\@oai\cua\docs\tinysky-alt-confirmations.md`（确认策略）
- `...\computer-use\26.1215.41732\docs\guidance.md`（Windows 操作细则与恢复）
- `...\@oai\cua\dist\lib\js\oai_js_cua\src\tinysky_alt\bind_windows_app.js`（封装实现）

## 2. 逆向出的核心行为（值得学的部分）

### 2.1 窗口对象绑定，不做全局坐标猜测

- `cua.getApp({ windowId })` 返回绑定到确切窗口的 `App` 对象；所有输入都带 `window: Window`，不是"前台是谁就打给谁"。
- 截图是**那个窗口的截图**（不是整屏），坐标相对该窗口/截图区域。被遮挡窗口通过 Windows.Graphics.Capture 拿帧，所以后台仍能看。
- 多区域（主窗口 + 弹出菜单等）时，每个区域有 `screenshotId`，坐标输入必须带匹配的 `screenshotId`；单区域时沿用该次观察的映射；仅 AX 观察会清掉坐标映射。

**融合进本地：**

- `desktop_read { kind: "state", handle? }` 新增：用 `capture.ps1 -Mode window` 抓指定窗口（默认前台窗口），返回 `observation_id` + 截图 + 可选 AX 树；`include_text:true` 时树、`focused_element`、`selected_text` 一并返回。
- 观察绑定 `handle`，之后的 `target`/`element` 步骤默认打到该窗口（`stepToEngine` 的 `observationHandle`，显式 `step.handle` 优先）。
- `capture.ps1` 的 `window_occluded / capture_warning` 被带进 `Observation`：被遮挡窗口的帧可能来自 `PrintWindow`，此时**拒绝坐标步骤**（`OCCLUDED_WINDOW`），但允许 `target`/`element`（UIA 可穿透遮挡）；不会把覆盖窗口的像素当成目标窗口来点。

### 2.2 观察有代号，旧观察一律作废

Codex 的硬规则（guidance.md / tinysky 文档与 `bind_windows_app.js`）：

- 元素编号只在产生它的那次 AX 观察里有效；截图 id/坐标只在产生它的那次截图观察里有效；
- 观察 → 检查 → 一个动作 → 立刻 `getAXState()` 刷新；动作之后旧编号作废；
- 仅截图观察后想用元素编号，必须重新取完整 AX 树；
- 仅 AX 观察不给坐标输入授权。

**融合进本地：**

- 每次 `desktop_read kind:"state"|"tree"` 或 `desktop` 的末帧都会签发 `observation_id: obs-N`。
- `desktop` 对坐标步骤（click/double_click/right_click/middle_click/move/drag/scroll 且带 x/y）和 `element` 步骤强制要求引用当前 `observation_id`（`requireObservation: true` 默认；可关）。
- 校验全部在注入**之前**完成，拒绝时零输入：
  - 没给或没观察过 → `MISSING_OBSERVATION`
  - 引用了旧 id → `STALE_OBSERVATION`
  - 引用的观察只有 AX 没有帧 → `NO_SCREENSHOT`
  - 观察里没有树 → `NO_TREE`
  - element 不在最新树里 → `STALE_ELEMENT`
  - 被遮挡窗口的坐标步骤 → `OCCLUDED_WINDOW`
- 任何带输入动词的引擎批次执行后，旧 `observation` 立即作废；末帧截图/`return_state` 再签发新的 id。
- 坐标步骤把插件手里的**确切 capture_id** 传进引擎（不再只是 `provenance:true` 布尔），和本机 `input.ps1` 已有的"最新 observation 文件校验"对齐；另保留 `capture_id` 参数，若与当前帧不符在入口拒绝（`STALE_CAPTURE`）。
- `desktop_read kind:"tree"` 是明确的 AX-only 观察：返回的 id 只能用于 element 步骤，坐标会被 `NO_SCREENSHOT` 拒绝。

### 2.3 动作后刷新 + 结果未定（outcome unknown）

Codex guidance 的细胞 2 模板在动作前把 `globalThis.state = null`，动作/刷新抛错时明确说：

> Input or refresh outcome is unknown; reobserve before retrying.

即：动作**可能已经落地**，不能盲目重放。并且它在工具返回里自动附带最新观察，减少往返。

**融合进本地：**

- `desktop` 新增顶层 `return_state: true`：步骤执行完后，对观察窗口/前台窗口一并取最新 AX 树，放进同一个新 `observation_id` 的返回（等于 Codex 的"动作+刷新同 cell"）。`depth`/`max` 可调。
- 引擎返回没有可信 JSON、或失败前已有步骤落地、或进程超时（exitCode -1）时，输出 `OUTCOME_UNKNOWN: ...`，要求先 `desktop_read state` 看实际变化再决定是否重试；政策拒绝/步前校验失败不会被误判为未知。
- `desktop.execute` 的兜底 catch 也按是否含输入动词区分 `OUTCOME_UNKNOWN` 与 "failed before any input"。
- 帧差分仍保留：`changedPercent < 0.05` 继续提示"可能没生效，别接着盲点"。

### 2.4 结构化无障碍上下文

Codex `WindowState.accessibility` 除 `tree` 外还提取 `focused_element / selected_text / selected_elements / document_text`，并且在输入前要求确认焦点正确，尤其是打字前。

**融合进本地：**

- `inspect.ps1` 补丁 #8：树输出新增顶层 `focused_element` 与 `selected_text`。只报告 UIA `FocusedElement` 沿父链归属于目标窗口的情况；密码字段（`IsPassword`）不输出名称/值，只标记 `[password field: value withheld, typing refused]`。
- `formatTree` 把这两项放在树头；`state include_text:true` 与 `return_state:true` 都会带出。
- 未搬运 `selected_elements` 的完整数组与 `document_text`（PowerShell 侧成本/收益不划算，保留 `selected_elements` 若提供则展示）。这是已知差距。

### 2.5 安全护栏（按 Codex Windows 规则裁剪）

Codex 的 Windows 硬拒绝（guidance.md "Non-negotiable Windows Automation Safety"）：

- 不通过 UI 自动化操作终端/命令行/PowerShell/Run 对话框；不自动化密码管理器、安全软件、认证/权限弹窗、DSH/Codex 自身 UI；锁屏立刻停；
- **禁用 Windows/Meta 键及一切含它的组合键**；
- 密码框/凭据要人自己填（computer-use README 的硬保护）；删除/发送/支付/安装/改权限等需动作前确认（confirmations.md 的分类）。

**融合进本地：**

- 新增 `blockSystemKeys: true` 默认：`key` 的键名或 `modifiers` 出现 `WIN/WINDOWS/META/CMD/COMMAND/SUPER/OS/LWIN/RWIN` 时在 JS 预检直接 `BLOCKED_KEY`，不启动引擎；显式设 `blockSystemKeys:false` 可关（用于你自己的开始菜单自动化）。
- `input.ps1` 补丁 #9：`text`（含粘贴路径）注入前检查当前 UIA 焦点 `IsPassword`；为真则 `Fail`，在剪贴板和 SendInput 之前拒绝，交还用户输入。
- 原有的按应用授权（`policy.json`）、DSH/密码管理器/锁屏/UAC 硬拒绝表继续生效。
- 未完整搬运"风险动作确认分类"（删除、提交表单、支付、发消息、安装等需要先问用户）：DSH 插件没有 Codex 那套每个工具确认的 UI 钩子，本版把这条留给模型按工具描述与用户意图判断，不造假的"已确认"状态。这是架构差距，不是已经实现。

## 3. 两个实现的差异（保留本地优势的部分）

| 维度 | Codex `cua_repl` | 融合版 v0.2.0 |
| --- | --- | --- |
| 模型接口 | 持久 JS REPL，代码里调 `cua.getApp(...).click(...)` | DSH 工具 `desktop` / `desktop_read` / `desktop_session`，JSON 参数 |
| 输入默认 | Windows 输入会激活目标窗口；UIA + SendInput | 默认后台注入（UIA/MSAA/窗口消息）；`mode:"physical"` 才动真鼠标 |
| 打字 | 目标窗口自动聚焦 | 仍要求目标在前台（`SendInput` 限制），先 `activate` 或引用绑定窗口 |
| 截图 | Windows.Graphics.Capture，可拿被遮挡窗口真实帧；多区域（菜单等）带 screenshotId | `capture.ps1` 窗口帧：桌面 CopyFromScreen，遮挡时 PrintWindow 回退（GPU 表面可能空白），已对遮挡坐标硬拒绝；多区域拆帧未实现 |
| 观察有效期 | 每窗口/每区域独立 | 每会话一个 `observation_id`，绑定一个窗口或全屏 |
| 无障碍树 | Windows 始终返回完整树（文档说明），其它平台可 diff | `inspect.ps1` 每次 BFS 重新读；未做 AX 文本 diff |
| 等 UI 稳定 | 观察 API 内置自适应等待 | 固定 `settleMs`（默认 600ms）+ 帧差分/可选 `return_state`；未做自适应轮询 |
| 浏览器 | 独立 browser lane（CDP/扩展/后台标签页） | 未搬运；继续用本地现有 browser skill |
| 其它 | 隐藏桌面、OCR、圈画/示范/禁区、宏、Set-of-Marks、多会话租约 | 未搬运；保留本地按应用授权、HUD 光晕（`WDA_EXCLUDEFROMCAPTURE`）、Esc 闩锁、应用笔记、`wait until` |

## 4. 这次改动的文件

| 文件 | 内容 |
| --- | --- |
| `lib/index.js` | `DEFAULTS.requireObservation` / `blockSystemKeys`；`Observation` 状态；`beginObservation` / `validateObservation` / `assertKeyAllowed`；`desktop_read state`；`desktop` 顶层 `observation_id`、`return_state`、`depth/max`；`OUTCOME_UNKNOWN`；`target`/`element` 默认绑定观察窗口；树坐标改为与截图同像素系 |
| `lib/engine.mjs` | `screenshot({ windowHandle })` 走 `capture.ps1 -Mode window`（含 `maxLongEdge` 尺寸换算、窗口元数据/警告透传）；导出 `foreground()` |
| `engine/scripts/inspect.ps1` | 补丁 #8：`focused_element` / `selected_text`，密码字段脱敏 |
| `engine/scripts/input.ps1` | 补丁 #9：`text` 注入前 UIA `IsPassword` 硬拒绝 |
| `test/codex-contract-smoke.mjs` | 22 条纯逻辑 + 12 条实机只读/睡眠测试（34/34） |
| `test/plugin-smoke.mjs` | 更新为校验精确 `captureId` 传递（15/15） |

## 5. 实测记录（2026-12-22）

- `node test/codex-contract-smoke.mjs` → **34/34 passed**（含：缺失/过期 observation_id 在输入前被拒、遮挡窗口坐标被拒而 element 放行、Win 组合键被拒、真实 `desktop_read state` 返回截图+树+焦点、`return_state` 滚动新 observation、AX-only 后坐标被拒）。
- `node test/plugin-smoke.mjs` → **15/15 passed**。
- `node test/target-smoke.mjs` → **6/6 passed + 1 SKIP**（原语义寻址与授权闸门无回归）。
- 实机元素点击探针（记事本，遮挡窗口 state → `click element:"2.0.0.0"` "文件"）→ `uia-invoke` 成功，新 observation `obs-2` 为同一窗口的低清窗口帧；随后 `key ESC`、`look:false` 正确提示旧观察已过期。
- 未实测：密码框 `IsPassword` 真值拒绝的端到端（用真实登录框测试会打扰桌面；逻辑在 `input.ps1:1387`，解析通过）；`focused_element` 仅在记事本/DSH 窗口确认能返回（DSH 上看到 Edit 焦点），`selected_text` 的真值需用户选中文本时才会有输出。
