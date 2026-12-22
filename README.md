# DSH-SM-NV · 电脑控制（Codex 契约融合版）v0.2.0

给 DeepSeek Harness 的 Windows 桌面控制插件（npm 包名 `dsh-sm-nv`，GitHub 仓库 `Nexlvi/DSH-SM-NV`）。把两套桌面控制合到一个插件里：

| 来源 | 带过来的能力 |
| --- | --- |
| **cvc 引擎**（`dsh-cvc` 的 PowerShell 脚本） | 后台注入（指针不动你的鼠标、不抢前台）、UI Automation 元素寻址（`target`/`element`，被别的窗口盖住也能点）、截图溯源（capture_id）、帧差分、抢占闩锁、按应用授权、急停角 |
| **dsh-computer-use**（@copylee，MIT） | 操控期间屏幕边缘的橙色光晕、Esc 暂停、按应用笔记（Word/Excel/Chrome…）、一次动作一张验证截图、语义寻址（说控件名而不是坐标） |

去掉的两边缺点：cvc 没有"看得见的操控状态"和"全局 Esc"；computer-use 会动真鼠标、坐标要自己做 DPI 换算、动作是否生效只能靠眼睛。

v0.2.0 进一步逆向并融合了 Codex 桌面版 `26.1215.41732`（`cua_repl` / `@oai/cua` tinyskyAlt）的交互契约：**窗口绑定的观察、observation_id 防过期、AX-only 不给坐标授权、动作后刷新、`outcome unknown` 不盲重试、密码框不代填、Win 键硬拦**。逆向记录与逐条适配表见 [docs/CODEX-REVERSE.md](docs/CODEX-REVERSE.md)。

## 三个工具

| 工具 | 用途 |
| --- | --- |
| `desktop` | 干活：`steps` 批处理（click / move / drag / scroll / text / key / setvalue / gettext / focus / activate / run / sleep / capture / wait / look），批末返回验证截图 + 帧差分百分比 + 新的 `observation_id`；顶层 `observation_id`、`return_state`、`depth`/`max` |
| `desktop_read` | 观察入口：`state`（指定/前台窗口的截图 + 可选 AX 树/focused_element/selected_text，**Codex 式观察单元**）/ `windows` / `tree`（AX-only）/ `point` / `cursor` |
| `desktop_session` | 会话管家：`status` / `resume`（需 `user_confirmed`） / `stop` / `access`（授权/撤销） / `skill`（应用笔记） |

## Codex 式观察契约（v0.2.0 起默认强制）

```
desktop_read { kind: "state", include_text: true }        # 得到 observation_id: obs-N、截图（窗口像素系）、AX 树
desktop { observation_id: "obs-N", steps: [ ... ] }       # 坐标/element 步骤必须引用它
                                                          # 返回新的 observation_id: obs-N+1（新截图/树）
```

- **坐标步骤**（click/move/drag/scroll 带 x/y）与 **element 步骤**必须在顶层带 `observation_id`，且等于最新一次观察；旧 id 一律拒绝，零输入。`requireObservation:false` 可退回旧的隐式最新行为。
- `observation_id` 由以下之一签发：`desktop_read state`、`desktop_read tree`、任何带末帧截图的 `desktop` 调用。任何带输入动词的批次执行后旧 id 立即作废。
- `desktop_read state` 默认抓**当前前台窗口**；给 `handle` 就抓那个窗口，坐标是该窗口截图/客户区对应的像素，绑定窗口后 `target`/`element` 默认打到该窗口。窗口被遮挡（PrintWindow 回退）时该观察**拒绝坐标步骤**（`OCCLUDED_WINDOW`），但允许 `target`/`element`（UIA 可穿透遮挡）。
- `desktop_read tree` 是 AX-only：它的 id 只能用于 `element` 步骤；用它做坐标会得到 `NO_SCREENSHOT`，要拍新 `state`。
- element 编号只对产生它的那棵最新树有效；不在树里 → `STALE_ELEMENT`，没有树 → `NO_TREE`，没引用或没观察 → `MISSING_OBSERVATION`，引用旧 id → `STALE_OBSERVATION`。
- `return_state:true` = Codex 的"动作+刷新同一格"：批次结束返回同一新观察下的树、焦点、选中文本与新截图。
- 失败且引擎未给出可信结果/已有步骤落地 → 输出 `OUTCOME_UNKNOWN`，要求先 `desktop_read state` 看变化再决定，不盲目重放。
- `blockSystemKeys:true` 默认拒绝 `WIN/META/CMD/SUPER/...` 及其组合键（`BLOCKED_KEY`）；`text` 进入 UIA `IsPassword` 密码框前直接拒绝，让用户本人输入（`input.ps1` 补丁 #9）。
- 帧差分照旧：`changed_percent < 0.05` 等于"屏幕没变，这一步多半打空了"，重新观察再继续。

**坐标**：一律用"你上一次看到的截图"的像素，插件内部按引擎给的 `scale_x/scale_y` 换成屏幕像素。不要自己乘。

**打字/按键**：`SendInput` 只送前台，所以文字/键盘动作仍要求目标在前台，先用 `activate`（或引用绑定窗口的观察）。

## 操控期间

- 屏幕边缘亮起橙色光晕，顶部标签显示 `DSH 正在操控你的电脑`；光晕设了 `WDA_EXCLUDEFROMCAPTURE`，**不会出现在任何截图里**，不会污染帧差分。
- 按 **Esc**（全局低层键盘钩子，吞键）立即暂停：光晕变实心、写入闩锁文件，之后任何 `desktop` 调用都拒绝注入，直到你说"继续"、模型调用 `desktop_session { action: "resume", user_confirmed: true }`。
- 你把鼠标移到虚拟桌面**左上角 8×8 像素**：急停，批次立即中止（`failsafe_triggered`）。
- 你真实点击/移动鼠标或按 Esc，批次中途也会停（`user_took_over`）。

## 授权

输入只送到**已授权**的应用。默认拒绝，`desktop_session { action: "access", app: "notepad.exe", grant: true }` 授权。以下永远不可控（引擎硬编码）：DSH 自己、1Password/KeePass/Bitwarden/LastPass、锁屏与 UAC（`lockapp/logonui/winlogon/consent`）。策略文件 `~/.dsh-cvc/policy.json`，与 cvc 共用。

闸门覆盖**每一种注入动词**（这是对 cvc 的补丁 #5：原来只有元素寻址的 4 个动词受检）：

| 动词 | 判定对象 |
| --- | --- |
| `click`(坐标)/`drag`/`scroll` | 该坐标下的窗口（给了 `handle` 就是那个窗口） |
| `text`/`key` | 前台窗口 —— `SendInput` 只送到前台，判定前台才是对的 |
| `click`(target/element)/`setvalue`/`gettext`/`focus` | 目标控件所在窗口 |
| `activate` | 要被提前的那个窗口 |
| `run` | 只查不启动永不接受的应用（DSH/密码管理器/UAC，外加你 deny 掉的 exe） |

拒绝时返回目标 exe 名与修法。实测两个有用的副作用：**notepad 关掉后前台回落到 DSH 时按的键会被拒**（不会误敲进 DSH 输入框）；未授权的窗口既点不了也打不了字。

## 语义寻址（`target`）与元素寻址（`element`）

`{"action":"click","target":"文件"}` 按控件名点击（名字在注入瞬间实时解析）；`{"action":"click","element":"2.0.0.0"}` 按 `desktop_read tree` 或 `desktop_read state include_text:true` 返回的树路径 id 点击。控件被别的窗口盖住也能点（走该控件自己的 HWND / UIA pattern）。
没给 `handle` 时，目标窗口 = **观察绑定的窗口**，否则是动作执行瞬间的前台窗口（不是批次开始时的），所以 `activate` 同一个批次里紧接着点控件是对的。

## 配置（`cordis.patch.yml` 该插件的 `config`）

| 字段 | 默认 | 说明 |
| --- | --- | --- |
| `overlay` | `true` | 是否画光晕 |
| `overlayLabel` | `DSH 正在操控你的电脑` | 标签文案 |
| `autoShot` | `'low'` | 批末截图细节：`high` / `low` / `off` |
| `maxLongEdge` | `1600` | 返回图片最长边（省 token） |
| `settleMs` | `600` | 截图前的静置时间 |
| `hudIdleMs` | `120000` | 多久没动作就隐藏光晕 |
| `appNotes` | `true` | 真正动过某个应用后，首次附上该应用笔记（每次会话每个应用一次） |
| `blockedApps` | `[]` | 额外永久拒绝的应用，激活时写进策略 |
| `provenance` | `true` | 坐标必须来自最新一帧，过期帧直接拒绝 |
| `requireObservation` | `true` | 坐标/element 步骤必须引用最新 `observation_id`；设 `false` 才退回隐式最新 |
| `blockSystemKeys` | `true` | 拒绝 Windows/Meta 键及含它的组合键；设 `false` 才允许开始菜单类自动化 |

## 验证过什么（实机）

| 项目 | 结果 |
| --- | --- |
| 引擎（`node test/engine-smoke.mjs`） | 30/31 PASS（唯一 FAIL 是测试前提被提前授权破坏，不是缺陷）；`act` 单步固定开销 ≈1.8s，批量越大越划算 |
| 光晕（`powershell -File test/hud-smoke.ps1`） | 19/19 PASS：不抢焦点、点击穿透、`WDA_EXCLUDEFROMCAPTURE` 生效且截图像素差 ≈0、中文标签往返、Esc 写出 5 键闩锁 |
| 插件（`node test/plugin-smoke.mjs`） | 15/15 PASS：三个工具 schema、坐标换算、批量分段、精确 captureId 传递、实机截图/状态 |
| 语义寻址（`node test/target-smoke.mjs`） | 6/6 PASS + 1 有意的 SKIP：自己开记事本 → `activate handle` → 同批 `click target:"文件"` → `uia-invoke` |
| Codex 契约（`node test/codex-contract-smoke.mjs`） | **34/34 PASS**（22 纯逻辑 + 12 实机只读/睡眠）：缺失/过期 observation 前置拒绝、遮挡窗口坐标拒绝但 element 放行、Win 组合键拒绝、真实 state 返回截图+树+焦点、`return_state` 同格刷新、AX-only 后坐标拒绝 |
| 实机元素动作 | 记事本遮挡窗口 `desktop_read state` → `desktop observation_id + click element:"2.0.0.0"`（文件）→ `uia-invoke` 成功；新观察为同窗口低清帧；`key ESC` + `look:false` 正确提示旧观察作废 |
| DSH 内闭环 | `desktop` 里 `run`+`text`+`key`+`text` → 差分 22.75% + 截图附件 + 应用笔记；`desktop_read windows`；`desktop_session status/stop`；光晕 `working ↔ idle` 跟随 |

**没验证的**：真人按 Esc 的端到端（注入事件被守卫按设计过滤，自动化造不出真人按键）；密码框 `IsPassword` 拒绝的真窗口端到端；`selected_text` 非空的实机样本；插件页图标与文案渲染。

## 已知限制（会咬人的）

- **打字/按键只在前台生效**。`SendInput` 只送前台窗口，后台时按键静默丢弃、发送方仍报 ok。先 `activate` 或引用已绑定的观察窗口。
- **UIA 覆盖度差别是数量级的**。Win32/WinForms 很好；Chromium/Electron 常有大量无名 pane，这时只能看图点。
- **窗口截图被遮挡时用 PrintWindow 回退**，DirectComposition/GPU 表面可能空白/陈旧；该观察的坐标输入会被拒绝，改用 `target`/`element` 或先激活再重新观察。
- **每次改流程的模型回合都要读最新描述**：v0.2.0 后坐标/element 不引用 `observation_id` 会被拒；先 `desktop_read {kind:"state", include_text:true}` 再动作。
- **`run` 是唯一会拉起进程的动词**，等于改变系统状态。
- **未搬运的 Codex 能力**：多 region 截图（菜单弹出独立带 screenshotId）、AX 文本 diff、自适应等待、Chromium browser lane、隐藏桌面、OCR、圈画/示范/禁区、宏、风险动作确认分类。详见 `docs/CODEX-REVERSE.md` §3。
- **引擎脚本是 `dsh-cvc` 的 vendored 副本**（`engine/scripts/`），`npm run vendor` 从正本刷新会覆盖补丁 #1–#9；副本补丁记录在 `docs/research/vendored-patches.md`。
- 本机 PowerShell 若被只读沙箱限制（ConstrainedLanguage），`Add-Type` 会失败，整条链不可用：先跑 `desktop_read { kind: "cursor" }` 探活。

## 安装

从 GitHub 源码安装（dsh CLI / Web）：

```sh
dsh plugin --profile <profile> add github:Nexlvi/DSH-SM-NV
```

在 DSH **插件 → 添加插件** 里也可以选择本地项目目录；DSH 插件市场条目为 `Nexlvi/DSH-SM-NV`（上架后在市场内直接搜索安装）。

## 许可

MIT。第三方署名见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)：`engine/skills/*.md` 来自 `@copylee/dsh-computer-use`（MIT）；`engine/scripts/*.ps1` 来自 `dsh-cvc`（MIT）；Codex 部分仅融合可观察行为契约，未复制其专有源码。
