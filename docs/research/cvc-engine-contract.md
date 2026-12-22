# cvc 桌面控制引擎 —— 对外契约

> 目标读者：要把这套引擎重写成 DSH / Cordis 插件的人。
> 所有字段名、参数名、命令、常量逐字取自源码。凡属推断、未实测、或源码内自相矛盾者，均标「未验证」或「源码不一致」。
> 分析对象：`@nexlvi/dsh-cvc` 1.0.0，上游 `dsh-cvc` 源码检出（本仓库不包含该检出，仅 vendored 其脚本副本）。
> 分析日期：2026-12-12。只读分析，除本文档外未改动任何文件。

---

## 0. 先说结论：这套东西的形状

一句话：**一个零依赖的手写 MCP stdio 服务器（node），把 6 个 PowerShell 脚本当成 7 个工具暴露出去；所有 Win32 逻辑都在 PowerShell 内联 C# 里，node 侧不含任何 Win32 代码。**

```
DSH ──stdio JSON-RPC──► server.mjs ──spawn powershell.exe -File──► scripts\*.ps1
                            │                                          │
                            │                                          ├─ 内联 C#（Add-Type）→ user32/gdi32/oleacc/UIA
                            └─ 读回 PNG → base64 → MCP image block ◄───┘
```

三条必须记住的架构事实：

1. **每工具一进程**。`screenshot` 一次调用 = 一次 `powershell.exe` 冷启动（实测数百毫秒级；`SKILL.md` 说一次完整 act-and-verify 若拆成 4-5 次工具调用要花掉数十秒模型回合，所以才需要 `act` 批处理）。**没有常驻的 PowerShell 侧车**，唯一的常驻进程是 `vcursor.ps1 -Action host`（合成指针宿主）。
2. **服务器是纯包装**。`server.mjs` 里没有一行 Win32 逻辑，它只做：参数序列化 → spawn → 解析末行 JSON → 贴 `coordinate_mapping` → 附图片块。要重写成 Cordis 插件时，**可以整体复用 6 个 .ps1，只重写 node 层**——这是最省力的路线。
3. **`ok:true` 不代表动作生效**。这个词在源码注释里出现三次：`ok` 只表示"输入事件被系统接受"或"消息已入队"，判据永远是**读回来**（帧差分 / 再查一次元素树 / 读控件文本）。重写时不要把 `ok` 当成功信号。

---

## 1. 脚本调用约定

### 1.1 唯一的调用形式

`server.mjs:86-123` 的 `runPs()` 是唯一入口：

```
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <脚本绝对路径> <参数...>
```

spawn 选项（`server.mjs:91`）：

```js
{ windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] }
```

- `windowsHide: true` 是**后面所有编码坑的根源**：隐藏控制台里 `[Console]::OutputEncoding` 不是 UTF-8，见 §5.5。
- `stdin` 是 `ignore`，脚本不能从 stdin 读东西。
- 参数顺序：`-File <script>` 之后才是脚本参数，全部是 PowerShell 命名参数（`-Name value`），**没有位置参数**。

手工调用时也必须带上 `-NoProfile -ExecutionPolicy Bypass`：`SKILL.md:575` 实测本机 ExecutionPolicy 曾拒绝 `& script.ps1`。

### 1.2 参数序列化规则（node 侧，`server.mjs:125-133`）

`jsonArgs(pairs)` 的行为，重写时必须照抄，否则布尔开关全错：

| 输入 | 结果 |
|---|---|
| `undefined` 或 `null` | **跳过**（不传） |
| `false` | **跳过**（不传） |
| `true` | 传 `-Name`（**无值**，即 PowerShell switch） |
| 其它（number/string，含 `0`、`''`） | 传 `-Name` + `String(v)` |

注意 `0` **会**被传过去（`v === undefined || v === null` 才跳过）。所以 `-X 0` 是合法的显式 0。

已知的、**不会**被 MCP 暴露的脚本参数：`input.ps1` 的 `-Migration`…（无）；`inspect.ps1` 的 `-ListWindows` 只在 `list_windows` 内部传；`vcursor.ps1` 全参数都没有 MCP 工具。

### 1.3 stdout 的 JSON 契约（重要，容易移植错）

**每个脚本在 success 路径上只输出一行压缩 JSON**，作为 stdout 最后一行（`ConvertTo-Json -Depth N -Compress`）。

服务器侧的解析（`server.mjs:113-120`）：

```js
let json = null;
for (const line of out.split(/\r?\n/)) {
  const t = line.trim();
  if (t.startsWith('{') && t.endsWith('}')) {
    try { json = JSON.parse(t); } catch {}
  }
}
```

推论，**逐条都会咬人**：

- **只能单行**。`ConvertTo-Json` 不加 `-Compress` 会输出多行，服务器**一条都解析不到**，只能看到 `ERROR: ... produced no JSON`。重写时要么保持 `-Compress`，要么自己写"取最后一个平衡的大括号块"的解析器。
- **`{` 开头、`}` 结尾**。前面有 BOM/日志行不影响（按行扫描），但同一行包了别的东西就废。
- **多行都像 JSON 时，最后一个胜出**。所以脚本绝不能在中途打印调试 JSON 到 stdout——调试必须走 stderr（`Write-Dbg` 就是写 `[Console]::Error`）。
- 字段类型：顶层全是标量或嵌套对象/数组，**没有"字符串化 JSON"**——除了一个例外：`inspect_ps1 -Format compact` 的 `tree` 字段是 **string**（换行连接的文本），不是数组。重写 JSON Schema 时这里必须标成 `type: "string"`。
- PowerShell `ConvertTo-Json` 的已知坑：单元素数组会退化成标量（`allow: "notepad.exe"` 而不是 `["notepad.exe"]`）。`policy.ps1` 的 `allow`/`deny` 有这个问题（未验证具体触发条件，取决于 `@()` 是否被展平）。重写时统一在 node 侧做 `Array.isArray(x) ? x : [x]`。

### 1.4 失败时的 stdout（**两个脚本行为不同，这是最容易错过的细节**）

| 脚本 | `Fail()` 的行为 | 服务器看到什么 |
|---|---|---|
| `capture.ps1:55-63` | stderr 写一行 **+ stdout 写 `{"ok":false,"script":"capture.ps1","error":"..."}`** + `exit 2` | `r.json` **非空**，走正常返回路径，调用方拿到 `{ok:false,...}`；**不会**变成 `ERROR:` 文本 |
| `input.ps1:113-127` | stderr + stdout 写 `{"ok":false,"script":"input.ps1","action":"<Action>","error":"..."}` + `exit 2` | 同上，`r.json` 非空 |
| `inspect.ps1:63-66` | **只写 stderr** + `exit 2` | `r.json === null` → `errorResult('inspect.ps1 produced no JSON (exit 2)', stderr)` |
| `act.ps1:137-140` | **只写 stderr** + `exit 2` | `r.json === null` → `errorResult('act.ps1 produced no JSON (exit 2)', stderr)` |
| `policy.ps1:32-35` | **只写 stderr** + `exit 2` | 同上 |

为什么写成这样（源码注释原文）：`act.ps1` 是**在同进程内**用 `& $script @Params` 调用 `input.ps1`/`capture.ps1` 的，而 `[Console]::Error` 绕过 PowerShell 的 `2>&1` 捕获，所以 stderr-only 的错误信息在 in-process 调用时**会丢**；于是那两个脚本额外往**成功流**打一份机器可读的失败 JSON，`act.ps1` 再从 `$inv.json.error` 取错误文本（`act.ps1:881-887`）。

**移植要点**：如果你把 PS 脚本改成直接被 spawn（而不是互相 in-process 调用），这条约束可以去掉；但只要保留 `act.ps1` 的编排方式，就必须保留 stdout 上的失败 JSON。

### 1.5 exit code 语义

| code | 出处 | 含义 |
|---|---|---|
| `0` | 全部脚本 | 成功。`act.ps1` 还要求每个 step 都 `ok` |
| `2` | 全部脚本的 `Fail()`；`act.ps1` 末尾 `if ($ok) { exit 0 } else { exit 2 }` | 通用失败。对 `act` 而言，"有 step 失败或 `$ok` 计算为 false" 也是 2 |
| `3` | `act.ps1:1012`（failsafe）；`policy.ps1:152`（`-Action assert` 拒绝） | 急停 / 授权拒绝 |
| `4` | `act.ps1:1006` | **人类抢占**（`user_took_over`），且已写入 latch |
| `5` | `act.ps1:1018` | **批次预算耗尽**（`budget_exhausted`） |
| `-1` | `server.mjs:100,108` | **服务器侧合成**：超时（`child.kill()` 后返回）或 spawn 失败。脚本根本没正常结束 |

`act.ps1:52-54` 的注释把这些写成了契约：`Exit 0 when every step succeeded, 2 on error, 3 when the failsafe stopped it, 4 when the human took over (and the session latch is now set), 5 when the batch budget ran out`。

注意：**`exit 3/4/5` 时 `act.ps1` 仍然打印完整 summary JSON**（先 `ConvertTo-Json` 再 `exit`），所以服务器能拿到结构化结果；而 `exit 2` 有两类——`Fail()`（无 JSON）与 `$ok=false`（有 JSON）。重写时不要假设"非 0 就一定没 JSON"。

### 1.6 超时（node 侧硬编码，`server.mjs`）

| 工具 | 超时 |
|---|---|
| `screenshot` | `30000 ms` |
| `list_windows` | `30000 ms` |
| `inspect_ui` | `40000 ms` |
| `focus` | `30000 ms` |
| `cursor` | `20000 ms` |
| `act` | `Math.min(60000 + steps.length * 2000, 180000)` ms（**60s + 每步 2s，上限 180s**） |
| （`policy`，未在工具表里，但实现存在） | `20000 ms` |
| `runPs` 默认值 | `60000 ms` |

超时后：`child.kill()`（Windows 上只杀 powershell 本体，**不杀它 in-process 派生的子进程/孙进程**），返回 `{code:-1, json:null}` → 工具返回 `ERROR: ... produced no JSON (exit -1)`。

**DSH 侧还有一层**：`mcp-server/README.md:100` 要求 profile 里 `toolCallTimeoutMs: 240000`，必须大于 act 最长 180s，否则桥接层先杀。

### 1.7 环境变量总表

| 变量 | 读它的地方 | 语义 |
|---|---|---|
| `DSH_CVC_DISABLED` | `act.ps1:154` | 匹配 `^(1|true|yes|on)$` 时 `Fail 'DSH_CVC_DISABLED is set; refusing to inject any input.'` → **exit 2，无 JSON** |
| `DSH_CVC_REQUIRE_GUARD` | `act.ps1:655` | 同正则；等价于 `-RequireGuard` |
| `DSH_CVC_ALLOW_ALL` | `policy.ps1:90,107` | 跳过 allow 白名单（`ALWAYS_DENY` 仍然生效） |
| `DSH_CVC_DEBUG` | `input.ps1:449` | `=== '1'` 时 `Write-Dbg` 才输出；日志追加到 `$env:TEMP\dsh-cvc-input-debug.log` |
| `DSH_CVC_INSTANCE` | `server.mjs:47` | 覆盖实例 id；默认 `process.ppid`。用于 `runtime/mcp-<id>/` 隔离 |
| `DSH_CVC_VCURSOR_IDLE_MS` | `vcursor.ps1:558` | 合成指针隐藏延迟，默认 `1500`，下限 250 |
| `DSH_CVC_VCURSOR_EXIT_MS` | `vcursor.ps1:560` | 宿主退出延迟，默认 `300000`，下限 2000 |
| `DSH_CVC_VCURSOR_DIAG` | `vcursor.ps1:164` | `=== "1"` 写绘制诊断日志 |
| `DSH_CVC_VCURSOR_TEST` | `vcursor.ps1:222` | `=== "1"` 时 sprite 画成实心洋红块（验证分层窗口通路） |
| `DSH_CVC_VCURSOR_LOG` | `vcursor.ps1:553` | 覆盖日志路径，默认 `%TEMP%\dsh-cvc-vcursor.log` |

**注意 DSH 的 MCP 客户端会清洗子进程环境**（丢掉 `DSH_*` 与含 KEY/PASSWORD/SECRET/TOKEN 的名字），这是 `mcp-server/README.md:40` 不用 MCP SDK 的原因之一。所以**不要把上面这些开关当成"用户设了就会生效"**——它们只在用户直接跑脚本时可靠；通过 MCP 传递时，`DSH_CVC_*` 可能已被抹掉。重写成 Cordis 插件（进程内）后这个限制消失，但也就没有这层隔离了。

### 1.8 六个脚本的完整参数表 + 输出结构

所有脚本共同点：

- `[CmdletBinding()]` + `param(...)`，全部命名参数。
- `$ErrorActionPreference = 'Stop'`；`Set-StrictMode -Version 2.0`（**StrictMode 2.0 下访问不存在的属性会抛错**，所以源码里到处是 `$x.PSObject.Properties['k']` 探测）。
- 输出编码守卫，必须在任何输出之前：
  ```powershell
  [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
  $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
  ```
- 内联 C# 用 `if (-not ('DshCvcXxx' -as [type])) { Add-Type ... }` 的模式编译一次（同进程内复用）。**每个脚本一个独立类型名**：`DshCvcNative`(capture)、`DshCvcInspect`(inspect)、`DshCvcInput`(input)、`DshCvcAct`(act)、`DshCvcUserActivity`(act)、`DshCvcMsaa`(input)、`DshCvcVcursor`(vcursor)。

---

#### 1.8.1 `scripts/capture.ps1`（381 行）

```powershell
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File capture.ps1 `
  -Mode full|window|rect `      # 默认 full
  -Title "*Notepad*" `          # window 模式：大小写不敏感的子串或通配
  -Handle 123456 `              # window 模式：精确 HWND，十进制或 0x 前缀
  -ClientArea `                 # 开关：只抓客户区，并禁用 PrintWindow 回退
  -X 0 -Y 0 -Width 0 -Height 0 `# rect 模式（虚拟桌面坐标，可为负）
  -Out "C:\...\latest.png" `    # **Mandatory**，父目录自动创建
  -Scale 1.0                    # double，1.0=原生像素
```

必填：只有 `-Out`。`-Mode` 有 `ValidateSet('full','window','rect')`。

输出（`capture.ps1:336-380`），全部顶层键：

| 字段 | 类型 | 说明 |
|---|---|---|
| `ok` | bool | 恒 `true`（失败走 `Fail`） |
| `capture_id` | string | **12 位小写 hex**，`[guid]::NewGuid().ToString('N').Substring(0,12)`；每次截图都铸新的 |
| `file` | string | PNG 绝对路径。**MCP 用它做 image block** |
| `mode` | string | 回显 |
| `captured_rect` | object `{left,top,width,height}` | **真实屏幕像素**，虚拟桌面坐标（左/上可为负） |
| `output_size` | object `{width,height}` | 缩放后的图片像素尺寸 |
| `coordinate_mapping` | object `{scale_x,scale_y,formula}` | 脚本自己给的一份；`formula = 'screen = captured_rect.left/top + image_px * scale'`。**注意：MCP 层会用同名键覆盖它**（见 §2.5） |
| `scale` | number | 回显 `-Scale` |
| `dpi_awareness` | string | `per-monitor-v2` / `system` / `unknown` |
| `pixel_source` | string | `screen` 或 `printwindow` |
| `window_title` | string | 目标标题；full/rect 模式下可能是空串 |
| `window_handle` | number \| **null** | `[int64]$targetHandle` 或 `$null` |
| `bytes` | number | PNG 字节数 |
| `cursor` | object `{x,y}` | 截图**结束时**的物理光标位置 |
| `window_occluded` | bool | 仅 window 模式 |
| `window_cloaked` | bool | 仅 window 模式；`GetCloaked` > 0 |
| `occluded_by` | string | 仅遮挡时 |
| `occluded_by_handle` | number \| null | 仅遮挡时 |
| `capture_warning` | string | 三种文案：PrintWindow 回退 / `-ClientArea` 禁用回退 / cloaked |
| `next_step` | string | 给模型的一句提示 |

光照事实：**`window_handle` / `occluded_by_handle` 是数字（int64），不是字符串**。但 `inspect_ui`/`act` 的 `-Handle`/`hwnd` 入参是**字符串**（十进制或 `0x`）。重写时这层类型不一致必须显式处理。

遮挡判定（`capture.ps1:232-258`）：取窗口 `bounds` 中心点 → `WindowFromPoint` → 沿 `GetAncestor(GA_PARENT)` 爬到顶层 → 若与目标不同则算遮挡。**偏保守，会误报**（细长弹层压边也算），源码注释明确承认，并说"误报的代价是多走一次 PrintWindow，漏报的代价是喂假画面"。

`pixel_source` 决策（`capture.ps1:273-289`）：

```
source = 'screen'
if (mode==window && !ClientArea && occluded && !cloaked) {
    printed = PrintWindow(hwnd, hdc, 0x00000002 /* PW_RENDERFULLCONTENT */)
    if (printed) source = 'printwindow'
}
```

- `PW_RENDERFULLCONTENT (0x2)` 是 Chrome 这类 DirectComposition 表面必需的。
- `-ClientArea` **禁用**回退（因为它走 `GetClientRect`+`ClientToScreen`，PrintWindow 拷的是整窗）。
- 生成 PNG 用 `System.Drawing.Bitmap(Format24bppRgb)` + `HighQualityBicubic`。
- 副作用：每次截图会写 `runtime\_last-observation.json`（见 §3.6 溯源）。

---

#### 1.8.2 `scripts/inspect.ps1`（443 行）

```powershell
... -File inspect.ps1 `
  -Mode tree|point `           # 默认 tree
  -Title "*微信*" -Handle 0x1234 `
  -Depth 6 `                   # 默认 6
  -Max 120 `                   # 默认 120
  -ActionableOnly `            # 开关
  -ListWindows `               # 开关：只列窗口（配合 -Mode tree）
  -Format json|compact `       # 默认 json
  -WithPatterns `              # 开关
  -X 100 -Y 200                # point 模式
```

三种输出形态：

**(a) `-ListWindows`**（`inspect.ps1:274-290`）

```jsonc
{ "ok": true, "mode": "list-windows", "count": 12,
  "windows": [ { "handle": ..., "class": "...", "title": "...", "pid": ... }, ... ] }
```

**MCP 的 `list_windows` 会把它裁剪成只剩 `handle/class/title/pid`**（`server.mjs:398-400`），丢掉 rect。

**(b) `-Mode point`**（`inspect.ps1:292-314`）

```jsonc
{ "ok": true, "mode": "point",
  "query": { "x": 100, "y": 200 },
  "window": { "handle": ..., "root_handle": ..., "title": "...", "class": "..." },
  "element": { /* Describe-Element 同下 */ },
  "dpi_awareness": "per-monitor-v2" }
```

`element` 来自 `AutomationElement.FromHandle(WindowFromPoint(x,y))`——**注意它取的是 point 命中的那个 HWND 的元素**，不是深层子元素。

**(c) `-Mode tree`**（`inspect.ps1:397-442`）

```jsonc
{ "ok": true, "mode": "tree",
  "window": { "handle": 123456, "title": "...", "class": "...", "rect": {"left","top","width","height"} | null },
  "captured_at": "2026-12-12T...+08:00",
  "depth_limit": 6,
  "element_count": 42,
  "truncated": false,
  "actionable_only": false,
  "dpi_awareness": "per-monitor-v2",
  "elements": [ /* 或 */ ],
  "tree": "...",                 // 仅 -Format compact，**string**
  "next_step": "...",
  "snapshot": "C:\\...\\runtime\\trees\\123456.json" }
```

`elements` 里每个元素（`inspect.ps1:228-250`，**字段全条件输出**，缺一个就不出现）：

| 字段 | 类型 | 说明 |
|---|---|---|
| `id` | string | **路径 id**：`"0"`、`"2.1"`、`"2.1.3"`。根为 `""`，所以子元素 id 形如 `0.1` |
| `control_type` | string | 去掉了 `ControlType.` 前缀，如 `Button`、`Document`、`Pane` |
| `name` | string | 可访问名 |
| `automation_id` | string | |
| `class` | string | 原生窗口类名（若有） |
| `enabled` | bool | |
| `offscreen` | bool | |
| `patterns` | string[] | 仅 `-WithPatterns` |
| `background_ok` | string | 仅 `-WithPatterns`：`uia-pattern` / `uia-only` / `window-messages` |
| `rect` | object `{left,top,right,bottom,width,height}` | 仅当 rect 可用 |
| `click_point` | object `{x,y}` | **屏幕坐标**，rect 中心取整。这是"不需要换算"的那个值 |
| `depth` | number | 遍历层级 |

rect 有效性过滤（`inspect.ps1:211-222`）：丢弃空矩形、NaN、`width/height <= 0`、以及 `x/y` 落在 `(-20000, 40000)` 之外的**哨兵值**。Chromium/Electron 常见的 `-31220` 就是被这一条挡掉的——所以"元素在树里但没 `click_point`"是有意义信号：**该应用没开辅助功能，别在 UIA 上耗**。

`ACTIONABLE` 白名单（`inspect.ps1:268-272`）：
`Button, Edit, ComboBox, CheckBox, RadioButton, Hyperlink, MenuItem, TabItem, ListItem, TreeItem, SplitButton, Slider, Spinner, ScrollBar, DataItem, HeaderItem, Calendar, Thumb, Text`。
`isActionable = (control_type ∈ 白名单) || (有 name && 有 rect)`。

compact 格式（`inspect.ps1:255-266`）：

```
#0.3 Button "Save" @1002,504 60x24 enabled patterns=invoke
```

格式严格是 `#<id> <Type> "<name>" @<x>,<y> <w>x<h>[ disabled][ offscreen][ patterns=a,b]`。

**快照缓存**：每次 tree 都写 `runtime\trees\<hwnd>.json`（`{hwnd,title,class,captured_at,depth,elements}`）。`input.ps1` 用它做 id 重解析的兜底（列表滚动/重排后仍能落到大致位置），并**优先校验 name**。重写时这个 cache 是"元素索引"能力的关键，不是可选优化。

---

#### 1.8.3 `scripts/input.ps1`（1502 行，最大）

```powershell
... -File input.ps1 `
  -Action <必填> `              # click|move|drag|text|key|scroll|activate|cursor|setvalue|gettext|focus
  -X 0 -Y 0 -X2 0 -Y2 0 `       # 虚拟桌面坐标
  -ElementId "2.1" `            # inspect 的路径 id
  -ElementName "保存" `          # 按名寻址（先精确后子串），例如 "按钮:确定"
  -Value "文本" `                # setvalue
  -Button left|right|middle `   # 默认 left
  -Count 1 `                    # 1..3，否则 Fail
  -Text "..." `
  -Method unicode|paste|auto `  # 默认 auto（>100 字符或 -Method paste 时走剪贴板）
  -Key "ENTER" -Modifiers "CTRL,SHIFT" `
  -Amount 3 `                   # scroll，正=上；一档=120；内部 clamp 到 |60|
  -Title "*Notepad*" -Handle "0x1234" `  # activate
  -FocusChild `                 # activate：把键盘焦点落到第一个输入控件
  -Mode auto|uia|post|physical `# 默认 auto
  -Hwnd "123456" `              # 非物理路径的显式目标窗口
  -AllowPhysical `              # 允许 auto 在两条后台路都失败后回落到 SendInput
  -NoVirtualCursor `            # 不画合成指针
  -SettleMs 120 `               # 动作后等待，默认 120
  -CaptureId "a1b2c3d4e5f6" `
  -ObservationFile "C:\...\_last-observation.json"
```

`-Action` 有 `ValidateSet`，**`cursor` 在里面**。

统一输出骨架（`input.ps1:1093-1094, 1485-1492`）：

```jsonc
{ "ok": true, "action": "<Action>",
  "coordinate_provenance": { /* 仅传了 -CaptureId 且校验通过 */ },
  ... 各 action 专有字段 ...,
  "cursor_after": { "x": .., "y": .. },     // 恒有
  "dpi_awareness": "per-monitor-v2",        // 恒有
  "next_step": "..." }                       // 恒有
```

`injection` 的**取值全集**（这是"走了哪条注入路"的权威枚举，逐字）：

| 值 | 来源 |
|---|---|
| `uia-invoke` | UIA `InvokePattern`（`LookupById(10000)`） |
| `uia-toggle` | `TogglePattern`（10015） |
| `uia-select` | `SelectionItemPattern`（10010） |
| `uia-expand` | `ExpandCollapsePattern`（10005），且当前不是 `Expanded` |
| `uia-legacy-default` | `LegacyIAccessiblePattern.DoDefaultAction()`（10018） |
| `msaa-default-action` 或 `msaa-default-action [动作名]` | `IAccessible.accDoDefaultAction` |
| `uia-value-set` / `uia-rangevalue-set` / `msaa-put-value` / `wm-settext` / `keyboard-type` | `setvalue` 的阶梯 |
| `post-bm-click` | `WM_LBUTTON`… 实际发 `WM_COMMAND?` 见下：`SendMessageW(hwnd, 0x00F5, 0, 0)` = **`BM_CLICK`** |
| `post-mouse-messages` | `PostMessage` 序列 |
| `virtual-pointer` | `move` 的后台路径（只动合成指针） |
| `physical-sendinput` | 显式 `-Mode physical` |
| `physical-sendinput-fallback` | `-AllowPhysical` 触发的回落 |
| `physical-setcursorpos` | `move` 的物理路径（`SetCursorPos`，不是 SendInput） |

其它按 action 出现的字段：

| action | 专有字段 |
|---|---|
| `move` | `target{x,y}`，`injection`，`pointer_moved`，`virtual_cursor`(bool) |
| `click` | `target{x,y}`，`button`，`count`，`window{class,title,leaf}` 或 `window{leaf,via:'element-native-handle'}`，`element`（当走 UIA 时，形如 `"Button:保存"`），`injection`，`pointer_moved`，`virtual_cursor`，`warning`（`uia-invoke` + `count>1`），`verify_with`（当 `post-*`） |
| `drag` | `button`，`injection`，`pointer_moved`，`virtual_cursor` |
| `scroll` | `target`，`notches`，`direction`(`up`/`down`)，`injection`，`pointer_moved`，`virtual_cursor` |
| `text` | `method`(`unicode`/`paste`)，`length`，`clipboard_verified`(bool)，`clipboard_tries`(int)，`clipboard_restored`(bool) |
| `key` | `key`，`modifiers`，`modifier_count` |
| `activate` | `foreground_method`(`plain-setforegroundwindow`/`minimize-restore`/`attach-thread-input`/`failed`)，`is_foreground`(bool)，`focused_child{handle,class}|null`，`handle`(number)，`title`，`rect{left,top,right,bottom}` |
| `cursor` | `cursor{x,y}`（读的是动作**之前**的位置，即 `$before`） |
| `setvalue` | `element{id,name,control_type}`，`injection`，`value`，`pointer_moved`，`warning`（`keyboard-type` 时） |
| `gettext` | `element{...}`，`text`(string)，`via`(`uia-text-pattern`/`uia-value-pattern`/`msaa-accvalue`/`uia-name`)，`length`，`pointer_moved` |
| `focus` | `element{...}`，`focused`(bool)，`pointer_moved`，`warning`（`HasKeyboardFocus` 仍 false 时） |

`pointer_moved` 语义：**物理光标有没有被本脚本移动**。`false` = 用户的鼠标全程没被碰。这是与用户契约的核心字段。

---

#### 1.8.4 `scripts/act.ps1`（1027 行）

全参数表：

```powershell
... -File act.ps1 `
  -Json '[{"action":"click","x":1,"y":2}]' `   # 内联；中文必须走文件
  -InFile "steps.json" `                        # UTF-8 文件（MCP 用这条）
  -Capture none|before|after|both `             # 默认 after
  -OutDir "C:\...\runtime" `                    # 默认 <scriptDir>\..\runtime
  -OutName "latest.png" `                       # 默认 latest.png
  -NoDiff `                                     # 开关
  -StopOnError `                                # 开关：首个失败即停
  -NoFailsafe `                                 # 开关
  -AutoActivate `                               # 开关
  -NoUserActivityWatch `                        # 开关
  -UserActivityUnits 500 `                      # 默认 500
  -SessionKey "default" `                       # 默认 default
  -InterruptDir "C:\...\runtime\interrupts" `   # 默认 <OutDir>\interrupts
  -ClearInterrupt ` -IgnoreInterrupt `          # 开关
  -RequireGuard ` -AllowUnguarded `             # 开关
  -SimulateStop "physical_escape" `             # 自测钩子
  -BudgetMs 0                                   # 默认 0=不限
```

`-Json` 与 `-InFile` 二者其一。`-OutDir` 会被 `[System.IO.Path]::GetFullPath` 规范化并建目录。

输出（`act.ps1:950-1027`）：

```jsonc
{ "ok": false,                       // bool；见下方公式
  "steps_run": 3, "steps_failed": 1,
  "failsafe_triggered": false,
  "elapsed_ms": 4210,
  "results": [ { /* 每 step 一条，见 §3.7 */ } ],
  "guard": { "state": "armed", "mouse_hook": true, "keyboard_hook": true,
             "threshold_units": 500, "stop_keys": ["Escape"], "note": "..." },
  "budget_ms": 8000,                 // 仅 BudgetMs>0
  "budget_exhausted": true,          // 仅命中
  "interrupt_cleared": "physical_escape",  // 仅 -ClearInterrupt 且确实清了
  "step_error": "...",               // 仅 catch 到异常
  "before_frame": "C:\\...\\_before.png", // 仅 Capture=before|both
  "file": "C:\\...\\latest.png",     // 有帧时才有；**MCP 用它做 image block**
  "frame": { "captured_rect": {...}, "output_size": {...},
             "pixel_source": "screen", "bytes": 250000,
             "cursor": {x,y}, "capture_id": "...", "coordinate_mapping": {...} },
  "frame_diff": { "changed_percent": 3.32, "mean_delta": 1.84, "max_delta": 96,
                  "changed_bbox": {"x","y","width","height"} | null,
                  "verdict": "screen changed; the changed_bbox is where to look next" },
  "user_took_over": true,            // 仅抢占
  "interrupt": { "reason": "physical_click", "latched": true,
                 "session": "default", "file": "C:\\...\\interrupts\\default.json" },
  "next_step": "..." }
```

**提前返回形态（latch 已置位时，`act.ps1:211-231`）**——这时**根本不进 step 循环**：

```jsonc
{ "ok": false, "interrupted": true,
  "steps_run": 0, "steps_failed": 0,
  "session": "default",
  "results": [],
  "interrupt": { "reason": "...", "at": "<ISO8601>", "file": "C:\\...\\<key>.json", "cleared": false },
  "next_step": "a previous batch was stopped by the human and the latch is still set, so NOTHING was injected. ..." }
```

→ **`exit 4`**。注意这个形态**没有** `guard` / `file` / `frame` / `frame_diff` / `elapsed_ms`，与正常批次 summary 不是同一套键。`-IgnoreInterrupt` 会跳过这一段。

`ok` 的公式（`act.ps1:948`，只对走完 step 循环的批次成立）：

```powershell
$ok = ($failed -eq 0) -and ($null -eq $stepError) -and (-not $userTookOver)
      -and (-not $failsafeHit) -and (-not $budgetHit)
```

`steps_failed` 只数"运行了且 `ok:false`"的步骤（`act.ps1:942-944`）；被 skip 的步骤计入 `steps_run` 之外，但会把 `ok` 压成 false（注释明说：被停掉的批次不算成功）。

`frame_diff` 的算法（`act.ps1:364-428`）——重写时直接照抄即可，很快：

1. 两张图各**缩到 32×32**（`HighQualityBicubic`，`Format24bppRgb`）。
2. 逐 cell 算 `d = (|ΔR|+|ΔG|+|ΔB|)/3`（整数除）。
3. `d > 24` 记一个"变化 cell"，并扩展 bbox。
4. `changed_percent = round(100 * changedCells / 1024, 2)`；`mean_delta = round(sum/1024, 2)`；`max_delta = max(d)`。
5. bbox 用 `A.w/g`、`A.h/g` 映射回**原图像素**。
6. `changed_percent < 0.05` 时追加 `verdict = 'screen did not visibly change - the action probably missed, or the target was already in this state'`（`act.ps1:986-990`）。

差分的前提是**有上一帧**：`Capture != none` 时，先把现有 `latest.png` 复制成 `_last.png`，再抓新帧；`_last.png` 不存在则 `frame_diff` 整个字段缺失。

---

#### 1.8.5 `scripts/policy.ps1`（155 行）

```powershell
... -File policy.ps1 -Action status|allow|deny|revoke|assert|reset `  # 默认 status
  -App notepad.exe `        # allow/deny/revoke 需要
  -ProcessId 1234           # assert 需要
```

> **源码不一致**：文件头注释写 `policy.ps1 -Action assert -Pid 1234`，但真实参数名是 `-ProcessId`（`policy.ps1:24`）。`-Pid` 不是 `-ProcessId` 的前缀，PowerShell 会绑定失败。以 `-ProcessId` 为准。

输出：

| Action | 输出 |
|---|---|
| `status` | `{ok:true, policy_path, allow:[...], deny:[...（含 ALWAYS_DENY）], allow_all:bool, updated_at}` |
| `allow` | `{ok:true, action:'allow', app, allow:[...]}` |
| `deny` | `{ok:true, action:'deny', app, deny:[...]}` |
| `revoke` | `{ok:true, action:'revoke', app, allow:[...]}` |
| `reset` | `{ok:true, action:'reset', policy_path}`（删掉 policy.json） |
| `assert` | `{allowed:bool, reason, app}`；`allowed` 时 exit 0，否则 **exit 3** |

判定顺序（`policy.ps1:80-97`，逐条硬编码）：

1. 空 app → `{allowed:false, reason:'unknown-process'}`
2. `app ∈ ALWAYS_DENY` → `always-deny`（**永久禁止，不可授权**）
3. `app ∈ policy.deny` → `deny-list`
4. `DSH_CVC_ALLOW_ALL` 匹配 → `allow-all-env`（allowed）
5. `app ∈ policy.allow` → `granted`
6. 否则 `not-granted`

`ALWAYS_DENY` 全集（`policy.ps1:42-47`）：

```
dsh.exe, deepseek-harness.exe, electron.exe,
1password.exe, keepass.exe, keepassxc.exe, bitwarden.exe, lastpass.exe,
lockapp.exe, logonui.exe, winlogon.exe, consent.exe,
credentialuibroker.exe, useraccountcontrolsettings.exe
```

`Normalize-App`：trim → 小写 → 无 `.exe` 后缀则补上。策略文件 `~/.dsh-cvc/policy.json`，键 `{allow:[], deny:[], updated_at}`，`updated_at` 用 `(Get-Date).ToString('o')`。

`input.ps1` 在每个元素/坐标寻址动作前调 `Assert-TargetAllowed $t.hwnd`（`input.ps1:1122,1257,1271,1285`），失败文案：

```
refusing to control this app (not authorised): <verdict>  |  grant it with:
scripts/policy.ps1 -Action allow -App <exe>, or set DSH_CVC_ALLOW_ALL=1
```

---

#### 1.8.6 `scripts/vcursor.ps1`（730 行）

```powershell
... -File vcursor.ps1 `
  -Action start|move|press|release|hide|show|status|stop|host `  # 默认 status
  -X 700 -Y 500 `   # start/move
  -Ms 140            # move：客户端额外等待，默认 140
```

`-Action host` 是内部常驻进程入口，**永不输出 JSON**，直接 `exit [DshCvcVcursor]::Run($pipeName,$X,$Y)`。

`-Action` 的 `ValidateSet` **不包含**管道协议里的 `jump` / `pill` / `pillhide` / `quit`——那四个只能在命名管道上说（见 §4.5）。这是"`-Action` 层"与"管道层"两套命令面的差别，容易看漏。

各 Action 输出：

| Action | 输出 |
|---|---|
| `start` | `{ok:true, action:'start', host:{pid,pipe,x,y,started}, note:'synthetic pointer only - the physical cursor is untouched'}` |
| `move` | `{ok:bool, action:'move', reply:"ok move 700 500", x, y, physical_cursor_moved:false}` |
| `press`/`release`/`hide`/`show` | `{ok:bool, action, reply}` |
| `status` | `{ok:true, running:bool, host:{...}, reply:"ok status <x> <y> <0|1>"}`；未运行则 `{ok:true, running:false, note:'virtual cursor host is not running'}` |
| `stop` | `{ok:true, action:'stop', was_running:bool, reply}` |

状态文件 `runtime\vmouse\state.json`（`{pid,pipe,x,y,started}`），日志 `runtime\vmouse\host.log`。

---

## 2. `server.mjs` 的 MCP 工具面

### 2.1 工具数量：**7 个，不是 6 个**

`server.mjs:496-504` 的 `HANDLERS` 有 7 项，`TOOLS` 数组（`server.mjs:223-374`）也是 7 项：

`screenshot` / `list_windows` / `inspect_ui` / `focus` / `act` / `cursor` / **`policy`**

`README.md:88` 与 `mcp-server/README.md:6-12` 都只写"6 工具"——**`policy` 是没写进 README 的第 7 个**。任务描述里的"6 个工具"沿用了 README 的口径；重写时 `policy` 必须一起实现，否则按应用授权整条链断掉（`input.ps1` 会拒绝一切未授权 app）。

### 2.2 协议层（手写，无 SDK）

- 传输：stdio，**按 `\n` 分帧的 JSON-RPC 2.0**。`\r` 被剥掉（`server.mjs:587`）。空行跳过。解析失败的行**直接丢弃并记 stderr**，不报错。
- 支持的协议版本：`['2025-06-18','2025-03-26','2024-11-05']`，默认（也是回退）`2025-06-18`。客户端要什么就给什么（若在表内），否则给最新。
- `initialize` 返回：`{protocolVersion, capabilities:{tools:{listChanged:false}}, serverInfo:{name:'dsh-cvc',version:'1.0.0'}, instructions:<长文本>}`。
- `ping` → `{}`。
- `tools/list` → 一次全量，**无 cursor**（`server.mjs:551-555`）。客户端带 cursor 再问也只拿到同一个全量页。
- `tools/call`：未知工具 → `-32602 'unknown tool: X'`；handler 抛异常 → `-32603`。
- 未知方法 → `-32601`（注释强调：**必须回复，否则客户端永久等待**）。
- 通知（无 `id`）一律不回；只对 `notifications/initialized` 记日志。
- **stdout 只跑协议**，所有诊断 `log()` → stderr，前缀 `[dsh-cvc] `。
- 处理是**串行**的（`handle(msg)` 在 `data` 回调里直接 await，未做队列化——注释说"Serialize handling so tool results cannot interleave on stdout"，实际靠单线程事件循环 + 每个 handler 内部 await）。

### 2.3 返回块的两条形态

`contentResult(payload, pngPath, raw)`（`server.mjs:152-162`）：

- `raw === true`：`content = [textBlock(JSON.stringify(payload))]`——**没有图片**。
- `raw !== true`：`content = [imageBlock, textBlock]`——**图片在前，文本在后**。若 PNG 不存在/为空，退化成只有文本。
- `imageBlock`：`{type:'image', data:<base64>, mimeType:'image/png'}`。
- 文本块内容：`typeof payload === 'string' ? payload : JSON.stringify(payload)`——**不带缩进**（只有 `textBlock(obj)` 被直接调用时才 `JSON.stringify(obj,null,2)`，而 `contentResult` 传的是已 stringify 的字符串）。

错误块 `errorResult(msg, detail)`（`server.mjs:164-166`）：

```js
{ content: [ textBlock('ERROR: ' + msg + (detail ? '\n\n' + String(detail).slice(0,4000) : '')) ], isError: true }
```

`detail` 被截断到 **4000 字符**。

### 2.4 逐个工具

#### `screenshot`

```jsonc
// inputSchema
{ mode: "full"|"window"|"rect" = "full",
  title: string,          // window 模式：通配或子串
  handle: string,         // window 模式：十进制或 0x
  clientArea: boolean,
  x: integer, y: integer, width: integer, height: integer,
  scale: number,          // 0.1..1.0，默认 1.0（描述里写，代码不校验）
  raw: boolean }
```

→ `capture.ps1`，参数映射（`server.mjs:383-388`）：

```
-Mode <mode> [-Title ..] [-Handle ..] [-X ..] [-Y ..] [-Width ..] [-Height ..]
[-Scale ..] [-ClientArea] -Out <RUNTIME>/mcp-latest.png
```

`-Out` 固定为 `runtime/mcp-<INSTANCE_ID>/mcp-latest.png`。

返回：`capture.ps1` 的 JSON **原地** + 服务器追加的 `coordinate_mapping`（覆盖脚本自带的那份）；若脚本给了 `capture_warning`，额外复制一份到 `WARNING` 键（`server.mjs:391`）。图片来自 `r.json.file`。

失败：`r.json` 为空 → `ERROR: capture.ps1 produced no JSON (exit N)`。**但注意 capture.ps1 的 `Fail` 会往 stdout 打 `{ok:false,...}`**，所以大多数失败会以"正常返回 + ok:false"的形态到达。

#### `list_windows`

`inputSchema: {type:'object', properties:{}}`（无参数）。

→ `inspect.ps1 -Mode tree -ListWindows`，超时 30s。

返回**总是 raw**（无图片），且**重组过**：

```jsonc
{ "ok": true, "count": 12,
  "windows": [ {"handle":..., "class":"...", "title":"...", "pid":...}, ... ] }
```

rect 被丢弃。`handle` 类型取决于 `ConvertTo-Json` 对 `[int64]` 的序列化（数字；未验证是否在某些 PowerShell 版本退化成字符串）。

#### `inspect_ui`

```jsonc
{ mode: "tree"|"point" = "tree",
  title: string, handle: string,
  format: "json"|"compact" = "json",
  withPatterns: boolean,
  depth: integer = 6,
  max: integer = 120,
  actionableOnly: boolean,
  x: integer, y: integer }        // point 模式
```

→ `inspect.ps1`，超时 40s。返回**脚本原样 JSON，永远 raw（无图片）**。

`inspect_ui` 没有 `raw` 参数——它不能返回图片，这是设计如此（元素树是文本）。

#### `focus`

```jsonc
{ title: string, handle: string, focusChild: boolean }
```

前置校验：`if (!a.title && !a.handle) return errorResult('focus needs title or handle')`。

→ `input.ps1 -Action activate [-Title ..] [-Handle ..] [-FocusChild] -SettleMs 250`，超时 30s。

**双重前台验证**（这是本工具存在的全部理由）：

1. `input.ps1` 内部先 `ForceForeground` 再 `IsForeground` 复核，抢不到就自己 `Fail`（exit 2，带上 stdout 失败 JSON）。
2. `server.mjs:424-426` 再查一次：`if (r.json.is_foreground !== true) return errorResult('target is NOT foreground; SendInput would be discarded', r.json)`。

返回：`input.ps1` 的 activate 结果，raw。

#### `act`

```jsonc
{ steps: string,            // **JSON 字符串**，不是数组！required
  autoActivate: boolean,
  capture: "none"|"before"|"after"|"both" = "after",
  diff: boolean = true,
  raw: boolean,
  sessionKey: string = "default",
  clearInterrupt: boolean,
  ignoreInterrupt: boolean,
  requireGuard: boolean,
  allowUnguarded: boolean,
  budgetMs: number }        // 0 = 不限；>0 才传 -BudgetMs
```

校验（`server.mjs:436-443`，**在 spawn 之前**）：

1. `JSON.parse(steps)` 失败 → `ERROR: steps is not valid JSON: ...`
2. 非数组或空数组 → `ERROR: steps must be a non-empty JSON array`
3. 逐个：非对象或无 `action` → `ERROR: step N has no "action"`；`action` 不在 `ACTIONS` → `ERROR: step N has unknown action "X"`

`ACTIONS` 全集（`server.mjs:220-221`）：
`move, click, drag, scroll, text, key, activate, run, sleep, capture, setvalue, gettext, focus`

然后**把步骤写成 UTF-8 文件**（`runtime/mcp-<id>/mcp-steps.json`）再传 `-InFile`——因为非 ASCII 走命令行会变乱码（§5.5）：

```js
writeFileSync(stepFile, '[' + parsed.map(s => JSON.stringify(s)).join(',') + ']', 'utf8');
```

参数（`server.mjs:454-464`）：

```
-InFile <stepFile> -OutDir <RUNTIME> -Capture <capture> -SessionKey <key>
-InterruptDir <ROOT>/runtime/interrupts
[-AutoActivate] [-NoDiff] [-ClearInterrupt] [-IgnoreInterrupt]
[-RequireGuard] [-AllowUnguarded] [-BudgetMs <n>]
```

注意 `-InterruptDir` 指向 **`ROOT/runtime/interrupts`（跨实例共享）**，而 `-OutDir` 是**实例私有**的。源码注释说明了理由：latch 必须比服务器进程活得久。

超时：`min(60000 + steps.length*2000, 180000)`。

返回：`act.ps1` JSON（原地）+ `coordinate_mapping` + 三种 `HINT` 之一（`server.mjs:469-477`，优先级从高到低）：

| 条件 | `HINT` 内容要点 | 对应 `act.ps1` 的场景 |
|---|---|---|
| `interrupted === true` | latch 已置位、**什么都没注入**；只在用户同意后带 `clearInterrupt:true` 重试 | **latch 拒绝**（`act.ps1:211-229`，exit 4） |
| `budget_exhausted === true` | 预算用尽，剩余步骤没跑，别假设它们发生了 | 预算耗尽（exit 5） |
| `steps_failed > 0 || ok !== true` | 有步骤失败或 failsafe/guard 停了批次，先读 `results[]` | 抢占 / 急停 / 步骤失败（`user_took_over`、`failsafe_triggered`、exit 2/3/4） |

图片来自 `r.json.file`（即 `latest.png`）。

**两种"停"必须区分开**（重写时最容易混）：

- **latch 拒绝**：`interrupted:true` + `results:[]`，**一步都没跑**，因为上一次的 stop 还没被清。
- **本批次被别人抢占**：`user_took_over:true` + `interrupt{reason,latched,session,file}`（**没有** `interrupted`），`results[]` 里有跑过的步骤和 `skipped` 标记。

两者都 `exit 4`，但 HINT 落在不同分支。`server.mjs:469-472` 读的 `r.json.interrupted` / `r.json.interrupt.reason` / `r.json.session` 在**latch 拒绝**形态下都存在，所以那个分支不是死代码。

#### `cursor`

无参数。→ `input.ps1 -Action cursor`，超时 20s。返回 `{ok, action:'cursor', cursor:{x,y}, cursor_after:{x,y}, dpi_awareness, next_step}`，raw。

因为 `cursor` 分支在动作前读位置、`cursor_after` 在收尾读位置，两者通常相同——这就是"无副作用自检"。

#### `policy`（第 7 个，README 未记载）

```jsonc
{ action: "status"|"allow"|"deny"|"revoke" = "status",
  app: string }             // 非 status 时必填，否则 errorResult('policy X needs app (e.g. notepad.exe)')
```

→ `policy.ps1 -Action <a> [-App <app>]`，超时 20s。返回脚本原样 JSON，raw。

**MCP 没有暴露 `assert` / `reset` 两个 action**（`inputSchema` 的 enum 只有四个），虽然脚本支持。

### 2.5 `coordinate_mapping` 的注入（**每个调用都要理解的一段**）

`withCoordinateMapping(json)`（`server.mjs:180-214`）对 **`screenshot` 与 `act`** 都跑。

取数（两种形状都读，这是修 bug 修出来的）：

```js
const cap = json.captured_rect || (json.frame && json.frame.captured_rect);
const out = json.output_size   || (json.frame && json.frame.output_size);
```

success 时生成（**覆盖** `json.coordinate_mapping`）：

```jsonc
"coordinate_mapping": {
  "note": "Pixels read off the returned IMAGE are preview pixels. Multiply by these factors to get the screen coordinates that act/click expect.",
  "preview_size": { "width": 1568, "height": 504 },
  "screen_size":  { "width": 4480, "height": 1440 },
  "scale_x": 2.8571, "scale_y": 2.8571,
  "formula": "screen_x = preview_x * scale_x ; screen_y = preview_y * scale_y",
  "safer_alternative": "Prefer click_point from inspect_ui: it is already in screen coordinates and needs no conversion."
}
```

- `scale_x = round(cap.width / out.width, 4)`；`scale_y` 同理。
- **`scale_x` 与 `scale_y` 可以不等**（`-Scale 0.5` + 宽高取整时）。不要假设一个倍率。
- 取不到 cap/out 时**不是省略字段**，而是塞一个错误对象（`server.mjs:190-200`）：

```jsonc
"coordinate_mapping": { "error": "could not derive the preview->screen mapping from this result",
  "expected": "captured_rect and output_size, either at the top level or under `frame`",
  "saw": ["ok","steps_run", ...],
  "advice": "Do NOT estimate coordinates from the image. Use inspect_ui click_point, which is already in screen coordinates." }
```

重写要点：**这段映射是给模型算算术用的，不是给人看的**。落地成 Cordis 插件时，建议干脆在工具层把坐标换算做完（接受 preview 坐标，内部乘），彻底消掉这个字段——但要注意那会改变模型的调用语义（现有 prompt/skill 都在教模型自己乘）。

---

## 3. `act` 的 `steps` 动词全集

### 3.1 通用字段（每个 step 都可能带）

由 `act.ps1:731-750` 统一读取，然后 clone 进 `$mouseArgs` 传给 `input.ps1`：

| 字段 | 传给 input.ps1 | 默认 | 作用范围 |
|---|---|---|---|
| `action` | — | （必填） | 全部 |
| `mode` | `-Mode` | `"auto"` | move/click/drag/scroll（以及 text/key 的物理前提） |
| `hwnd` | `-Hwnd` | 无 | 指针类动作：显式目标窗口 |
| `allowPhysical` | `-AllowPhysical` | `false` | 指针类动作 |
| `virtual` | `-NoVirtualCursor`（`false` 时） | `true` | 指针类动作 |
| `settleMs` | `-SettleMs` | `120` | 指针类动作 |
| `captureId` | `-CaptureId` | 无 | move/click/drag/scroll |
| `provenance` | → `captureId='auto'` | `false` | 同上 |

`mode` 除 `physical` 外都走后台注入。**`autoActivate` 只在 `mode === "physical"` 时才实际抢前台**（`act.ps1:712-713`）：

```powershell
if ($AutoActivate -and ($step.action -in @('move','click','drag','scroll','text','key')) -and
    ([string](Prop $step 'mode' 'auto')) -eq 'physical') { ... }
```

抢谁：`step.activate`（标题）→ `step.window`（标题）→ 当前前台窗口的 handle。结果写进 `entry.auto_activate = <foreground_method 或 'failed'>`。

### 3.2 `move` {x, y}

`-Action move -X -Y`（+ 通用字段）。

- 后台：`injection = 'virtual-pointer'`，`pointer_moved = false`，`virtual_cursor = <bool>`。**只移动合成指针，不产生任何输入事件**——所以 move 本身永远不可能"生效"到目标上，它纯粹是视觉反馈。
- `mode:"physical"`：`SetCursorPos`，`injection = 'physical-setcursorpos'`，`pointer_moved = true`。

### 3.3 `click` {x, y, element?, name?, button?, count?}

`-Action click -X -Y [-ElementId ..] [-ElementName ..] [-Button ..] [-Count ..]`。

`count` 限制：`1..3`，否则 `Fail '-Count must be 1..3'`。

**寻址优先级**（`input.ps1:1120`）：`if ($ElementId -or $ElementName)` → 走元素模式；否则走坐标模式。

**坐标模式的注入阶梯**（`input.ps1:1204-1248`，`auto` 模式下逐级尝试）：

1. `mode ∈ {auto,uia}` 且有命中的窗口 → `Invoke-UiaClick`：取该点最深元素 → `Invoke-ElementDefault` 五连（invoke/toggle/select/expand/legacy-default）→ 成功则 `injection = uia-*`。**`button != 'left'` 直接跳过**（UIA pattern 没有右键概念）。
2. `mode ∈ {auto,uia}` 且 `button === 'left'` → `Invoke-MsaaClickAtPoint`（`AccessibleObjectFromPoint` + `accDoDefaultAction`）→ `injection = 'msaa-default-action ...'`。
3. `mode ∈ {auto,post}` 且有窗口 → `Invoke-PostClick` → `post-bm-click` 或 `post-mouse-messages`。
4. 都没有且 `-AllowPhysical` → `physical-sendinput-fallback`。
5. 都没有 → **`Fail`**，文案明确说"UI Automation 找不到可调元素且窗口消息没被接受"，并建议 `-Mode physical` 或 `-Mode post`。

`uia-invoke` + `count > 1` 会追加 `warning = 'UI Automation invoked the element once; click_count>1 only applies to the message path'`。

走 `post-*` 时追加 `verify_with = 'frame_diff.changed_percent or a fresh inspect_ui tree - window messages are only queued, not confirmed'`（PostMessage 是 fire-and-forget）。

**元素模式**（`input.ps1:1120-1183`）：

- 用路径 id（`"2.1"`）**现场重解析**（列表滚动、重排后仍落到正确控件），失败时回退到 `runtime\trees\<hwnd>.json` 快照的 rect/name。
- 消息路径的目标是**元素自己的 native HWND**（`Get-ElementWindowHandle` 向上最多 12 层找 `NativeWindowHandle`），不是 `WindowFromPoint` ——**这就是"被别的窗口盖住也能点"的原理**。
- 元素没有 HWND 时才退回点命中窗口。
- 两条路都失败 → `Fail`：`element 'X' (<type> '<name>') supports no UIA pattern and window messages did not apply.` 并建议 `focus` + `key ENTER`/`key SPACE`。

### 3.4 `setvalue` {element, value, name?}

`element` **必填**（`act.ps1:779`），`hwnd` 可给。

`Set-ElementValue` 阶梯（`input.ps1:786-836`）：

1. `ValuePattern.SetValue`（`LookupById(10002)`）→ `uia-value-set`
2. `RangeValuePattern.SetValue([double])`（10003）→ `uia-rangevalue-set`
3. MSAA `put_accValue` + **读回校验**（`Get-MsaaValue` 等于新值才算）→ `msaa-put-value`（注释：`put_accValue` 会静默 no-op）
4. `SendMessageW(hwnd, 0x000C /*WM_SETTEXT*/, 0, value)` → `wm-settext`（pywinauto win32 后端同款）
5. `SetFocus` + `CTRL+A` + 逐字 `UnicodeChar` → `keyboard-type`（**需要前台**），并追加 `warning = 'fell back to keyboard: the target must be focused for this to land'`

### 3.5 `gettext` {element, name?}

`element` 必填。阶梯（`input.ps1:838-863`）：
`TextPattern.DocumentRange.GetText(-1)`（`uia-text-pattern`）→ `ValuePattern.Current.Value`（`uia-value-pattern`）→ MSAA `accValue`（`msaa-accvalue`）→ `Element.Current.Name`（`uia-name`）。

返回 `text`（string）、`via`、`length`。**`length` 是字符数**；Win11 记事本读回会多一个尾部 `\r`，比较前要 trim。

### 3.6 `focus` {element, name?}

`element` 必填。`element.SetFocus()` + 80ms 后读 `Current.HasKeyboardFocus`；仍是 false 则 `warning`（`input.ps1:1282-1295`）。
**与 MCP 的 `focus` 工具不同**：那个是"窗口级抢前台"，这个是"控件级聚焦"。两者都需要，且顺序是窗口级 → 控件级。

### 3.7 `drag` {x, y, x2, y2, element?, name?, button?}

- 后台：`Invoke-PostDrag`（消息序列），`pointer_moved = false`，会显示合成指针并按下的视觉状态。
- `physical`：`SetCursorPos` + `Mouse down` + **12 段线性插值移动**（`input.ps1:1307-1314`，每段 20ms）+"单次跳变会被很多应用当成点击"的注释）+ up。
- 后台路径要求该点有窗口，否则 `Fail "no window at ($X,$Y)"`。

### 3.8 `scroll` {x, y, amount}

`amount` 默认 **3**（`act.ps1:775`），正=上，负=下。`input.ps1`：`-Amount` 为 0 直接 `Fail`；档数 `= |amount|`，clamp 到 `60`。
- 物理：`MOUSEEVENTF_WHEEL`，每档 30ms。
- 后台：`Invoke-PostScroll` → `WM_MOUSEWHEEL (0x020A)`，**`lParam` 用屏幕坐标**（不是 client），`wParam` 高位放 `±120`，每档 20ms。

### 3.9 `text` {text, method?, wait?}

- `text` 必填非空。
- `method` ∈ `auto|paste|unicode`，默认 `auto`；**`length > 100` 或 `method==='paste'` → 走剪贴板**。
- 剪贴板路径（`input.ps1:1363-1388`）：`Set-ClipboardVerified`（最多 3 次、每次 800ms，**读回校验**）→ 不通过就 `Fail`（"拒绝发送 CTRL+V，那会粘贴剪贴板里真实内容"）→ 发 `CTRL+V` → 还原原剪贴板。`act.ps1` 在 `paste` 前会 `Save-Clipboard`，批次结束 `Restore-Clipboard`。
- `unicode` 路径：逐字符 `SendInput KEYEVENTF_UNICODE`，每字 12ms；`\r` 跳过，`\n` 转 `ENTER`。
- **必须前台**：SendInput 只送前台窗口；后台时静默丢弃而发送方仍 `ok:true`。
- `wait` → `-SettleMs`。

### 3.10 `key` {key, modifiers?, repeat?, wait?}

- `key` 必填，`Resolve-Key` 支持的命名键：`ENTER, TAB, ESC, F1..F12, UP/DOWN/LEFT/RIGHT, PAGEUP/PAGEDOWN, DELETE, HOME, END, WIN, CTRL, SHIFT, ALT, ...`（`SKILL.md:328-331` 举例）。**未验证**完整键表（`Resolve-Key` 是一个大 `switch`，未逐行读）。
- `modifiers` 逗号分隔，按序按下，**逆序释放**。
- `repeat` 默认 1，**1..50**，超过 `Fail`；循环里每次重新 `Invoke-Step`，任一次非 0 就 break；`repeat > 1` 时 `entry.repeat = n`。
- 同样必须前台。

### 3.11 `activate` {title? | handle?}

`-Action activate`。`handle` 支持 `0x` 前缀。`IsIconic` 时先 `SW_RESTORE (9)`。
三种抢前台策略见 §4.8；结果给 `foreground_method` + `is_foreground` + `focused_child`。
`focusChild` 在 `act` 的 step 里**没有对应字段**（`act.ps1:825-830` 只传 title/handle）——要控件级聚焦请用 `{"action":"focus","element":"..."}`。

### 3.12 `run` {command, waitForTitle?, wait?}

- `command` 必填。**不是直接 `Start-Process command`**，而是：
  ```powershell
  $shell = if (Get-Command pwsh ...) { 'pwsh' } else { 'powershell.exe' }
  Start-Process -FilePath $shell -ArgumentList @('-NoProfile','-Command',$cmd) -WindowStyle Hidden
  ```
  （本机只有 PowerShell 5.1，`pwsh` 不存在，硬编码 `pwsh` 会 "cannot find the file specified"。）
- 结果字段：`command`、`shell`。
- 若给 `waitForTitle`：每 200ms 调一次 `inspect.ps1 -Mode tree -ListWindows`，用 `-like` 匹配标题，最长 `wait`（默认 **6000**）ms。字段：`window_appeared`(bool)、`waited_ms`、`window{title,handle}`（命中时）、`warning`（超时）。
- 无 `waitForTitle` 时固定 `Start-Sleep 400`。
- **这是唯一会改变系统状态（拉起进程）的动词**，重写时建议加白名单/确认。

### 3.13 `sleep` {ms}

默认 **200**。`entry.ms_slept = ms`。

### 3.14 `capture` {}

不传参数。抓一帧到 `<OutDir>/stepNN.png`（`step{0:d2}`）。`entry.captured = <file>`；有 `capture_id` 时同时更新批次的 `$currentCaptureId`，于是**后续步骤可以用 `"provenance":true` 指到这一帧**。

### 3.15 `mode: "physical"` 到底差在哪

| | 后台（默认 `auto`） | `physical` |
|---|---|---|
| 物理光标 | **不动** | `SetCursorPos` 移动 |
| 前台 | **不抢** | `autoActivate` 才抢（且只在这个 mode 下才生效） |
| click | UIA → MSAA → PostMessage | `SendInput` LEFTDOWN/LEFTUP |
| move | 只移动合成指针 | `SetCursorPos` |
| drag | `Invoke-PostDrag` 消息序列 | 12 段插值 + up |
| scroll | `WM_MOUSEWHEEL` | `MOUSEEVENTF_WHEEL` |
| 返回 `injection` | `uia-*` / `msaa-*` / `post-*` / `virtual-pointer` | `physical-sendinput` / `physical-setcursorpos` |
| `pointer_moved` | `false` | `true` |
| 用户抢占守卫 | 仍然生效（任何物理输入都是人类） | 仍然生效 |
| 失败行为 | 两条后台路都不通 → **报错** | 无"失败"概念 |
| `-AllowPhysical` | 可回落 | 不适用 |

### 3.16 逐 step 结果字段（`results[]`）

基座（`act.ps1:704`）：`index`、`action`、`ok`（boolean）、`ms`（本步耗时，`act.ps1:899`）。

失败时追加：`error`（string，优先取子脚本 JSON 的 `error` 字段，其次 raw stdout，最后 `"step N script exited X with no diagnostic"`）。

被跳过时是**完全不同的形状**（没有 `ok:true`、没有 `ms`）：

```jsonc
{ "index": 2, "action": "click", "ok": false, "skipped": true, "reason": "user_took_over", "stop_reason": "physical_click" }
{ "index": 2, "action": "click", "ok": false, "skipped": true, "reason": "failsafe_triggered" }
{ "index": 2, "action": "click", "ok": false, "skipped": true, "reason": "budget_exhausted" }
```

成功时**按白名单**从子脚本 JSON 里捞字段（`act.ps1:892-897`）：

```
cursor_after, handle, title, method, length, notches, key,
injection, pointer_moved, virtual_cursor, element,
capture_id, coordinate_provenance, window,
clipboard_verified, clipboard_tries, clipboard_restored
```

+ 动词专有：`auto_activate`、`repeat`、`command`、`shell`、`window_appeared`、`waited_ms`、`warning`、`ms_slept`、`captured`。

**注意白名单意味着信息丢失**：`setvalue` 的 `value`、`gettext` 的 `text`/`via`、`scroll` 的 `direction`、`activate` 的 `is_foreground`/`foreground_method`/`rect`、`focus` 的 `focused`、`click` 的 `button`/`count`/`target`/`verify_with` **都不会出现在 step 结果里**。重写时这是首先要补的（读回文本是验收判据，结果里却没有它是硬伤）。

### 3.17 溯源（provenance）校验规则

三层：

**(1) 记录端** — `capture.ps1:310-334`：每次截图生成 `capture_id`（12 hex），并把一条记录写到**唯一固定路径** `runtime/_last-observation.json`：

```jsonc
{ "capture_id": "a1b2c3d4e5f6", "at": "<ISO8601>", "file": "...",
  "mode": "full",
  "captured_rect": {"left","top","width","height"},
  "output_size": {"width","height"},
  "coordinate_mapping": {"scale_x","scale_y"},
  "window_handle": 123456 | null, "window_title": "..." }
```

写失败被 `catch {}` 吞掉（不阻断截图）。

**(2) 引用端** — `act.ps1:737-750`：

- `"captureId":"<id>"` → 直接当 `-CaptureId` 传下去。
- `"provenance":true`（或 `"captureId":"auto"`）→ 取**本批次已知的最新帧 id**：`-Capture before/both` 抓的 before 帧 → 否则读 `_last-observation.json` → 都没有则 `Fail`：
  ```
  step N asked for provenance but this batch has no capture to cite; add a 'capture' step first
  (or pass -Capture before) or give an explicit captureId
  ```
- `capture` step 成功后会把 `$currentCaptureId` 更新成新帧 id。

**(3) 校验端** — `input.ps1:510-555`，**注入之前**拒绝：

| 条件 | 失败文案要点 |
|---|---|
| 无 observation 文件 | `-CaptureId 'X' was given but there is no capture on record at <path>` |
| 文件里无 `capture_id` | `... has no capture_id (written by an older capture.ps1). Re-capture with the current scripts` |
| `latest !== CaptureId` | `-CaptureId 'X' is not the latest observation (latest is 'Y', taken N ms ago)` |
| 点超出 `captured_rect` | `point (x,y) is OUTSIDE the captured region (left= top= width= height=). This is the image-pixels-vs-screen-pixels mistake: multiply by scale_x=.. / scale_y=.., or re-capture with scale 1.0` |

通过时结果里出现：

```jsonc
"coordinate_provenance": { "capture_id": "...", "captured_rect": {...},
  "observation_at": "...", "output_size": {...}, "scale_x": 2.402, "scale_y": 2.402 }
```

适用哪些动作（`input.ps1:1080-1088`）：`drag`（校验两个点）、`click`/`move`/`scroll`（校验一个点）；**`click` 且给了 `ElementId` 时跳过校验**（元素寻址与像素无关）。`setvalue`/`gettext`/`focus`/`text`/`key` 不校验。

**边界语义是闭区间**：`cx >= left && cx <= left+width`（右/下边界点算**在内**）。重写时注意这与常见半开区间不同。

### 3.18 抢占检测（takeover guard）

实现：`act.ps1:448-588`，内联 C# 类 `DshCvcUserActivity`。

- 起一个**独立线程**装 `SetWindowsHookExW(WH_MOUSE_LL=14)` + `WH_KEYBOARD_LL=13`（`threadId` 保存下来，`Stop()` 用 `PostThreadMessageW(WM_QUIT)` 收尾）。
- 安装超时：`ready.WaitOne(2500)`；返回 `MouseArmed`（鼠标钩子成不成）。
- **只统计真人输入**：鼠标看 `MSLLHOOKSTRUCT.flags & LLMHF_INJECTED (0x1) == 0`；键盘看 `KBDLLHOOKSTRUCT.flags & LLKHF_INJECTED (0x10) == 0`。所以自己注入的事件**永远不会自触发**。
- 触发条件（三个，任一即停）：

| 条件 | `stopReason` |
|---|---|
| 物理 `WM_LBUTTONDOWN(0x0201)` / `WM_RBUTTONDOWN(0x0204)` / `WM_MBUTTONDOWN(0x0207)` | `physical_click` |
| 物理鼠标移动路径长度累计 **≥ `-UserActivityUnits`（默认 500 设备单位）**，用 `hypot` 累加，**超过 500ms 的分段间隔会重置上一段参照点**（`segmentMs = 500`） | `physical_motion` |
| 物理 `Escape` 键的 `WM_KEYDOWN(0x0100)` 或 `WM_SYSKEYDOWN(0x0104)` | `physical_escape` |

- **首个原因胜出**（`MarkStop` 只在 `stopReason == null` 时写），所以原因不会被后续事件覆盖。
- 每步开始前查两处：`[DshCvcUserActivity]::StopReason`（`act.ps1:677`）与 `$userTookOver` 标志。命中后**剩余所有步骤**都被标 `skipped / user_took_over`。
- 收尾：`[DshCvcUserActivity]::Stop()` 卸钩子；`if ($userTookOver) { Send-VcursorCmd 'hide' }`（合成指针也一起藏，避免"看起来还在干活"）。

`guard` 三态（`act.ps1:643-661`）：

| `state` | 条件 |
|---|---|
| `off` | `-NoUserActivityWatch` |
| `armed` | `Start()` 返回 true |
| `unavailable` | 钩子装不上 |

`unavailable` 时：
- 默认**继续注入**，但在 `guard.note` 写明"物理抢占未检测"；
- `-RequireGuard` **或** `DSH_CVC_REQUIRE_GUARD=1` 时 → `Fail`（除非同时 `-AllowUnguarded`）：
  ```
  the physical-input guard (WH_MOUSE_LL / WH_KEYBOARD_LL) could not be installed,
  so a human takeover would go undetected. Pass -AllowUnguarded to inject anyway,
  or -NoUserActivityWatch to say you do not want a guard.
  ```

`-SimulateStop "<reason>"` 是唯一的**可测试入口**（真实抢占需要非注入事件，自动化造不出来）：它直接 `MarkStop(reason)`，然后走完 abort + latch 全链。

**注意**：`guard` 在**批处理期间常驻**，但只在 act 进程内。`screenshot`/`inspect_ui`/`cursor`/`focus` 这些单发工具**没有守卫**。

### 3.19 抢占闩锁（interrupt latch）

- 文件：`<-InterruptDir>/<SessionKey 净化>.json`；净化规则 `[^A-Za-z0-9._-]` → `_`，空则 `default`。默认目录 `<OutDir>/interrupts`，MCP 显式传 `ROOT/runtime/interrupts`。
- 内容（`Write-Interrupt`，`act.ps1:184-196`，**5 个键，全集**）：
  ```jsonc
  { "reason": "physical_click", "session": "default",
    "at": "2026-12-12T00:00:00.0000000+08:00", "pid": 12345, "cwd": "C:\\..." }
  ```
- **写入时机**：`$userTookOver` 为真时，在**生成 summary 之前**写（`act.ps1:993-996`），保证下一次 act 不可能静默继续。
- 读取：每次 act 启动时读。**损坏的 latch 也当"停"**（`reason = 'unreadable-latch'`，`act.ps1:178-181`）。
- 存在时的默认行为：**拒绝注入任何输入**，返回 §1.8.4 的"提前返回形态"（`ok:false` + `interrupted:true` + `results:[]` + `session` + `interrupt{reason,at,file,cleared:false}`），**`exit 4`**。
- `-ClearInterrupt`：先读出来存进 `$clearedInterrupt`，删 latch，然后正常跑；被清掉的原因回填 `summary.interrupt_cleared = "<reason>"`。
- `-IgnoreInterrupt`：**不删** latch，照样跑。
- **急停（failsafe）不写 latch**——只有 `user_took_over` 写。

### 3.20 `budgetMs`

- `0` = 不限；`>0` 时每一步开始前检查 `$sw.ElapsedMilliseconds >= $BudgetMs`。
- 命中后：当前步及之后全部标 `skipped / budget_exhausted`，`budget_exhausted = true`，`next_step` 给钱话，**`exit 5`**。
- `budget_ms` 字段只在 `-BudgetMs > 0` 时出现。
- MCP 侧只在 `typeof a.budgetMs === 'number' && a.budgetMs > 0` 时才传 `-BudgetMs`（`Math.round`）。

### 3.21 急停（failsafe）

`act.ps1:307-312`：

```powershell
function Test-Failsafe {
  if ($NoFailsafe) { return $false }
  $c = Get-CursorXY
  return ($c.x -ge -1 -and $c.x -le 7 -and $c.y -ge -1 -and $c.y -le 7)
}
```

即 `x ∈ [-1,7] ∧ y ∈ [-1,7]`（8×8 再多 1 像素容差），**每一步之前**测一次。
命中后：剩余步骤标 `skipped / failsafe_triggered`，`failsafe_triggered = true`，**`exit 3`**，`ok = false`。
**不写 latch**（用户可能只是顺手把鼠标甩到角上）。

---

## 4. 底层实现要点（重写时可直接复用）

### 4.1 后台注入阶梯：怎么选

`input.ps1` 的一级函数是 `Invoke-ElementDefault`（`input.ps1:643-676`），**按固定顺序试，第一个成功就返回方法名**：

```powershell
$AP = [System.Windows.Automation.AutomationPattern]
try { $p = $el.GetCurrentPattern($AP::LookupById(10000)); $p.Invoke();  return 'uia-invoke' }        catch {}
try { $p = $el.GetCurrentPattern($AP::LookupById(10015)); $p.Toggle();  return 'uia-toggle' }        catch {}
try { $p = $el.GetCurrentPattern($AP::LookupById(10010)); $p.Select();  return 'uia-select' }        catch {}
try { $p = $el.GetCurrentPattern($AP::LookupById(10005));
      if ($p.Current.ExpandCollapseState -ne 'Expanded') { $p.Expand(); return 'uia-expand' } }        catch {}
try { $p = $el.GetCurrentPattern($AP::LookupById(10018)); $p.DoDefaultAction(); return 'uia-legacy-default' } catch {}
# 然后 MSAA
```

**Pattern ID 速查（这几个数字是硬编码的，重写时同样可用）**：

| `AutomationPattern.LookupById(n)` | Pattern |
|---|---|
| `10000` | Invoke |
| `10002` | Value |
| `10003` | RangeValue |
| `10005` | ExpandCollapse |
| `10010` | SelectionItem |
| `10014` | Text |
| `10015` | Toggle |
| `10018` | LegacyIAccessible |

元素定位（`Get-DeepestElementAt`，`input.ps1:620-633`）：从窗口根元素开始，最多下沉 **24 层**，每层用 `FindAll(TreeScope::Children)` 找**rect 包含该点**的第一个子元素，直到没有更深的。**没有 rect 或 rect 退化的子元素被跳过**（这就是"UIA 覆盖差的 app 点不到"的机制）。

MSAA 补充（`input.ps1:688-761`）：`AccessibleObjectFromWindow` / `AccessibleObjectFromPoint` → `accDoDefaultAction(childId)` / `put_accValue` / `accValue`。存在的理由（源码注释）：**WinForms 控件的 UIA pattern 数为零，但仍响应 `accDoDefaultAction`**；不做这层就等于"后台点击只对部分 app 有效"。

### 4.2 窗口消息注入的确切内容

`Invoke-PostClick`（`input.ps1:865-895`）：

```powershell
$MK   = right?0x0002 : middle?0x0010 : 0x0001
$DOWN = right?0x0204 : middle?0x0207 : 0x0201   # WM_RBUTTONDOWN / WM_MBUTTONDOWN / WM_LBUTTONDOWN
$UP   = right?0x0205 : middle?0x0208 : 0x0202   # ...UP
$DBL  = left?0x0203 : 0                              # WM_LBUTTONDBLCLK

# 快路：真 Win32 按钮
if (left && count==1 && ClassOf(hwnd) == 'Button') {
    SendMessageW(hwnd, 0x00F5, 0, 0)      # BM_CLICK
    return 'post-bm-click'
}

# 一般路
ScreenToClient(hwnd, ref pt)              # 屏幕坐标 -> 客户区坐标
lp = LoHi(pt.X, pt.Y)                     # MAKELPARAM(x, y)
PostMessageW(hwnd, 0x0200, 0, lp)         # WM_MOUSEMOVE
for i in 0..count-1:
    if (i>0 && $DBL) PostMessageW(hwnd, $DBL, $MK, lp)   # WM_LBUTTONDBLCLK
    PostMessageW(hwnd, $DOWN, $MK, lp)
    Sleep 25ms
    PostMessageW(hwnd, $UP, 0, lp)
    if (i<count-1) Sleep 60ms
return 'post-mouse-messages'
```

`Invoke-PostScroll`（`input.ps1:897-905`）：

```powershell
$delta = notches > 0 ? 120 : -120
$wp = ($delta & 0xFFFF) << 16          # wParam 高位是 wheel delta（有符号）
$lp = LoHi(x, y)                        # **屏幕坐标**，不做 ScreenToClient
for i in |notches|: PostMessageW(hwnd, 0x020A /*WM_MOUSEWHEEL*/, $wp, $lp); Sleep 20ms
```

**关键差异**：`WM_MOUSEWHEEL` 的 `lParam` 是**屏幕坐标**，`WM_LBUTTONDOWN` 的 `lParam` 是**客户区坐标**。搞混会滚错地方。

已知覆盖度（`README.md:106-112`，实测结论）：

| 目标 | PostMessage | UIA pattern | 结论 |
|---|---|---|---|
| 原生 Win32 按钮 | ✅（`BM_CLICK`） | ✅ | 最省事 |
| Chromium / Electron | ❌ 不认 | ✅（若开了辅助功能） | `background_ok: "uia-only"` |
| WPF / Tk / WinUI3 | ❌ 鼠标消息被丢 | ✅ | WinUI3 只有 UIA pattern 能后台 |
| WinForms | 部分 | ❌ 零 pattern | 必须靠 MSAA `accDoDefaultAction` |

### 4.3 合成光标 vcursor：一个独立 topmost 分层窗口

这是"画橙色光晕叠加层"要抄的部分。全在 `vcursor.ps1` 的内联 C# 类 `DshCvcVcursor` 里。

**进程模型**：常驻的独立 `powershell.exe -Action host`，被 `input.ps1` 的 `Ensure-Vcursor` 懒启动（`input.ps1:469-482`：先试管道 `status`，失败则 `Start-Process -WindowStyle Hidden -File vcursor.ps1 -Action start -X x -Y y`，然后 25×120ms 轮询管道）。单实例靠 `new Mutex(true, "Local\\dsh-cvc-vcursor-host", out createdNew)`（`vcursor.ps1:542`）。

**必须的第一步：per-monitor DPI 感知，且在建窗口之前**（`vcursor.ps1:546-551`）：

```csharp
if (!SetProcessDpiAwarenessContext(new IntPtr(-4)))   // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
    SetProcessDpiAwareness(2);                        // PROCESS_PER_MONITOR_DPI_AWARE
// 再退：SetProcessDPIAware()
```

源码注释里有实测故障：**DPI-unaware 宿主请求 (297,297)，精灵出现在 (371,371)**——每个坐标被 125% 缩放乘了一遍，40×40 画布被拉成 50×50。画叠加层时这一条是头号坑。

**注册窗口类**（`vcursor.ps1:567-578`）：

```csharp
WNDCLASSEX wc = new WNDCLASSEX();
wc.cbSize = Marshal.SizeOf(typeof(WNDCLASSEX));
procRef = Proc;                 // **必须把 delegate root 住**，否则 GC 回收后窗口消息进来就崩
wc.lpfnWndProc = procRef;
wc.hInstance = GetModuleHandleW(null);
wc.lpszClassName = "DshCvcVirtualCursor";
RegisterClassExW(ref wc);
```

**建窗口**（`vcursor.ps1:580-584`）：

```csharp
hwnd = CreateWindowExW(
    WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
    "DshCvcVirtualCursor", "dsh-cvc virtual cursor", WS_POPUP,
    curX - HOT_X, curY - HOT_Y, W, H,          // W=H=40, HOT_X=HOT_Y=3
    IntPtr.Zero, IntPtr.Zero, hInst, IntPtr.Zero);
```

常量值（`vcursor.ps1:145-150`）：

| 常量 | 值 | 作用（**这就是"光晕叠加层"要的属性组合**） |
|---|---|---|
| `WS_EX_LAYERED` | `0x80000` | 必须，否则 `UpdateLayeredWindow` 无效 |
| `WS_EX_TRANSPARENT` | `0x20` | **点击穿透**——叠加层不吃鼠标事件 |
| `WS_EX_TOOLWINDOW` | `0x80` | 不出现在 Alt-Tab / 任务栏 |
| `WS_EX_NOACTIVATE` | `0x08000000` | 点它不抢焦点 |
| `WS_EX_TOPMOST` | `0x8` | 置顶 |
| `WS_POPUP` | `0x80000000` | 无边框 |

**绘制（核心技巧）**——`Paint()`（`vcursor.ps1:338-401`）：

1. 用 `System.Drawing` 画到 `new Bitmap(W, H, PixelFormat.Format32bppPArgb)`。
   **`Format32bppPArgb` = 预乘 alpha**，与 `AC_SRC_ALPHA` 的要求匹配。
2. `bmp.LockBits(..., ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb)`。
3. **自己建 32bpp top-down DIB**，逐行 `RtlMoveMemory` 拷贝：
   ```csharp
   BITMAPINFO bi; bi.bmiHeader.biWidth = W; bi.bmiHeader.biHeight = -H;  // 负 = top-down
   bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32; bi.bmiHeader.biCompression = 0;
   dib = CreateDIBSection(screenDc, ref bi, 0, out bits, IntPtr.Zero, 0);
   for (y in 0..H) RtlMoveMemory(bits + y*W*4, bd.Scan0 + y*bd.Stride, W*4);
   SelectObject(memDc, dib);
   ```
   **不要用 `Bitmap.GetHbitmap()`** —— 源码注释实测："某些 GDI+ 路径会丢 alpha，于是 `UpdateLayeredWindow` 完全成功但什么都没画出来"。这是最贵的坑之一。
4. `UpdateLayeredWindow`：
   ```csharp
   BLENDFUNCTION blend = { BlendOp = AC_SRC_OVER(0), BlendFlags = 0,
                           SourceConstantAlpha = 255, AlphaFormat = AC_SRC_ALPHA(1) };
   UpdateLayeredWindow(hwnd, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA /*2*/);
   ```
   `dst` 是**屏幕坐标**的左上角 = `(curX - HOT_X, curY - HOT_Y)`；`HOT_X/Y` 是箭头尖端在画布里的位置。
5. **画完立刻重新抬顶**（`Raise()`，`vcursor.ps1:327-336`）：
   ```csharp
   SetWindowPos(hwnd, (IntPtr)(-1) /*HWND_TOPMOST*/, 0,0,0,0,
                SWP_NOMOVE|SWP_NOSIZE|SWP_NOACTIVATE|SWP_SHOWWINDOW);
   ```
   注释实测：**topmost 是一个"带"，不是保证**——任何后创建的 topmost 窗口都会盖住你。空闲时每 60 个 tick（15ms×60≈0.9s）无条件再抬一次。

**动画**：`SetTimer(hwnd, 1, 15, IntPtr.Zero)`，`WM_TIMER` 里：

```csharp
curX += (int)Math.Round((dstX - curX) * 0.35);   // 指数缓动
if (Math.Abs(dstX - curX) <= 1) curX = dstX;     // 近了就吸附，避免无限爬
if (vis) Paint();
```

**空闲策略**（`vcursor.ps1:411-430`）：距最后一条命令 > `IdleHideMs`(1500) → `ShowWindow(hwnd, 0 /*SW_HIDE*/)` + `HidePill()`；> `IdleExitMs`(300000) → `PostQuitMessage(0)`。任何 mutating 命令 `Wake()` 回来（`ShowWindow(hwnd, 8 /*SW_SHOWNA*/)` + `Paint()`）。`status` **不**算活动（否则轮询会让它永生）。

**控制面**：命名管道 `dsh-cvc-vcursor`，`NamedPipeServerStream(pipeName, InOut, 1, Byte, None)`，行协议，一行命令一行回复。命令全集（`vcursor.ps1:493-534`）：

| 命令 | 回复 | 语义 |
|---|---|---|
| `move x y` | `ok move x y` | 设目标点（缓动动画） |
| `jump x y` | `ok jump x y` | **瞬移**（`curX=curY=目标`，立即 `Paint`） |
| `press` / `release` | `ok press` / `ok release` | 视觉按下态（精灵缩小 12%），**不产生点击** |
| `hide` / `show` | `ok hide` / `ok show` | 隐藏/显示 |
| `pill <text>` | `ok pill` | 画状态药丸 |
| `pillhide` | `ok pillhide` | 藏药丸 |
| `status` | `ok status <x> <y> <0\|1>` | 位置 + 可见性；**不计活动** |
| `quit` | `ok quit` | 退出 |
| 其它 | `err unknown <cmd>` | |

注意 `input.ps1` 用 `jump`（`Move-VirtualPointer`，`input.ps1:484-492`），`act.ps1` 用 `pill` / `pillhide`。

**精灵本体**（`MakeSprite`，`vcursor.ps1:169-231`），40×40 画布，绘制顺序：

1. 透明底 `g.Clear(Color.Transparent)`，`SmoothingMode.AntiAlias`。
2. 箭头多边形（7 点）：`(3,3) (3,24) (9,18) (13,30) (17,28) (13,17) (21,17)`；按下态整体以 (3,3) 为锚缩到 **0.88**。
3. 投影：同样多边形**整体偏移 +2px**，`SolidBrush(Color.FromArgb(70,0,0,0))`。
4. 白色填充 + 深色描边：`Color.White` / `Pen(Color.FromArgb(255,20,20,20), 1.6f)`。
5. **"这是合成指针"的蓝环**：`Pen(Color.FromArgb(220,40,160,255), 1.8f)`，`DrawEllipse(ring, 22,22,12,12)`。
6. 中心点：`SolidBrush(Color.FromArgb(235,40,160,255))`，`FillEllipse(dot, 26,26,4,4)`。

> **做橙色光晕的具体做法**：以上 5/6 换成橙色即可（`Color.FromArgb(a, 255, 140, 0)` 一类）。要"光晕"而不是"环"，画**多个同心 ellipse**，半径递增、alpha 递减（例：r=10/14/18，alpha=160/90/40）——源码里没有光晕实现，这是**需要自己加的部分**（未在源码中验证效果）。
> 若要覆盖整个屏幕而不是 40×40 小块：把 `CreateWindowExW` 的尺寸换成整屏（或每个显示器一块），`dst` 用显示器左上角，精灵画在屏幕坐标对应的画布位置上。`WS_EX_TRANSPARENT` 保证它不吃点击；但**每帧重画整屏 DIB 会很贵**，建议只在"高亮区域变化时"重绘，而不是跟 15ms 定时器。

**药丸（pill）**（`PaintPill`，`vcursor.ps1:256-323`）：第二个分层窗口，**同一个窗口类**，220×30，圆角矩形路径（4 段 `AddArc`，半径 8）+ 深色底 `Color.FromArgb(232,24,24,28)` + 蓝边 `Color.FromArgb(210,40,160,255)` 1.4f + `Segoe UI 9pt` 文字 `Color.FromArgb(245,245,250)`，`Trimming = EllipsisCharacter`。位置固定 `(curX+18, curY+10)`。**这是"在叠加层里写文字"的现成模板**。

### 4.4 前台锁定：三种策略 + 独立验证

`input.ps1:1448-1477` → `[DshCvcInput]::ForceForeground($target)`，返回整数：

| 返回值 | `foreground_method` | 做法 |
|---|---|---|
| `1` | `plain-setforegroundwindow` | 直接 `SetForegroundWindow` |
| `2` | `minimize-restore` | 最小化再还原（绕过前台锁的经典手法） |
| `3` | `attach-thread-input` | `AttachThreadInput` 把自己的输入队列挂到前台线程，再 `SetForegroundWindow` |
| 其它 | `failed` | 全失败 |

**然后强制独立验证**：

```powershell
$isFg = [DshCvcInput]::IsForeground($target)   # 内部比 GetForegroundWindow
```

`isFg === false` 时 `Fail`（exit 2 + stdout 失败 JSON）。**返回值不算证据，`GetForegroundWindow` 才算**（`SKILL.md:429` 的原话）。

`FocusChild`（`FocusInputChild`）：在目标窗口里找第一个 `Edit` / `RichEdit*` / `NotepadTextBox` 类控件并 `SetFocus`。**WinUI/WPF 必需**——顶层窗口可以是前台，但文本控件仍无 caret。

### 4.5 剪贴板：验证再粘贴

`Set-ClipboardVerified`（`input.ps1:561-…`）：最多 `Tries=3`，每次 `Clipboard.SetText` 后**读回比较**；不匹配就重试，最终不匹配就 `Fail`。理由（源码注释）：剪贴板是共享单例，另一个进程持有时 `SetText` **静默什么都不做**，盲发 `CTRL+V` 就会粘贴**错误的内容**。

`act.ps1` 侧：`Save-Clipboard` / `Restore-Clipboard`（`act.ps1:317-328`），只在会走 paste 的步骤前保存，批次结束无条件还原（`act.ps1:919`）。

### 4.6 帧差分的实现

见 §1.8.4 末尾。32×32 网格、阈值 24、`changed_percent` 两位小数。**不需要保留两张全图**——`Get-FrameSignature` 只返回 32×32 的原始字节 + stride + 原图 w/h，两张签名就能比。这个设计（`act.ps1:364-383`）值得照抄。

### 4.7 元素快照缓存

`inspect.ps1:427-440` 每次 tree 都写 `runtime\trees\<hwnd 十进制>.json`：

```jsonc
{ "hwnd": 123456, "title": "...", "class": "...", "captured_at": "...",
  "depth": 6, "elements": [ /* 与输出同一批 Desc 对象 */ ] }
```

`input.ps1` 的 `Resolve-ElementTarget` 用它做"id 重解析的兜底"：先按路径 id 在**活树**里找；活树找不到了，拿快照里的 rect/name 兜底（**先校验 name**，避免点了错的控件）。重写时若只保留活树，列表滚动/重排后会大面积失败。

### 4.8 运行时目录布局（实例隔离）

```
<ROOT>/runtime/
  mcp-<INSTANCE_ID>/          # INSTANCE_ID = DSH_CVC_INSTANCE || process.ppid
    mcp-latest.png            # screenshot 的输出
    mcp-steps.json            # act 的步骤文件（UTF-8）
    latest.png                # act 的复验帧
    _last.png                 # 上一帧（差分用）
    _before.png               # -Capture before|both
    step00.png ...            # capture step
  interrupts/<sessionKey>.json # **跨实例共享**的抢占闩锁
  _last-observation.json       # **跨实例共享**的坐标溯源记录
  trees/<hwnd>.json            # 元素快照
  vmouse/state.json, host.log  # vcursor 宿主
```

启动时清理（`server.mjs:611-630`）：扫描 `runtime/mcp-<digits>`，`process.kill(owner, 0)` 存活检测，属主死了就 `rmSync`。**注意 `_last-observation.json` 与 `interrupts/` 是全局单份**——这也是为什么坐标溯源在多实例并发下会互相干扰（未验证实际并发场景）。

---

## 5. 已知限制（只列会影响重写决策的）

### 5.1 前台锁定：这是整套引擎最硬的约束

`SKILL.md:577-579` 把它列为"最关键工程约束"。事实：

- **`SendInput` 只把事件送到前台窗口**，后台窗口的按键**静默丢弃**，而发送方仍返回 `ok:true`。这是设计全部"必须 focus"逻辑的原因。
- 三种抢前台策略（§4.4）全失败是可能的（窗口在别的虚拟桌面、属提权进程、UIPI 隔离）。
- **指针动作完全不需要前台**（后台注入），只有 `text` / `key` 需要。**不要为了点一个按钮去抢前台**——那也是打扰用户。

重写建议：键盘路径要么先验证 `is_foreground`（现有做法），要么换成 `SendMessage(WM_CHAR/WM_KEYDOWN)` 到具体控件（**未在源码中实现**，需自己验证 WinUI/WinForms 的接受度）。

### 5.2 UIA 覆盖度：差别是数量级的

| 应用类型 | 实测 | 策略 |
|---|---|---|
| 原生 Win32（任务栏、资源管理器、对话框） | 极好，能读"音量 耳机…18%"这类细节 | UIA `click_point` |
| Qt（实测微信） | 好，有真实按钮名与坐标 | UIA |
| WinUI（实测 Win11 记事本） | 好；`Document` 元素 + ValuePattern 可读 | UIA 读回，SendInput 注入 |
| Chromium / Electron（实测飞书、Chrome） | **几乎不可用**：只返回无名 `Pane`，rect 是 `-31220` 这类哨兵值 | **退回视觉定位** |

判定法（`SKILL.md:482`）：元素树里 `name`/`automation_id` 大量为空、rect 被过滤，就说明没开辅助功能——**别在 UIA 上耗，直接看图**。

Win11 记事本结构（`SKILL.md:436-452`）：

```
Notepad (顶层)
└── NotepadTextBox
    └── RichEditD2DPT      ← 真正的编辑器
```

`FindWindowEx(...,'Edit',...)` 找不到；`WM_GETTEXT` / `GetWindowTextLength` 返回 0/空；**只有 UIA ValuePattern / TextPattern 可靠**（TextPattern 会多一个尾部 `\r`）。

### 5.3 坐标：图上的像素不是屏幕像素

**这是踩过的真实事故**（`SKILL.md:514-531`）：屏幕 2560×1440，模型看到的图 1066×600（被归一化），据图估的预览 `(735,330)` 实际点到了 `(722,309)` 的**微信窗口**上，差分只报 3.32%。根因是链路上有**两套坐标系**：模型看图的空间 vs `input.ps1` 要的真实屏幕像素。

重写时三条硬规则：

1. **信 `coordinate_mapping`，不要信文档里的倍率**。同一台机器实测 `2.402 → 2.857` 在 26 天内漂过。
2. **`scale_x` 与 `scale_y` 可能不等**，算两个。
3. **优先 `inspect_ui` 的 `click_point`**（已是屏幕坐标，零换算）。

还有一个**独立的、更阴的坑**（`SKILL.md:496-512`）：**`SendInput` 的 `MOUSEEVENTF_ABSOLUTE` 归一化坐标在多屏上就是错的**。实测 4480 宽虚拟桌面里，`0..65535` 归一化按 **2560** 宽换算（`4480 × 0.571 ≈ 2559`），第二块屏**根本够不到**；同进程 `GetSystemMetrics(SM_CXVIRTUALSCREEN)` 正确返回 4480，`SetProcessDpiAwareness(2)` 也成功——所以**不是度量读错，是 SendInput 绝对坐标语义的错配**。修法：`SetCursorPos(x,y)` 收真实像素（0/1000/…/4479 全部精确命中）。`input.ps1` 已改成 `SetCursorPos`，旧的归一化实现留作 `MoveToNormalized`，**不要用**。

### 5.4 单屏 / 双屏 / DPI 会变

`SKILL.md:560-575` 实测同一台机器 26 天内：

| | 2026-09-17 | 2026-10-13 |
|---|---|---|
| 屏幕 | 单屏 2560×1440 | 双屏拼接，虚拟桌面 4480×1440 |
| 显示器 | 1 | `DISPLAY1 2048×1152`(主) + `DISPLAY2 1920×1080` |
| 模型看到的图 | 1066×600 | 1568×504（**与屏幕比例不再一致**） |
| `& script.ps1` | 可运行 | 被 ExecutionPolicy 拒绝 |

推论：
- **坐标一律是虚拟桌面空间，原点可为负**（副屏在主屏左/上时）。
- **屏幕几何必须现测**（`captured_rect` / `output_size` / `[System.Windows.Forms.Screen]::AllScreens`），文档数字只作示例。
- **DPI 感知必须在建任何窗口/读任何坐标之前设置**（vcursor 的实测故障：297→371）。

### 5.5 编码：三个独立的坑

1. **输出编码**（已修，但原理要知道）。`windowsHide` 起的 `powershell.exe`，`[Console]::OutputEncoding` **不是** UTF-8，`ConvertTo-Json` 按 **cp936** 写中文，node 按 UTF-8 解码 → 全乱码（`微信` → `΢��`）。所以**每个脚本在 `Set-StrictMode` 之后、任何输出之前**强制：
   ```powershell
   [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
   $OutputEncoding = [System.Text.UTF8Encoding]::new($false)
   ```
   **新增任何会输出非 ASCII 的脚本都必须带这两行。**

2. **命令行传参**（永久限制）。含中文的参数**在到达脚本前就被破坏**：`"DSH 实时注入测试 OK 12345"` → `"DSH 瀹炴椂娉ㄥ叆娴嬭瘯 OK 12345"`。所以 `server.mjs` 把 steps 写成 **UTF-8 文件**再传 `-InFile`（`act.ps1` 用 `Get-Content -Raw -Encoding UTF8` 读）。**重写时：任何用户可控的字符串都不许走命令行**，要么写文件，要么在脚本内用码点构造（`[char]0x5B9E`）。

3. **PowerShell 5.1 的脚本坑**（写新脚本时会撞）：
   - 哈希表枚举顺序**无保证**，拼命令行参数会让 `-Y` 跑到 `-Action` 前面 → **用 splat（键即参数名）**。
   - `@($json | ConvertFrom-Json)` 会**双重包裹**数组，`$steps[0]` 变成整个数组，属性访问静默取默认值。
   - 参数**不要叫 `$Args`**（撞自动变量，报 `Cannot convert System.Object[] to Hashtable`）。
   - 变量**不要叫 `$input`**。
   - `ArrayList` 当参数传会被展开成数组，用 `List[object]`。
   - `Set-StrictMode` 下 `Where-Object { $_.missing }` 会抛错；有序字典用 `.Contains()` 判键。
   - 内联 C# 里 `out uint x` 内联声明不可用。

### 5.6 ConstrainedLanguage / 只读沙箱：整条链失效

四个脚本全部依赖 `Add-Type` 编译内联 C#。**PowerShell 处于 ConstrainedLanguage 模式时 `Add-Type` 直接失败**（只读沙箱下常见）。

- `Add-Type -ErrorAction Stop` → 抛错 → `$ErrorActionPreference='Stop'` → 脚本死。
- 表现：所有工具都返回错误或空；`mcp__cvc__cursor` 自检失败是最快的判定（`AGENTS.md` 把这个探针列为开场自检）。

重写时的选择：
- **保留 PowerShell**：必须有 `FullLanguage` + 能交互桌面的会话（非 service session）。
- **改成 node 原生**：node 没有 `Add-Type` 的等价物，得走 `koffi` / `ffi-napi` / 自己写 native addon（需要 node-gyp，正是这个项目刻意避开的）。**这是移植时最大的取舍点**：要么继续依赖 PowerShell（那就继续继承"必须 FullLanguage"的限制），要么放弃零原生依赖。

### 5.7 遮挡 / PrintWindow 的可靠性

- `CopyFromScreen` 抓的是**屏幕该坐标处的像素**，不是"窗口内容"。目标被压住时你拿到的是**压在上面那个窗口的画面**，而脚本可能返回 `ok:true`。
- 自动回退 `PrintWindow(PW_RENDERFULLCONTENT)`，但**DirectComposition / GPU 表面可能渲染成空白**（`capture.ps1:365` 的 `capture_warning` 明说）。
- 遮挡检测**偏保守会误报**（方向是刻意的：误报的代价是多走一次 PrintWindow，漏报的代价是喂假画面）。
- `-ClientArea` **禁用** PrintWindow 回退 → 被遮挡时**一定会抓到错的窗口**（这是 `capture_warning` 的第三种文案）。

**规矩**：看到 `capture_warning` 先确认图里真是目标窗口；想彻底避免，先 `activate` 再截。

### 5.8 窗口列表是实时快照

`SKILL.md:484-486`：实测同一个 Chrome 窗口在一次工具调用内就消失了。**每次操作前重新查，不要复用几分钟前的 handle/坐标**。`README.md` 的 `list_windows` 描述也强调这点。

复验时**窗口枚举 > 看图**：判断"某个对话框是否出现"用 `inspect_ps1 -ListWindows` 查 class+title（结构性事实），缩略图上漏看一个小对话框非常容易。

### 5.9 `run` 动词是系统状态变更点

它 `Start-Process` 任意 `command`（通过 pwsh/powershell 的 `-Command`）。**没有任何白名单或路径校验**。重写时必须加：命令白名单、或至少强制"用户确认后执行"。

### 5.10 其它会咬人的小事实

- `screenshot` 的 `scale` 描述写 `0.1..1.0`，但**代码不校验**；传 2.0 会放大输出（未验证是否有别的保护）。
- `inspect_ui` 的 `depth`/`max` 没有上限保护，`max: 100000` 会把整个树灌进上下文。
- `act` 的 `-Count` 上限 3；`key` 的 `repeat` 上限 50；`scroll` 的档数上限 60（静默 clamp）。
- `policy.ps1` 的 `assert` 走 `Get-Process -Id`，进程已退出时 `ProcessName` 取不到 → `''`，`Test-AppAllowed` 返回 `unknown-process`。
- **重启 harness 不能从 harness 内部发起**：`Start-Process` 分离的重启器仍挂在 harness 的作业对象上，`taskkill /T` 会连带杀掉（实测服务中断 42 分钟）。可靠做法是计划任务（`tools/restart-dsh-web.ps1 -Register` / `-RunScheduled`）。
- `server.mjs` 的改动**只在服务器进程重启后生效**（它是被 harness 启动的子进程，不受 profile patch 层热重载影响）。

---

## 6. 移植成 DSH / Cordis 插件的检查表

按优先级排序，前三条决定成败：

1. **决定 PowerShell 去留。** 保留 → 直接复用 6 个 `.ps1`，只重写 node 层（最省力，1-2 天）；去掉 → 需要重新实现 UIA/MSAA/hook/分层窗口，node 侧要原生 FFI（工期以周计，且失去"零 node-gyp"这个卖点）。
2. **把"读回来"做成强制判据。** 现有实现只把 `frame_diff.changed_percent` 交给模型自己看。插件层应该在 `ok:true` 且 `changed_percent < 0.05` 时**自动降级为 `isError` 或加 `suspicious:true`**，否则重写等于复制同一个静默失败。
3. **砍掉 `-Json` 命令行传参路径。** 只保留 `-InFile`（UTF-8 文件）。这是中文乱码的唯一根治办法。
4. 补 §3.16 的白名单缺口：把 `value` / `text` / `via` / `focused` / `is_foreground` / `direction` 也带进 step 结果。
5. 统一"停"的两套形态：`interrupted`（latch 拒绝，`results:[]`）与 `user_took_over`（本批次被抢，`results` 有 skipped）。现有 MCP 层的 HINT 分支只覆盖前者，后者落到通用 HINT——重写时给 `user_took_over` 也写专用 HINT。
6. 把 `policy` 当一等公民（README 漏了它，但整条授权链靠它）。
7. 坐标：在工具层接受 preview 坐标并内部换算，或至少保留 `coordinate_mapping` 的**错误分支**（取不到就报错，不静默省略）。
8. `run` 动词加白名单 + 确认。
9. 合成指针/光晕：直接抄 §4.3 的窗口样式组合 + `CreateDIBSection` + `UpdateLayeredWindow(ULW_ALPHA)` + 每次 `Raise()`。**不要用 `GetHbitmap()`**。DPI 感知放在最前面。
10. 抢占守卫：`WH_MOUSE_LL`/`WH_KEYBOARD_LL` + 检查 `LLMHF_INJECTED(0x1)` / `LLKHF_INJECTED(0x10)`，阈值 500 设备单位 / 500ms 分段，Esc = `physical_escape`，首个原因胜出，`PostThreadMessageW(WM_QUIT)` 收尾。**保留 `-SimulateStop` 式的可测试钩子**（真实抢占自动化造不出来）。

### 附：本文档中标为「未验证」或「源码不一致」的条目

| 条目 | 位置 | 状态 |
|---|---|---|
| `policy.ps1` header 写 `-Pid 1234` | `policy.ps1:18` vs 参数 `-ProcessId`（`:24`） | **源码不一致**（以 `-ProcessId` 为准） |
| README 说"6 工具"，实际 7 个（含 `policy`） | `README.md:88`、`mcp-server/README.md:6-12` vs `server.mjs:223-374` | **文档滞后** |
| `Resolve-Key` 支持的完整键名表 | `input.ps1` 内 `switch`，未逐行读 | 未验证（举例见 `SKILL.md:328-331`） |
| `policy.ps1` 单元素数组是否退化成标量 | `ConvertTo-Json` 行为 | 未验证，建议 node 侧兜底 |
| `list_windows` 的 `handle` 序列化类型 | `[int64]` + `ConvertTo-Json` | 未验证是否在某些版本变字符串 |
| 橙色光晕的视觉效果 | 源码无此实现 | 需自己加（§4.3 已给做法） |

---

## 参考文件与行号索引

| 文件 | 关键行 |
|---|---|
| `mcp-server/server.mjs` | `47-48` 实例目录；`86-133` runPs/jsonArgs；`180-214` coordinate_mapping；`220-374` 工具定义；`380-494` 工具实现；`521-579` JSON-RPC |
| `scripts/capture.ps1` | `55-63` Fail；`232-258` 遮挡；`273-289` pixel_source；`310-334` 观测记录；`336-380` 输出 |
| `scripts/inspect.ps1` | `210-250` 元素 Desc；`255-266` compact；`268-272` ACTIONABLE；`292-314` point；`397-442` tree 输出 + 快照 |
| `scripts/input.ps1` | `484-492` 合成指针；`510-555` 溯源校验；`643-676` UIA 阶梯；`786-836` setvalue 阶梯；`838-863` gettext；`865-895` PostClick；`897-905` PostScroll；`1080-1094` 溯源入口+summary；`1110-1250` click/move；`1282-1295` focus；`1424-1477` activate；`1485-1492` 收尾输出 |
| `scripts/act.ps1` | `137-140` Fail；`154` kill switch；`164-196` latch 读写；`211-231` latch 拒绝的提前返回；`307-312` failsafe；`364-428` 帧差分；`448-588` 抢占守卫；`590-604` vcursor 管道；`639-661` guard 装配；`668-903` step 循环；`950-1027` summary/exit |
| `scripts/policy.ps1` | `42-47` ALWAYS_DENY；`80-97` 判定；`99-155` 各 action |
| `scripts/vcursor.ps1` | `145-150` 窗口常量；`169-231` 精灵；`256-323` 药丸；`327-401` Raise/Paint；`403-449` WM_TIMER；`493-534` 管道命令；`537-610` host 入口 |
