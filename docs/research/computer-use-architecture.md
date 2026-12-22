# `@copylee/dsh-computer-use@0.9.0` 架构逆向（可据此重写/合并）

> 只读分析。目标包为 `@copylee/dsh-computer-use`（安装于 DSH profile 的 `node_modules`）。
> 所有结论都给出源文件位置：`lib/types/*.d.ts`（最好读的接口层）、`lib/index.js`（host 半，10347 行打包产物）、`lib/native-worker.js`（728 行）、`helper/CuHelper.cs`（3580 行）、`lib/client.js`（1609 行）。
> 许可证 MIT（`package.json` `"license": "MIT"`），代码可抄。

---

## 0. 全局拓扑

```
DSH Host (Electron/Node, Windows)
├── lib/index.js            打包后的 cordis 插件：tools / access / sessions / skills / routes / overlay 控制器
│   ├── tools.d.ts          createTools()：10 个 defineTool
│   ├── computer.d.ts       Computer 类：坐标换算 + 动作分发 + 截图预算 + 去重
│   ├── overlay.d.ts        OverlayController：光晕/胶囊/迷你卡片/暂停/恢复前台的**决策层**
│   └── sessions/skills/routes/screenshots/effort/prompt/browser-host
├── lib/native-worker.js    worker_threads 子线程：koffi 直接调 user32/gdi32/gdiplus（进程内路线）
└── helper/
    ├── CuHelper.cs         3580 行 C#：真正的 Win32/UIA/overlay 执行层（JSON-lines over stdio）
    ├── host.ps1            用 powershell.exe 加载汇编（Smart App Control 兜底）
    ├── deepseek-white/black.png   胶囊与卡片图标
    └── skills/*.md         10 个内置应用技能
DSH Web GUI (browser)
└── lib/client.js           settings.section（"电脑控制"页）+ conversation.input.left（composer 胶囊）
```

两条执行路线，`NativeHelper` 按命令白名单分流（`lib/index.js:1986-2001`、`:2029-2035`）：

| 路线 | 谁执行 | 覆盖命令 | 触发条件 |
|---|---|---|---|
| koffi 进程内 | `native-worker.js` 里的 worker 线程 | `displays` `cursor` `foreground` `screenshot` `move` `click` `keys` `drag` `scroll` `type` `windows` `window_at` | `nativeHelper: true`（默认）且满足下面的"无浮层"条件 |
| C# 助手 | `CuHelper.exe` 子进程 | **全部** 40 条命令 | 其余情况 |

分流规则（原文注释在 `lib/index.js:1972-1985`）：

- `ALWAYS = {displays, cursor, foreground}` → 总是走 koffi；
- `NO_CARD = {screenshot}` → 仅当没有"DSH 窗口卡片"时走 koffi（卡片存在时 C# 侧会用放大镜 API 把卡片从截图里抹掉）；
- `NO_OVERLAY = {move, click, keys, drag, scroll, type, windows, window_at}` → 仅当**没有显示 overlay** 时走 koffi（C# 侧要做胶囊躲避、卡片穿透、指令框等待）；
- 其它命令（`ui` `act` `text` `apps` `launch` `paste` `clipboard_*` `window_*` `overlay_*` `pet_*` `tray_restore` `background` `browser_*` `settle`）**只有 C# 实现**。
- worker 启动失败 → `broken = true`，此后全部回落到 C#（`lib/index.js:2046-2050`）。

`NativeHelper.shows/hides`（`lib/index.js:2079-2088`）跟踪 C# 侧的 UI 状态：收到 `overlay_show` 就把 `overlay=true`，收到 `window_card` 就把 hwnd 记进 `cards`；`overlay_hide` 清空。

---

## 1. 工具清单（10 个）

`createTools(host)` 在 `lib/index.js:9359-9902`；`ToolHost` 见 `lib/types/tools.d.ts`。
共同输出 schema（`lib/index.js:9224-9246`）：`{ text: string（必填）, image?: { attachmentId, mediaType, bytes, width, height, name?, originalDimensions? } }`。所有工具都用 `output` 这个 render 函数把图片转成 `{type:'image',attachment}` 内容块。

`inject = ["tools", "attachments"]`（`lib/index.js:9912`）。全部工具**无条件注册**，会话开关靠后面第 5 节的 `tools.restrict` + `tools.guard` 实现。

| # | 名称 | 要点 | timeout / 并发 |
|---|---|---|---|
| 1 | `computer` | 单动作入口，承载全部 17 种 action | 1_800_000 ms（30 min） |
| 2 | `computer_batch` | 1~30 个动作串行，只出一次终图 | 1_800_000 ms |
| 3 | `open_application` | 按名字/exe/URL 打开或前置；含托盘恢复 | 1_800_000 ms |
| 4 | `windows` | list / focus / minimize / maximize / restore / close / **tidy** | 默认 20 s |
| 5 | `ui_elements` | UIA 元素表（带截图坐标中心点）或窗口文本 | 30_000 ms，`isConcurrencySafe: true` |
| 6 | `clipboard` | read / write（不进剪贴板历史，idle 后还原） | 默认 |
| 7 | `switch_display` | 多显示器切换 / 列举 | 默认 |
| 8 | `request_access` | 请求本会话授权，走 DSH 审批弹窗 | 默认 |
| 9 | `app_skill` | 应用操作笔记 list/read/append/write（仅当 `host.skills` 存在） | 默认，`isConcurrencySafe: false` |
| 10 | `list_granted_applications` | 列出本会话已授权应用 | 默认，`isConcurrencySafe: true` |

### 1.1 `computer`（承载 17 个 action）

`description`（原文，`lib/index.js:9364`）：以"像人一样用鼠标键盘操控 Windows 桌面"开头；明确"坐标是最新截图的像素，插件自己处理 DPI 与缩放"；"点击/打字/按键/滚动/wait 会自动回传一张**画面稳定后**的新截图，所以不要紧接着再调 screenshot"；"能用键盘快捷键就用"；"zoom 用全分辨率看小字"。

`parameters` = `actionProperties`（`lib/index.js:9294-9357`）+ `action` 枚举 `ACTIONS`（`lib/index.js:752-770`）：

```
screenshot | left_click | right_click | middle_click | double_click | triple_click |
mouse_move | left_click_drag | left_mouse_down | left_mouse_up | scroll | type |
key | hold_key | wait | zoom | cursor_position
```

完整字段表：

| 字段 | 类型 | 枚举/约束 | 默认 | 说明（原文要点） |
|---|---|---|---|---|
| `action` | string | 上面 17 个 | 必填 | What to do |
| `coordinate` | number[] | `[x, y]`，截图像素 | — | 最新截图的坐标 |
| `start_coordinate` | number[] | 同上 | — | `left_click_drag` 的起点 |
| `text` | string | — | — | `type`: 要输入的文字；`key`/`hold_key`: xdotool 风格按键（`ctrl+s`/`Return`/`alt+Tab`/`ctrl+a Delete`）；点击类：可当作 modifiers |
| `modifiers` | string | — | — | 点击/滚动时按住的修饰键，`"shift"`、`"ctrl+shift"` |
| `scroll_direction` | string | `up` `down` `left` `right` | `down` | — |
| `scroll_amount` | integer | 1..30（代码再夹紧） | 3 | 滚轮齿数 |
| `duration` | number | wait: 0..30 s；hold_key: 0.05..10 s；`until` 模式下是超时（0.2..60，默认 10） | wait 1 / hold_key 0.5 | — |
| `region` | number[] | `[x1,y1,x2,y2]`，截图像素，最小 4×4 | — | `zoom` 区域 |
| `target` | string | 见 1.4 | — | 用**控件名**代替坐标；最多等 3 s；`type` 时先点它 |
| `until` | string | `window:<标题或exe片段>` / `target:<控件名>` / `text:<窗口文本>` | — | `wait` 的观察条件 |
| `gone` | boolean | — | false | `until` 反转为等消失 |
| `force` | boolean | — | false | `screenshot`/`zoom` 强制出图，跳过去重 |
| `detail` | string | `high` `low` | `high` | `low` = 紧凑预算（省 30–40% 字节） |

**执行路径**（`Computer.run`，`lib/index.js:1380-1568`）：

1. `overlay.begin(agent, Computer.statusOf(input))` —— 状态行是中文（`:1172-1193`：`查看屏幕`/`点击 “保存”`/`输入 “… ”`/`等待 另存为 消失`…）。
2. `overlay.yieldToUser(signal, pauseOnUserInput && INPUT.has(action))` —— 被 Esc 暂停或用户正在打字时**阻塞轮询**（200 ms 一次），一旦发生过等待，就返回 `skipped: true` 的"未执行"结果并附一张新截图，要求模型重新规划（`:1386-1393`）。
3. `pauseOnUserInput` 下再做"前台窗口被换掉"检测：`foregroundChanged()` 命中 → 不执行，返回新截图 + 提示（`:1394-1406`）。
4. `KEYBOARD`（type/key/hold_key）前 `refocusFromHost()`：如果焦点跑到 DSH 自己（或 `textinputhost.exe`），把上次工作的窗口拉回前台而不是拒绝（`:1041-1046`、`:1408`）。
5. 按 action 分发到 helper 命令（括号内是 `cmd` 名）：

| action | 走法 |
|---|---|
| `screenshot` | `takeScreenshot({force,detail})` → `screenshot`（带 `compare`/`mark`/`slot:"full"`），相等则返回 "unchanged" |
| `zoom` | `regionToPhysical` → `screenshot`（`slot:"zoom"`, `outWidth/outHeight` 重算） |
| `cursor_position` | `cursor` → `toModel()` |
| `wait` | 有 `until` → `waitUntil()`；否则 `waitForQuiet(seconds*1000)` → `settle`（`quietMs:800`） |
| `mouse_move` | `move {x,y}` |
| 5 种 click | 先 `aim()`（target 优先，其次 coordinate，否则当前光标）；`checkPointer` 授权；`left_click` + 命名 target + 无 modifiers 时先试**语义动作** `act {action:'invoke'|'focus'}`（Edit/editable → focus，否则 invoke），`performed===true` 就直接返回"Focused/Invoked X"；否则 `click {x,y,button,count,modifiers,labelX,labelY}`，返回值里的 `repeat` 用于同点重复点击告警（±24 px / 2 min，`:1015-1029`、`:1483`） |
| `left_click_drag` | `drag {x1,y1,x2,y2,button:'left'}`（端点都过授权检查） |
| `left_mouse_down`/`up` | `button {x?,y?,button:'left',up:bool}`；`down` 还额外检查窗口授权、禁止在受保护的 DSH Web 标签里按住 |
| `scroll` | `scroll {x?,y?,dx,dy,modifiers}`（direction→dx/dy） |
| `type` | 有 target/coordinate 就先点击/聚焦目标（`act:focus` 或 `click`），再 `checkKeyboard`，然后 `enterText()` |
| `key` | `parseKeys(text)` → `keys {combos}` |
| `hold_key` | `keys {combos, holdMs}` |

6. 工具层再补截图：`execute` 里若 `outcome.image` 已有就直接用，否则 `computer.after([input], call)`（只有 `MUTATING` 或 `wait` 才截图，见第 6 节）。

### 1.2 `computer_batch`（批处理）

- `actions`: 必填数组，**≤30**；元素 schema 复用 `actionProperties`，但 `action` 枚举换成 `BATCH_ACTIONS = ACTIONS − {screenshot}`（`lib/index.js:9358`）。
- `zoom` 只能是最后一个；`screenshot` 在批里直接判失败。
- `finish`: `screenshot`（默认）/ `text`（读前台窗口文本，用 `ui_elements` 的 `text` 路线，便宜且精确）/ `none`。
- `detail`: `high` / `low`，只作用于终图。
- 执行要点（`:9421-9476`）：
  - 每个动作之间 `setTimeout(60)`；
  - 单步 `skipped`（用户打字/暂停）或抛错 → **立即中断**，把已完成的行和错误一起返回（"Stopped: #3 left_click failed: …; Completed before it: …"）；
  - `pauseOnUserInput` 时，每步完成后比对 `overlay.userTypedSince(stepStart-1)`，用户中途敲键盘 → 剩余动作不执行；
  - 终图：最后是 `wait` 就不再 settle（`wait` 已经等过），否则 `settle()` 后 `freshShot(detail)`；
  - 描述里明确教模型"批里不要靠坐标点还没出现的东西，用 `target` 名字 + `wait until`"，并给了完整示例（另存为对话框）。

### 1.3 `open_application`

- `name`: 必填，开始菜单名 / exe 路径 / http(s) URL / `ms-settings:` 等 URI。
- `new_instance`: 可选，只有用户明确要求时才用。
- 逻辑（`openApp`，`:9504-9593`）：
  1. per-app 模式下先确认授权（未授权且 `autoApprove` 才自动授予；含 "deepseek harness" 一律拒绝）；
  2. `overlay.begin` → `yieldToUser` → 记录 `before = foreground()`；
  3. **URL + 当前前台是 Chrome** → 读 `browser_tab` 校验是哪个标签，若当前标签就是 DSH Web → `rememberWebHost` 并拒绝"另一个 DSH 会话"；然后 `browser_open_tab {hwnd,pid,tab,url}`（C# 用 ctrl+T / ctrl+L / 粘贴 URL 并逐步验证新标签与地址栏焦点），确认后 `rememberWorkTab`；
  4. 已在运行 → `focus`；已在**托盘** → `tray_restore {exe}`（模拟点通知区图标，避免重复登录）；否则 `apps {query,limit:5}` 找开始菜单条目 → `launch {appId}`；URL 走 `open_url`；
  5. 最多轮询 80×100 ms 等前台换成新窗口（跳过 DSH/瞬时 shell；`explorer.exe` 只认 `CabinetWClass`）；
  6. 返回里带上 `describeForeground()` + `skillNote()`（首次附加该应用的技能笔记）。

### 1.4 `target` 按控件名解析

`lib/types/target.d.ts` + `lib/index.js:540-686`。

- 语法：`"保存"`（纯名字）；`"按钮:保存"`（角色前缀，中英皆可）；`"id:NavTasksButton"` / `"#NavTasksButton"`（精确 `AutomationId`）。
- `ROLES` 表（`:545-582`）覆盖 button/按钮、menu/菜单、edit/input/textbox/输入框、tab/标签页、link/链接、checkbox/复选框、radio/单选框、combo/下拉框、item/列表项、treeitem、text/文本。**冒号前不是已知角色就整串当名字**。
- `normalizeName`（`:612-614`）去掉助记符 `保存(S)` / `&File`、末尾省略号、大小写。
- `matchTarget`（`:622-675`）打分：精确名 > 前缀 > 包含；同层里 enabled 优先、非 `Text` 控件优先；然后按控件中心点去重、剔除"包含者"（保留更内层的具体控件）；**剩多个不同位置 = ambiguous（带候选列表），绝不猜**。
- `Computer.locate`（`:1224-1258`）：`find()` 先扫窗口本身，缺了再扫 `popupsOnly`（菜单/弹出窗口是独立 HWND），每 200 ms 重试，最多 3 s（`TARGET_WAIT_MS`）；ambiguous 立刻抛错并列出候选（含截图坐标）；missing 抛错并给 `suggest()` 的建议名单。
- 点击前的安全复检：
  - `checkNamed`：前台窗口必须还是同一 hwnd/pid；
  - `checkNamedPoint`：`windowAt(point)` 必须命中同一 pid 与元素所属 hwnd，否则"另一个窗口挡住了命名目标"；
  - `namedClickPoint`：有 `runtimeId` 时**重新 locate 并比对 runtimeId**，变了就要求重新看屏幕；
  - `semanticAction`：再让 C# 用 `runtimeId` 在 `AutomationElement.FromPoint` 的祖先链上核对，`IsOffscreen`/`IsEnabled`/`IsKeyboardFocusable` 检查后才 `Invoke()`/`SetFocus()`，且必须验证 `HasKeyboardFocus`。

### 1.5 `until` / `gone` 怎么等

`Computer.waitUntil`（`:1318-1378`）：超时取 `duration`（默认 10 s，夹到 0.2–60 s），200 ms 轮询，命中后**再 settle 一次**才返回。

| 前缀 | 判据 |
|---|---|
| `window:` | 前台窗口 title/exe 包含 → 立刻成功；否则扫 `windows` 里未最小化的匹配项：`gone` 时要求列表变空；非 gone 时要求它成为前台，或者"已经存在超过 1.5 s"也算出现 |
| `target:` | 复用 `find()`；`missing` 时把 suggestions 累积进错误信息 |
| `text:` | 先记下前台窗口与浏览器标签，`text {hwnd,timeoutMs,tail:20000}` 读窗口文本，做子串匹配；每轮都校验 hwnd/pid 与标签没换（换了就不算）；`gone` 且文本被截断时视为"没找到" |

### 1.6 其余工具速览

- `windows`（`:9623-9686`）：`list` 每行 `hwnd=… | exe | "标题"` + 前台/最小化/截图坐标框 + 是否本插件宿主窗口 + `origin` 标记（`opened`/`minimized`/`tray`，见 `ORIGIN` `:9219-9223`），末尾追加托盘常驻程序；`tidy` 把任务开始前最小化/在托盘的窗口再最小化回去，并列出本次新开的窗口；`focus/minimize/maximize/restore/close` 走 `window_cmd` / `focus`；`close` 额外禁止关闭"装着受保护 DSH Web 标签"的窗口。`minimize` 不做授权检查（故意），其它都查。
- `ui_elements`（`:9687-9745`）：`ui {hwnd?,includeText,maxNodes(10..400,默认120),popups:true}` → 每行 `[i] Role "Name" @ (x, y) value=… checked/unchecked disabled automationId=… focusable=… editable …`，坐标经 `toModel()` 换成截图像素；`text:true` 时走 `text {tail(200..20000,默认4000)}`，返回里带 `source: none|text|value|labels`。
- `clipboard`（`:9746-9775`）：`write` → `clipboard_set {text,agent:true}` 并记住 `computer.clipboardAgent`（该 agent idle 时插件自动 `clipboard_restore`，见 `:10278-10281`）；`read` → `clipboard_get`，截断 20000 字符。
- `switch_display`（`:9776-9794`）：`displays` 列表 + 设当前 index，`describeScreenshotSize` 风格的比例说明。
- `request_access`（`:9795-9821`）：`allow-all` 直接回"不需要授权"；含 DSH 自身名字直接报错；否则 `access.grant()` 并回显已授权列表。
- `app_skill`（`:9822-9886`）：`list/read/append/write` + `app` + `content` + `summary`；超 4000 字符拒绝；`open_application` 的首次注入逻辑见第 7 节。
- `list_granted_applications`（`:9887-9900`）。

---

## 2. 原生助手协议（`CuHelper.exe`）

### 2.1 进程与管道

- 编译：`ensureHelperExe()`（`lib/index.js:1700-1742`）用**系统自带** .NET Framework 4 的 `csc.exe`（优先 `%WINDIR%\Microsoft.NET\Framework64\v4.0.30319`，回落 `Framework`），参数：
  `-nologo -optimize+ -target:exe -out:<tmp> -lib:<fw>\WPF -r:System.dll -r:System.Core.dll -r:Microsoft.CSharp.dll -r:System.Drawing.dll -r:System.Windows.Forms.dll -r:System.Web.Extensions.dll -r:UIAutomationClient.dll -r:UIAutomationTypes.dll -r:WindowsBase.dll helper/CuHelper.cs`
- 缓存：`%LOCALAPPDATA%\dsh-computer-use\helper-<sha256(CuHelper.cs)[:12]>\cu-helper.exe`（先编译到临时文件再 `rename`，源码变了自动重编）。
- 进程模型：**长驻单进程**，`spawn(exe, [], {stdio:['pipe','pipe','pipe'], windowsHide:true})`；`stdout` 逐行 JSON，`stderr` 只进日志。
- 生命周期：`HelperClient.ensure()` 惰性启动，`ready` 事件（15 s 超时）后才算可用；`call()` 默认 **20 s** 超时，超时即 `kill()`；`dispose()` 先 `stdin.end()`，800 ms 后仍在则 `child.kill()`。
- 崩溃/重启：`exit` 时把属于该子进程的 pending 全部 reject（`computer-use helper exited (code N)`）；**如果这个子进程曾经执行过 `window_card`**（把 DSH 窗口缩成卡片），会用一个新的客户端调 `window_recover` 把窗口还原（`:1892-1899`）——否则 DSH 窗口会卡在右下角小卡片上。
- 退出钩子：`finally { Windows.RecoverCards(true); Overlay.Shutdown(); }`（C# `:242`）。

### 2.2 帧格式

请求（写入 stdin，一行一个 JSON，UTF-8 无 BOM）：

```json
{"id":12,"cmd":"click","x":640,"y":360,"button":"left","count":1,"modifiers":[]}
```

响应（stdout 一行一个）：

```json
{"id":12,"result":{"x":640,"y":360,"button":"left","count":1,"repeat":1},"ok":true}
{"id":12,"ok":false,"error":"unknown command: foo"}
```

事件（可与响应交错，`EmitEvent` 走线程池 + 锁）：

```json
{"event":"ready","version":"1","pid":23456}
{"event":"user_input","reason":"vk=0x41"}
{"event":"pause","reason":"user"}          // 或 "input"（点卡片输入框）
{"event":"resume","reason":"user"}         // 或 "input"
{"event":"stop","reason":"button"}
{"event":"message","reason":"用户输入的指令原文"}
```

`HelperEvent` 类型即 `{ event: string; reason?: string }`（`lib/types/helper-client.d.ts:1-4`）。

### 2.3 命令全集（C# `Commands.Run`，`helper/CuHelper.cs:271-332`）

| cmd | 参数 | 返回 |
|---|---|---|
| `ping` | — | `{version:"1"}` |
| `displays` | — | `[{x,y,width,height,workX,workY,workWidth,workHeight,primary,dpi,name}]`（物理像素 + 每屏 DPI） |
| `screenshot` | `x,y,width,height,outWidth,outHeight,quality`, 可选 `mark`,`compare`,`threshold`,`slot` | `{data:<base64 jpeg>,via:"blt"|"mag",width,height}` 或 `{unchanged:true}`（`mag` = 走放大镜 API 避开 DSH 卡片） |
| `settle` | `x,y,width,height,minMs(300),maxMs(2500),intervalMs(120),quietMs(240)` | `{ms,stable}` |
| `cursor` | — | `{x,y}` |
| `move` | `x,y` | `null`（先 `Overlay.Dodge`） |
| `click` | `x?,y?,button,count,modifiers,labelX?,labelY?` | `{x,y,button,count,repeat}` |
| `button` | `x?,y?,button,up` | `null` |
| `drag` | `x1,y1,x2,y2,button` | `null` |
| `scroll` | `x?,y?,dx,dy,modifiers` | `null` |
| `keys` | `combos:[[vk,…],…], holdMs?` | `null` |
| `key_state` | （组合键状态查询） | — |
| `type` | `text,chunkDelay(8),charDelay(0)` | `null`（`KEYEVENTF_UNICODE` 逐字，`\n`→Enter，`\t`→Tab） |
| `clipboard_hold` / `clipboard_release` | — | `null` |
| `paste` | `text,restore(默认true),waitMs(250)` | `null`（临时占用剪贴板后还原） |
| `windows` | — | `[WindowInfo…]`（含 `hwnd,title,className,pid,exe,path,x,y,width,height,minimized,maximized,foreground`） |
| `window_recover` | — | `null`（把仍处于卡片状态的 DSH 窗口还原） |
| `background` | `tray(true)` | `[{…WindowInfo, tray:bool}]` |
| `tray_restore` | `exe` | `{window?,icon?}` |
| `card_opacity` | `opacity`% | `null` |
| `foreground` | — | `WindowInfo` |
| `window_at` | `x,y` | `WindowInfo` |
| `focus` | `hwnd, pid?` | `{…, focused:bool}`（`pid` 用于防"句柄被复用"，不匹配直接抛错） |
| `window_cmd` | `hwnd, op: minimize\|maximize\|restore\|close` | `WindowInfo` |
| `apps` | `query(空=全部),limit(8)` | `[{id,name,…}]`（开始菜单索引，启动时 `Apps.Warm()` 预热） |
| `launch` | `appId` 或 `target` | — |
| `open_url` | `url` | `{exe,…}`（新开浏览器窗口） |
| `browser_tab` | `hwnd,pid,select?,listTabs?,details?` | `{tab,url,contentFocused,addressFocused,url,content:{x,y,width,height},selected?,tabs?}` |
| `browser_open_tab` | `hwnd,pid,tab,url` | `{tab,url,…}`（ctrl+T → 确认新标签 → ctrl+L → 粘贴 URL，全程复验） |
| `act` | `hwnd,pid,x,y,runtimeId,action:invoke\|focus` | `{performed:bool}`（UIA 语义动作，见 1.4） |
| `ui` | `hwnd?,includeText,maxNodes(默认120),popupsOnly?,popups?` | `{exe,title,elements:[{role,name,value?,checked?,disabled?,automationId?,focusable?,editable?,runtimeId?,windowHwnd?,x,y,width,height}]}` |
| `text` | `hwnd?,tail(200..20000),timeoutMs(8000)` | `{…WindowInfo, length, truncated, text, source:"none"\|"text"\|"value"\|"labels"}` |
| `clipboard_get` | — | `{text}` |
| `clipboard_set` | `text, agent(false)` | `null` |
| `clipboard_restore` | — | `{restored:bool}` |
| `overlay_show` | `label,status,icon,iconLight,idleMs,glow,pet,petOpacity,thinking,excludeFromCapture(true)` | `null` |
| `overlay_pause` | `paused` | `null` |
| `overlay_status` | `status` | `null` |
| `overlay_hide` | — | `null` |
| `window_card` | `hwnd,x,y,width,height,opacity` | `WindowInfo` |
| `window_uncard` | `hwnd` | `WindowInfo` |
| `pet_update` | `thinking, steps:string[]` | `null` |
| `pet_finish` | `holdMs(4000)` | `null` |

未知命令 → `throw "unknown command: X"` → 客户端收到 `ok:false`。

### 2.4 `helper/host.ps1` 的作用与 Smart App Control

原文（10 行）：

```powershell
param([Parameter(Mandatory = $true)][string]$HelperExe)
$assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($HelperExe))
$code = $assembly.EntryPoint.Invoke($null, [object[]]@(, [string[]]@()))
exit [int]$code
```

- 场景：Smart App Control（或其它代码完整性策略）用 `ERROR_ACCESS_DISABLED_BY_POLICY` 拒绝启动**未签名**的 `cu-helper.exe`；libuv 把它报成 `UNKNOWN`/`EACCES`/`EPERM`（`POLICY_CODES`，`lib/index.js:1749-1756`）。
- 兜底：`powershell.exe -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -File helper\host.ps1 <exe>`。`Assembly.Load(bytes)` 从内存加载，**磁盘上不映射可执行映像**，策略无从检查。
- 关键约束：**stdin/stdout 必须仍然是 helper 的 JSON 管道，host.ps1 里不许往 stdout 写任何东西**（注释原文），否则协议的按行解析会炸。
- 进程级开关：`hostedHelper` 一旦置位，同一进程内后续所有启动都走 PowerShell。两条都失败时的错误文案会指路"事件查看器 → CodeIntegrity → Operational"（`lib/index.js:1850`）。
- 线程要求：`-STA` 是必须的（`[STAThread]` + WinForms + UIA）。
- 开发期还有一个 `useHostedHelper(on)` 的开关（`lib/types/helper-client.d.ts:15`），给 smoke 脚本用。

### 2.5 `lib/native-worker.js`（koffi 进程内路线）

不是独立进程，是 `worker_threads`（`new Worker(workerPath(), {workerData:{koffiPath}})`，`lib/index.js:2091`），目的写在文件头：**Sleep 式暂停与 GDI 工作不阻塞 host 事件循环**。

- koffi 库路径发现（`lib/types/native/koffi-path.d.ts`、`lib/index.js:1948-1969`）：`DSH_KOFFI_PATH` → `process.resourcesPath` 下的 `@koromix/koffi-*/koffi.node` → `<exe目录>/resources/...` → `%LOCALAPPDATA%\Programs\DeepSeek Harness\resources\...` → 沿 host 入口脚本向上找 `node_modules`。找不到 → `koffiPath = null` → 全部走 C#。
- 加载的 DLL：`user32 gdi32 shcore gdiplus ole32 kernel32 dwmapi`；`SetThreadDpiAwarenessContext(-4)` 先设 per-monitor-v2。
- 实现的命令（`COMMANDS`，`native-worker.js:691-708`）：`ping displays cursor move click keys drag scroll type foreground windows window_at screenshot`，**返回值形状刻意与 C# 一致**（文件头注释："Replies use the same shapes as helper/CuHelper.cs"）。
- 输入合成：手工拼 x64 `INPUT` 结构（40 字节）后 `SendInput`，鼠标事件在 offset 32 写入 magic `1146308675`，键盘在 offset 24 —— 这样**自己的注入事件可与物理输入区分**。`SendInput` 数量不符会抛错并提示"目标可能以管理员运行或处于安全桌面"。
- 打字：`KEYEVENTF_UNICODE`，`charDelay>0` 逐字，否则每 40 个 INPUT 一批。
- 截图：`CreateDIBSection` + `BitBlt(SRCCOPY|CAPTUREBLT)` + GDI+ 缩放（`GdipDrawImageRectRectI`，HighQualityBicubic）+ `GdipSaveImageToStream` 编 JPEG；`koffi.decode` 拷贝内存（注释：Electron 禁止 external ArrayBuffer，用 `koffi.view` 会让进程 abort）。
- 去重：`markedBySlot` 保存每槽（`full`/`zoom`）的上次采样（每 8 像素一行一列），`compare` + 同 rect + 输出像素不更大 + 质量不更高 + 变化率 < `threshold`（默认 5e-4）→ `{unchanged:true}`，**连 JPEG 都不编**。
- 局限：**不做** overlay、卡片、胶囊躲避、指令框等待、UIA、剪贴板、托盘 —— 所以 `NO_OVERLAY`/`NO_CARD` 规则是正确性要求，不是优化。

### 2.6 用别的技术复现同样能力（C#/PowerShell 路线）

要点清单（照这个顺序写就能对齐）：

1. 进程：`[STAThread]`，`Main` 里第一件事 `SetProcessDpiAwarenessContext(-4)`（失败回落 `SetProcessDPIAware`），否则一切坐标都被 DPI 虚拟化。
2. stdio：`new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true }`；`StreamReader` 逐行读；`JavaScriptSerializer`（`System.Web.Extensions.dll`）或 `System.Text.Json` 解 JSON；**每行一个 JSON 对象**。
3. 并发：一个 `OutLock` 锁住所有 stdout 写入；事件走 `ThreadPool.QueueUserWorkItem`。
4. WinForms overlay 必须在**独立 STA 线程**上 `Application.Run()`（`Overlay.Ensure()`，`:2677-2695`），主线程用 `Control.Invoke` 与其通信，40 ms 定时器驱动动画。
5. `SendInput` 的 `INPUT` 结构注意 x64 对齐（union 40 字节）；`KEYEVENTF_UNICODE` 才可靠输入中文/emoji。
6. UIA：`UIAutomationClient/Types/WindowsBase`，读元素用缓存请求（`CacheRequest` + `AutomationElementMode.None`）才快；`Text` 走 `TextPattern.DocumentRange.GetText(200000)` → 退 `ValuePattern` → 退可见标签。
7. 托盘恢复不要去 `ShowWindow`，要**模拟点通知区图标**（`Tray.Restore`，`:1677+`，注释明确：Electron/Qt 应用强显隐藏窗口会卡死）。
8. 截图时 `CardLayer.Covers()` 命中就换 Magnification API，或临时隐藏卡片再 `BitBlt` —— 保证用户看到的卡片不出现在模型看到的图里。

---

## 3. 叠加层（overlay）

决策层在 JS（`lib/types/overlay.d.ts` + `lib/index.js:2129-2611`），**绘制层全在 C# 的 `Overlay` / `CardLayer` / `LayeredForm` / `InputBox`**（`CuHelper.cs:2489-3580`）。**没有任何 WebView 参与**：光晕、胶囊、迷你卡片、点击标记、指令框全部是 GDI+ 绘制 + 分层窗口。

### 3.1 窗口基类 `LayeredForm`

```csharp
FormBorderStyle = None; ShowInTaskbar = false; StartPosition = Manual;
AutoScaleMode = None; TopMost = true;
ShowWithoutActivation = true;                    // 不在激活时抢前台
CreateParams.ExStyle |= 0x80000 | 0x80 | 0x8000000 | 0x8;
//                     WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST
if (clickThrough) cp.ExStyle |= 0x20;           // WS_EX_TRANSPARENT
// OnHandleCreated: SetWindowDisplayAffinity(Handle, 0x11)  // WDA_EXCLUDEFROMCAPTURE
// WndProc: WM_MOUSEACTIVATE(0x21) → MA_NOACTIVATE(3)
```

绘制：`UpdateLayeredWindow(hdcScreen, dst, size, hdcMem, src, 0, BLENDFUNCTION{BlendOp:0, SourceConstantAlpha:alpha, AlphaFormat:1}, ULW_ALPHA)`。
置顶：`SetWindowPos(HWND_TOPMOST, …, SWP_NOSIZE|NOMOVE|NOACTIVATE|NOOWNERZORDER)`，40 ms 定时器里周期性重刷（很多程序会抢 z 序）。

### 3.2 橙色光晕怎么画

- 每个显示器**一个** `LayeredForm(clickThrough:true)`，包围盒 = 该显示器物理矩形（`Screen2.Displays()`，per-monitor DPI 参与缩放）→ **是 per-monitor 的**，不是一张跨屏大图。
- 位图：`Bitmap(w,h,Format32bppArgb)`，`depth = max(14, 30*scale)`（scale = dpi/96），由外向内画 1 px 矩形描边：

```csharp
for (i = 0; i < depth; i++) {
  double f = 1.0 - (double)i / depth;
  int a = (int)(185 * Math.Pow(f, 1.9));          // 往外淡出
  pen = new Pen(Color.FromArgb(a, Accent /* #D97757 */), 1);
  g.DrawRectangle(pen, i, i, w-1-2*i, h-1-2*i);
}
line = max(2, round(2.5*scale));
pen = new Pen(Color.FromArgb(235, AccentHi /* #F0A06A */), line) { Alignment = Inset };
g.DrawRectangle(pen, 0, 0, w, h);                  // 内圈实线
```

- 呼吸动画（`Tick`，`:3103-3117`，40 ms）：`alpha = 255 * min(1, t/0.35) * (paused ? 0.55 : 0.72 + 0.28*(0.5+0.5*sin(t*2π/2.6)))` → 对所有光晕 `SetAlpha`（只调 `SourceConstantAlpha`，不重传位图）。
- click-through：**是**（`WS_EX_TRANSPARENT` + `MA_NOACTIVATE`），光晕永不接收输入。
- 隐藏于截图：`SetWindowDisplayAffinity(0x11)` = `WDA_EXCLUDEFROMCAPTURE`，所以自己的 `BitBlt` 截图和其它录屏都看不到它（`ExcludeFromCapture` 可被 `overlay_show.excludeFromCapture:false` 关掉）。
- `glow:false`（`overlay` 设置关闭）时只显示胶囊，不建光晕窗口。

### 3.3 状态胶囊（`pill`）

- `LayeredForm(clickThrough:false)` → 可点。GDI+ 画圆角胶囊：底色 `#1F1E1D`(242)、`#D97757` 边框、左侧图标（`deepseek-white.png`，暗色主题换 `deepseek-black.png`）、主文案（`overlayLabel`）、竖分隔线、副文案（状态/`Esc 暂停`/`你正在操作，已暂停`）、右侧按钮。
- 位置：贴主屏工作区，`x` 居中，`y = work.Bottom - H - 18*scale`（可被 `Dodge()` 切到顶部）。
- 按钮行为（`Press`，`:3025-3035`）：`stop` → `EmitEvent("stop","button")`；`pause` → `EmitEvent("pause","user")`；`resume` → `EmitEvent("resume","user")`；`expand` 只对卡片有效。
- **躲避**：`Overlay.Dodge(x,y)`（`:3013-3022`）在注入指针动作前调用，若目标落在胶囊矩形 +12 px 内就把胶囊翻到另一端 —— 保证"用户可见、模型不可点"。

### 3.4 迷你卡片（思考内容 + 操作时间线）

`pet` 模式（默认 `hostWindow:"pet"`）。**在 `cu-helper.exe` 进程里画**（同一个 GDI+ 分层窗口 `LayeredForm(clickThrough:false)`），不是 WebView，也不是 DSH 窗口。

- 尺寸：宽 `420*scale`，右下角锚点（`work.Right-16, work.Bottom-16`，可拖动后记住位置），体高 = 头 44 + 回复区（展开可达 172，按文本测量）+ 时间线 + 输入区。
- 内容：
  - 头部：logo / 标题 `overlayLabel` / 状态（`Esc 暂停`、`已暂停 · Esc 继续`、`你正在操作，已暂停`、`输入指令中…`）/ 右上角图标按钮 `停止`、`暂停`|`继续`、`展开`、`输入`（完成后换成 `关闭` 与 ✓）；
  - 思考行：`思考 · <thinking>` 或 `正在操作，等待下一步…`，超长左截断成 `…尾部`（`Tail()`，`:3190-3202`）；
  - 时间线：最多 5 行，来自 `pet_update.steps`（JS 侧 `steps` 数组，最多保留 8 条，见 `:2346-2352`）；
  - 完成后显示 `已完成 / 已交还电脑控制`，停留 `FINISH_HOLD_MS=4000` ms 再整体隐藏。
- 语义透明：`petAlpha = clamp(petOpacity% * 255, 90..255)`，`petOpacity` 由 JS 传 `cardOpacity`（默认 80 → ≈204；helper 侧缺省时按 90 算）。卡片本身没有悬停变不透明的逻辑 —— "悬停变不透明"只属于被缩成卡片的 DSH 窗口（`CardLayer.Track`，`:1017-1031`）。
- 拖动：`MouseDown` → `ReleaseCapture` + `WM_NCLBUTTONDOWN(HTCAPTION)`；`MouseUp` 若没拖动就按命中按钮。
- **数据来源**：`ctx.on("agent/assistant-stream")` → `overlay.stream(agent, frame)`（`lib/index.js:2354-2376`）：
  - `chunk.type === "reasoning-delta"` → `thinking = plainLine(thinking+text).slice(-300)`；
  - `chunk.type === "text-delta"`（模型开始写正文）→ **主动 `end(agent, replying:true)`**，即"交还控制权给对话"，卡片/光晕隐藏、DSH 窗口还原并前置；
  - `plainLine()`（`:2139-2141`）把 Markdown 压成一行（去代码块/图片/链接语法/标题符号/强调符）。
- 其它工具也能进时间线：`tools/pre-execute` 里非本插件工具 → `overlay.toolStarted(agent, name, detail)`，用 `TOOL_NAMES` 映射成中文（`操作电脑`/`运行命令`/`读取文件`/`搜索网页`…，`:2143-2160`），第 3 个连续其它工具就释放 overlay（`UNUSED_AFTER_TOOLS=3`）。

### 3.4.1 点击落点标记（唯一"故意进截图"的例外）

`markForm` 也是 `LayeredForm(clickThrough:true)`，但它的 `SetWindowDisplayAffinity` 会被临时改回 `0`（`SetCapturable(true)`），**因此它出现在模型看到的下一张截图里**，用来让模型核对"我到底点在哪"。`DrawMark()`（`:2892-2959`）：

- 白描边（`rgba(20,20,20,180)`）打底的圆环 + 十字准星 + 中心点，环内淡色光晕；
- 下方/上方一枚小胶囊写 `已单击 640, 360` 之类的文案（靠近屏幕底边时自动翻到上方，`labelAbove`）；
- 点击**前**先画一次（`Mark(..., 2000ms, capturable:false)` + `Thread.Sleep(200)`），点击**后**再按结果重画（`MarkResult`，hold 4000 ms，`capturable:true`），颜色按动作区分：三击橙 `#F97316`、双击紫 `#9333EA`、右键绿 `#22C55E`、中键青 `#06B6D4`、左键蓝 `#3B82F6`；
- `ShowClickTarget = visible && clickTargetEnabled`，而 `clickTargetEnabled` 取自 `overlay_show.glow` —— 所以关掉光晕时也不会画落点圈。
- 同样只有 C# 侧实现（koffi 路线不画），这也是 `NO_OVERLAY` 白名单存在的另一条理由。

### 3.5 指令框（在卡片上打字给 agent）

`InputBox`（`CuHelper.cs:2574-2620`）：独立的 `Form`（`WS_EX_TOOLWINDOW|WS_EX_TOPMOST`，`WDA_EXCLUDEFROMCAPTURE`），内含一个真 `TextBox`，`EM_SETCUEBANNER` 提示"告诉 DeepSeek 接下来做什么（Enter 发送，Esc 取消）"。

流程：点卡片 ✎ → `OpenInput()`（`:3037-3059`）记下 `beforeInput = GetForegroundWindow()`，**先把自己置为 paused（reason=`input`）**（防止 agent 的按键打进输入框），显示后 `Windows.Focus(handle)` + `Box.Focus()`；Enter → `EmitEvent("message", text)`；关闭时 `CloseInput(true)` 恢复焦点到 `beforeInput` 并发 `resume`。JS 侧 `overlay.onMessage` → `agent.steer({role:'user', content:[{type:'text',text}], source:{kind:'user'}})`（`lib/index.js:10259-10274`）。

### 3.6 Esc 暂停 / 继续的真相

**不是 `RegisterHotKey`，是全局低级键盘钩子 `WH_KEYBOARD_LL`**：

```csharp
hook = SetWindowsHookEx(13 /*WH_KEYBOARD_LL*/, HookCallback, GetModuleHandle(null), 0);
```

`HookCallback`（`:3546-3578`）三条规则：

1. 只有**物理键**算数：`(kb.flags & 0x10) == 0`（`LLKHF_INJECTED`）才处理，自己注入的按键不会自触发。
2. 指令框在前台时不处理（`InputHwnd` == 前台窗口），否则用户没法在框里按 Esc。
3. `vkCode == 0x1B`（Esc）且 `WM_KEYDOWN` → `Press(paused ? "resume" : "pause")`（切线程到 UI 线程），然后 **`return 1` 吞掉按键** —— 焦点应用（包括 DSH 自己）永远收不到 Esc，所以不会被当成"停止生成"。
   其它非修饰键 keydown → 更新 `lastTyping`，并以 250 ms 节流发 `user_input`（`reason:"vk=0xNN"`），这是"用户正在打字 → 暂停"的输入源。

钩子的安装/卸载跟随 overlay 显示：`Show()` 里 `InstallHook()`，`HideCore()`/`Finish()` 里 `RemoveHook()`。

JS 侧的暂停语义（`OverlayController`）：

- `event.pause` → `paused = true`；`event.resume` → `paused = false`；
- 每个动作前 `yieldToUser()`（`:2259-2271`）在 `paused || 用户最近 userIdleMs 内打过字` 时 200 ms 轮询等待；超过 `MAX_PAUSE_MS = 1 500 000 ms（25 min）` 抛"用户暂停太久，停下来问用户"；
- `event.stop` → `stop(reason)`（`:2507-2520`）→ `agent.cancel({kind:'user'})` + `end()`；
- `event.user_input` → 记 `lastUserInput/lastUserKey`。

### 3.7 暂停/结束后怎么恢复前台

`start()`（`:2298-2335`）在**收窗口之前**先 `rememberHost()`（`:2466-2491`），把"该还回去的地方"存在 `returnTo`：

- 前台就是 DSH 桌面窗口 → `{window, web:false}`；
- 前台是浏览器且**当前标签的 URL 命中 `harnessUrl`**（`isHarnessAddress`，含 loopback 端口等价判断）→ `{window, web:true, tab}`。

`end(agent, replying)`（`:2403-2441`）：

- `replying:true`（模型开始写正文）时先取当前前台 `target`，若 `target` 与宿主不同 → 存 `resume = {agent, host, target, tab}`；
- `pet_finish {holdMs:4000}`（pet 模式，非 stopping）或 `overlay_hide`；
- `restoreHost()`（`:2595-2610`）：卡片窗口 `window_uncard`（1.2 s 后若窗口不见了再补 `window_cmd restore`），最小化的窗口 `restore`/`maximize`（按原 `maximized` 标记）；
- `focusRememberedHost()`（`:2492-2506`）：`focus {hwnd,pid}`，成功且是 Web 宿主则 `browser_tab {select: tab}` 把 DSH 标签切回来。

下一次 `begin()` 若命中"还是同一个 agent、同一个宿主窗口、当前前台仍是宿主" → 反过来把 `resume.target` 拉回前台、并把 `resume.tab`（工作标签）重新选中（`:2306-2318`）。这条"来回切换"就是 README 说的"Web GUI 会尝试回到任务开始时识别到的活动 DSH 标签"。

### 3.8 停止按钮

`stop` → `agent.cancel({kind:'user'})`（中断当前 turn）→ `end()`（隐藏光晕/胶囊、`pet_finish` 显示"已完成"4 s、还原宿主窗口尺寸、还原焦点）。`stopping` 标志防重入；`overlay.onRelease = () => computer.releaseHeld()`（`lib/index.js:10053`）会松开被遗留按下的左键。

### 3.9 DSH 窗口"缩成卡片"（`hostWindow:"card"`）

不是生成新窗口，而是**改造 DSH 自己的窗口**（`Windows.Card/Uncard`，`:1616-1659` + `CardLayer`，`:987-1115`）：

- `SaveCard()` 把 `WINDOWPLACEMENT`、`ExStyle`、`LayeredWindowAttributes` 存成窗口属性；
- `CardLayer.Attach()` 给窗口加 `WS_EX_LAYERED`，`SetLayeredWindowAttributes(alpha=cardOpacity)`，鼠标悬停 300 ms 变不透明；
- `SetWindowPos(HWND_TOPMOST, x, y, w, h)`（右下角 `cardRect()`：宽 = clamp(28% 工作区宽, 400*scale, 560*scale)，高 = min(66% 工作区高, …)，边距 16*scale）；
- 有最小尺寸限制的程序（Electron）被强制缩小后，用 `NOSIZE` 重摆位置保持右下角锚定；
- 截图时若卡片覆盖采集区 → C# 侧用 Magnification API 渲染"没有卡片"的画面，或临时隐藏卡片一次 `BitBlt`（`:473-479`）；
- 点击若落在卡片上 → `CardLayer.UncoverClick()` 临时隐藏（Chromium 卡片即便 `WS_EX_TRANSPARENT` 也可能吞输入），点完立刻恢复；
- `window list`/`window_at` 会把卡片 PID 的窗口全部跳过（`:1383`、`:1401`）。

`pet` 模式则相反：**最小化** DSH（`window_cmd minimize`）；如果用户自己又把 DSH 打开，`cardIfShown()` 会把它临时缩成卡片，同时卡片是"用户可见、模型不可见/不可点"的。

---

## 4. 授权模型（access）

源：`lib/types/access.d.ts` + `lib/index.js:14-193`。

### 4.1 `accessMode`

| 值 | 行为 |
|---|---|
| `per-app`（默认） | 每个会话必须对**命名的应用**授权；`request_access` 触发 DSH 审批，其余输入一律拒绝 |
| `allow-all` | 除 DSH 自身与被封禁应用外全部允许；`request_access` 直接返回"不需要审批" |

### 4.2 永久禁止

- **DSH 自身**：`HOST_EXES = ["deepseek harness.exe"]`（`:22`），`isHostWindow()` 判定；`denial()` 第一条就是它，文案是"那是你正在聊天的 DSH 窗口，先把目标应用调到前台"。`open_application` / `request_access` 也都单独拦一次。
- **密码管理器**：硬编码 `DEFAULT_BLOCKED`（`:95-105`）9 个：`1password, bitwarden, keepass, keepassxc, lastpass, dashlane, enpass, nordpass, proton pass`。**永远生效，配置改不掉**（`denial()` 里是 `[...DEFAULT_BLOCKED, ...blocked]`）。
- 用户配置：`blockedApps`（默认 `[]`），名字或 exe，走同一个 `appMatches` 别名匹配。

### 4.3 `denial()` 判定顺序（`:185-192`）

1. `win` 为空或 `exe` 为空 → 放行（拿不到归属就不拦，但调用方通常已经拒绝）；
2. `isHostWindow` → 拒绝；
3. `DEFAULT_BLOCKED ∪ blockedApps` 命中 → 拒绝（"这个应用在插件设置里被封禁，请用户自己做这一步"）；
4. `allow-all` **或** 已授权 → 放行；
5. 否则拒绝 + "先调 `request_access`（当前已授权：…）"。

### 4.4 授权存储

`AccessControl.grants: Map<sessionId, Set<normalizedAppName>>`，**纯内存**：

- `grant(session, names)` 归一化后去重加入；
- `missing(session, names)` 用 `sameApp()`（别名表互认）判断"还没授权"；
- `isGranted(session, win)` 用 `appMatches()`（exe 名 ↔ 别名 ↔ 包含关系，UWP `applicationframehost` 用窗口标题兜底）；
- `forget(session)` 在 `agent/disposed` 时调用（`:10294`）；
- 别名表 `ALIASES`（`:24-94`）约 60 条中英映射：`记事本→notepad`、`微信→weixin/wechat`、`文件资源管理器→explorer`、`word→winword`、`powerpoint→powerpnt`、`终端→windowsterminal/wt`…

### 4.5 approval 怎么触发

挂在 `ctx.on("tools/pre-execute")`（`lib/index.js:10188-10206`）：

- 只拦 `request_access`，且 `accessMode === "per-app"`；
- 过滤掉空名与含 "deepseek harness" 的名字；
- `access.missing()` 为空 → 直接放行；
- **`ctx.get("approval")?.effectivePolicy(agent.session) === "never"` → 直接放行（不弹窗）**；
- 否则返回 `{ kind:"ask", reason:"Control these apps…", displayReason:{ en, "zh-CN" } }`，由 DSH 自己的审批 UI 呈现。

### 4.6 与 DSH 权限预设的关系

- 插件自己的 `accessMode` 是**插件级**开关；DSH 的 `read-only / workspace-write / danger-full-access` 是**harness 级**开关，两者独立。
- 唯一的耦合是 `CallContext.autoApprove`（`lib/types/computer.d.ts:64-65`）：`autoApprove = approvalPolicy(agent) === "never"`（`lib/index.js:10119`）。即"full access / 自动审查"预设 → 授权请求静默通过（但 DSH 自身与 blocked 应用仍然被拒）；否则要弹窗。
- `autoApprove` 还会让 `open_application` 自动 grant 目标 exe（`:9514-9516`、`:9589-9590`）。
- 注意：`accessMode = allow-all` 时 `denial()` 走 allow-all 分支，**`request_access` 的审批钩子也不会介入**。

### 4.7 额外的"内容级"保护（DSH Web 标签）

`Computer.assertAllowed`（`:1123-1134`）在通过应用授权后，对浏览器窗口再做一层：

- 读 `browser_tab` 拿当前标签 URL；
- URL 命中 `harnessUrl` → 抛"DSH Web 标签是受保护的，请用 open_application 开工作标签"；
- 若是"被记住的宿主窗口"（`overlay.isRememberedWebWindow`）→ 只允许操作**工作标签**，且指针必须落在页面内容矩形内（`checkWebContent`，`:1135-1137`）；
- 键盘输入还要求 `contentFocused`（焦点在页面里），快捷键要过 `safeSharedBrowserKeys`（`:1148-1170`），`hold_key` 在共享窗口里一律禁止。

---

## 5. 会话开关

- 设置项：`defaultSessionEnabled`（默认 `false`）——"新会话默认开启"；关闭时新会话隐藏工具与提示词，需在输入框点"电脑控制"胶囊按需开启。
- 存储：`SessionGate`（`lib/types/sessions.d.ts` + `lib/index.js:3436-3520`），文件 `%LOCALAPPDATA%\dsh-computer-use\sessions.json`（`defaultSessionsFile()`，`:3445-3447`），`MAX_ENTRIES = 500`，异步落盘（`persist`）。
- 解析：`explicit(sessionId)` 有就用自己的；否则沿**父链**继承（`parentSessionChain`，`:3452-3475`：先 `session.header.parentSession`，再 `registry.isOwnedBy`，最多 16 层）；都没有 → `defaultEnabled`。
- 工具是否注册：**注册**。10 个工具无条件 `ctx.tools.register`（`:10123`）。关闭的会话通过两条路生效：
  1. `ctx.tools.guard(exec)`（`:10165-10170`）：本插件工具被调用时返回 "Computer use is disabled for this session. Ask the user to enable the 「电脑控制」toggle…"；
  2. 按 agent 动态 `agent.ctx.tools.restrict({ deny: ownToolNames })`（`:10146-10153`），让工具在模型眼里直接不存在；`syncAgent` 在 `agent/created`、`agent/pre-step`、`loader/volatile-update`、以及 HTTP POST 之后被调用。
- 系统提示词：`systemPrompt.section({ name:"computer-use:guide", order:72, text })`（`:10330-10343`）在会话关闭时返回空串 —— 工具和提示词一起消失。
- composer 胶囊（`lib/client.js:340-432`）：slot `conversation.input.left`（order 40）。GET `/api/dsh-computer-use/session?sessionId=…` 读状态，POST `{sessionId, enabled}` 写状态并在服务端 `sync()`；前端乐观更新，失败回滚；监听 `settings/document-updated` 重取。
- HTTP 路由（`lib/types/routes.d.ts`，全部 `kind:"exact"`，由 `webServer.register` 注册）：

```
GET  /api/dsh-computer-use/status            平台/helper 状态/显示器 + shot & compactShot 尺寸/controlling
POST /api/dsh-computer-use/preview           预览 overlay 4 s（agent 正在操控时 409 busy）
GET  /api/dsh-computer-use/screenshots       截图缓存统计（count/bytes/orphans）
POST /api/dsh-computer-use/screenshots/clean 删除孤儿截图
GET|POST /api/dsh-computer-use/skills        技能 CRUD（{op:'save'|'delete'|'reset'}）
GET|POST /api/dsh-computer-use/session       会话开关读写
```

---

## 6. 截图预算与去重

### 6.1 尺寸预算

`lib/types/coords.d.ts` + `lib/index.js:264-297`：

```js
scale = min(1, maxLongEdge / max(w, h));
if (w*h*scale² > maxPixels) scale = sqrt(maxPixels / (w*h));
// 只缩不放（never upscale）
```

`describeScreenshotSize()` 还会告诉你"是被 longEdge 还是 pixels 限住的"，设置页用它显示"当前主屏实际输出 1280×720（0.92 MP）"。

### 6.2 设置项与默认值

| 设置 | 默认 | 范围 | 作用 |
|---|---|---|---|
| `maxLongEdge` | 1366 | 640–3840 | 最长边像素 |
| `maxPixels` | 1_150_000 | 300_000–8_000_000 | 总像素上限（与上一个同时生效，取更紧） |
| `jpegQuality` | 70 | 30–100 | JPEG 质量 |
| `autoScreenshot` | true | — | 每次改动性动作后自动回传截图 |
| `autoScreenshotDetail` | `standard` | `standard` \| `compact` | 自动截图降档 |
| `settleMs` | 400 | 0–5000 | 操作后"至少等"多少 ms |
| `detail`（动作参数） | `high` | `high` \| `low` | 单次覆盖 |

`compactLimits()`（`:291-297`）：`maxLongEdge × 0.78`（≥640）、`maxPixels × 0.58`（≥300 000）、`jpegQuality − 8`（≥45）。`autoScreenshotDetail:'compact'` 只是把这个映射到 `detail:'low'`（`freshShot`，`:936-957`）。

### 6.3 UNCHANGED 去重

- 采样：每 8 像素取一行/一列（BGR），`Changed()` 逐像素比较三通道绝对差之和 > 30 计为变化；变化率 < `UNCHANGED_DIFF = 5e-4` 视为没变（`:795-796`）。
- 槽位：`markedBySlot`（C#）/`markedBySlot`（worker），`full` 与 `zoom` 各自独立记"模型上次看到的画面"；只在 `mark:true`（`screenshot()` 无条件标记）或 `compare:true` 时更新。
- 判定（worker `:647`，C# 同义）：`compare && 上一帧存在 && 同 rect && 本次输出像素不更大 && 质量不更高 && 变化率 < threshold` → 返回 `{unchanged:true}` 且**不编码 JPEG**。
- 上层表现：
  - `takeScreenshot()` 未变 → 文本 "Screenshot unchanged for display N… (pass force: true to capture anyway)"，`force:true` 绕过；
  - `freshShot()` 未变 → `'unchanged'` → `withShot()` 把 `UNCHANGED_TEXT`（"The screen looks exactly as in your previous screenshot: the action had no visible effect."）拼在结果文本后，**不产生附件**；
  - `zoom()` 未变同理，`slot:"zoom"` 独立去重。
- 截图缓存：`ScreenshotCache`（`lib/types/screenshots.d.ts`）记录本插件写过的附件 id 到 `%LOCALAPPDATA%\dsh-computer-use\screenshots.json`，扫描 `<DSH_HOME>/attachments/v1/objects/**` 找出"没有任何会话/存档/插件存储引用"的孤儿，启动 120 s 后首次清理、之后每 12 小时一次（`lib/index.js:10086-10098`），设置页可手动清。

### 6.4 settle（等画面稳定）

- `Computer.settle()`（`:1068-1080`）：`settle {minMs: settleMs, maxMs: max(settleMs, MAX_SETTLE_MS=2500)}`；helper 不可用时退化为固定 sleep。
- helper 侧算法（`Screen2.Settle`，C# `:429-453`）：每 `intervalMs=120` 采一次样，连续两次变化 < 0.2% 且已过 `minMs` 且安静时长 ≥ `quietMs(240)` → `stable:true`；到 `maxMs` 强制返回。**采样时卡片区域被涂黑**（`CardLayer.Blank`），避免自己的卡片动画让画面永远"不稳定"。
- `waitForQuiet(maxMs)`（`:1048-1066`）：`wait` 用，`quietMs` 提到 800，即"等它真的静下来"，最多 maxMs。
- `after()`（`:1637-1643`）：只有 `MUTATING`（点击/拖拽/按钮/滚动/输入/按键/鼠标移动）或 `wait` 才截图；`wait` 不再 settle（已经等过）。

---

## 7. 应用技能注入（skills）

源：`lib/types/skills.d.ts` + `lib/index.js:2637-2837`。

### 7.1 文件格式

`helper/skills/*.md`（内置 10 个：`chrome excel explorer notepad obsidian powerpoint qq typora weixin word`），front matter 可选：

```
---
app: 记事本
match: 记事本, Notepad, notepad.exe
summary: 标签页、核对字数、关闭未保存内容
---
- Windows 11 的记事本是标签页的：ctrl+n 新建标签页…
```

- `parseSkill`（`:2662-2686`）识别 `app` / `match`（逗号或中文逗号分隔）/ `summary` / `disabled:true` / `extends: builtin`；
- `formatSkill` 反向写回；
- `SKILL_MAX_CHARS = 4000`，超了 `save()` 直接报错要求压缩；
- id = `skillId(app)`：小写、去 `.exe`、非法字符转 `-`、截断 60。

### 7.2 目录与覆盖

- 内置：`helperAssetPath("skills")`（包内只读）。
- 用户：`<DSH_HOME or ~/.dsh>/computer-use-skills`（`SkillStore` 构造函数默认值，`:2700`）。
- 同 id 时用户文件**覆盖**内置；`extends: builtin` 变成"追加到内置内容后面"；`disabled: true` 隐藏内置。列表里用户项在前，按 app 名 `zh-CN` 排序。

### 7.3 匹配前台应用

`SkillStore.find(name, win)`（`:2763-2767`）三级：

1. `skillId(name)` 精确等于技能 id；
2. `match` 数组里任意一项的 `skillId` 等于它；
3. 有窗口时，`match` 里任意一项 `appMatches(item, win)`（即按 **exe 名 + 别名表**，不是窗口标题；`GENERIC_HOSTS` 正则 `applicationframehost|explorer|msedgewebview2|javaw?|python\w*|electron` 被排除，因为这些宿主被很多应用共用）。

### 7.4 注入到哪里

**注入到 tool 结果，不进系统提示词**：

- `open_application` 的返回里追加 `skillNote(session, name, fg)`（`lib/index.js:9596-9605`），内容是 `\n\nYour skill notes for <app> (app_skill; correct them if they turn out wrong):\n<content>`；每个会话每个技能 id **只注入一次**（`told: Map<session, Set<id>>`）。
- 没有对应技能时注入一句"还没有这个应用的技能，摸清后用 app_skill append 记下来"。
- `app_skill read` 随时可读；`list` 只给 `app — summary (N chars)`。
- **`SkillStore.catalog()` 是死代码**（grep 全库无调用），所以系统提示词里**没有**技能目录 —— 想改造成"提示词里给目录"要自己接。

### 7.5 用户可编辑

设置页 `SkillsCard`（`lib/types/client/skills-card.d.ts`）+ `/api/dsh-computer-use/skills`：GET 列表；POST `{op:'save'|'delete'|'reset'}`。`remove()` 对内置技能不删文件而是写一个 `disabled:true` 的覆盖；`reset()` 删掉用户覆盖。

---

## 8. 设置与配置

### 8.1 `Config`（schemastery，`lib/types/index.d.ts` + `lib/index.js:9913-10032`）

全部字段都是 `.volatile()`（改动即时生效、不重启）。`ENTRY_ID = "copylee-computer-use"`，`cordis.patch.yml` 只做一次 `insert`，`config: {}`。

| 字段 | 类型 | 默认 | 约束 | i18n 说明（zh-CN 摘要） |
|---|---|---|---|---|
| `harnessUrl` | string | `""` | volatile | DSH Web GUI 地址；留空用本地 webServer 端口（代码里 `ctx.get("webServer")?.port` 自动补 `http://127.0.0.1:<port>`） |
| `accessMode` | `per-app`\|`allow-all` | `per-app` | — | 授权方式；两种模式下 DSH 自身与封禁应用都不受控 |
| `defaultSessionEnabled` | boolean | `false` | — | 新会话默认开启（推荐关） |
| `overlay` | boolean | `true` | — | 显示橙色光晕 + 顶部提示条 |
| `overlayLabel` | string | `"DeepSeek Harness"` | trim ≤40 字 | 提示条名称 |
| `hostWindow` | `pet`\|`card`\|`minimize`\|`keep` | `pet` | — | 操控期间 DSH 窗口怎么摆；结束后自动恢复 |
| `cardOpacity` | natural | `80` | 30–100 | 悬浮卡片不透明度（%） |
| `minimizeHostWindow` | boolean | — | **已废弃** | 映射为 `hostWindow:'minimize'` |
| `autoScreenshot` | boolean | `true` | — | 每次操作后自动回传截图 |
| `autoScreenshotDetail` | `standard`\|`compact` | `standard` | — | 自动截图清晰度档 |
| `settleMs` | natural | `400` | 0–5000 | 操作后至少等多久 |
| `maxLongEdge` | natural | `1366` | 640–3840 | 截图最长边 |
| `maxPixels` | natural | `1_150_000` | 300k–8M | 总像素上限 |
| `jpegQuality` | natural | `70` | 30–100 | JPEG 质量 |
| `blockedApps` | string[] | `[]` | — | 禁止操控的应用（密码管理器默认已禁） |
| `pauseOnUserInput` | boolean | `true` | — | 用户打字时暂停、切换窗口时重新看屏幕（鼠标移动不触发） |
| `userIdleMs` | natural | `1500` | 300–10000 | 键盘静默多久后恢复 |
| `typingMode` | `stream`\|`type`\|`paste` | `stream` | — | 文字输入方式 |
| `quickSteps` | boolean | `false` | — | (Beta) 操控期间的模型请求用最低思考强度 |
| `nativeHelper` | boolean | `true` | — | 截图/显示器/窗口查询/无浮层输入走 koffi 进程内 |

### 8.2 `resolveConfig()`（`lib/index.js:2863-2892`）

浏览器 bundle 也用它（`lib/types/settings.d.ts` 注释：不放 schemastery 以免客户端包变大），所以是**手写的宽容读取**：解 `.volatile()` 的 `{get()}` 包装、类型/范围不对就回落 `DEFAULTS`（`:2842-2861`）、`blockedApps` 过滤空串。`harnessUrl` 过 `httpOrigin()` 归一化成 origin。

### 8.3 设置页如何暴露

`lib/client.js`：

- slot `settings.section`，`id: "copylee-computer-use"`、`order: 61`、`label: () => "电脑控制"`；
- `registerNavIcon("电脑控制")` 用 CSS mask 把 shell 的默认齿轮换成 Lucide `mouse-pointer-2`（`data-dsh-computer-use-settings-nav` 标记）；
- 写入走 `ctx.remote.settings.mutate(ns, [{op:'set'|'unset', path, value}])`，读走 `describe()`；
- 分组（按 client 里的顺序）：授权方式 → DSH 窗口摆法 + 卡片透明度 → 文字输入方式 → 用户接管（暂停/停手多久）→ 截图（自动回传、清晰度、settle、最长边、总像素、JPEG）+ 实时尺寸提示 → 应用技能卡（`SkillsCard`）→ 截图缓存（统计/清理/重新统计）→ 恢复默认 + 重试保存 + `AccentPicker`（与其他 copylee 插件共享的 `--cl-accent`，默认陶土橙 `#D97757`）。
- 数值输入即时校验（越界就"改好后自动保存"不保存），保存失败保留"重试保存"。

### 8.4 locale

`locale/zh.json` 只有 `meta.title = "电脑控制"`、`meta.description`（一句话产品描述）。真正的字段文案在 `Config` 的 `i18n({ "zh-CN": {$description}, "en-US": {...} })` 里；客户端另有 `isZh()` 分支给胶囊按钮/技能卡等组件做中英文。`package.json` `dsh.client.inject` 声明依赖：`dsh-client-connection`、`dsh-api-remotes`、`dsh-client-ui-settings`、`dsh-client-locale`，`platform: "web"`。

---

## 9. 可复用性结论

### 9.1 `package.json` exports 决定了什么能 import

```json
"exports": {
  ".":            { "types": "./lib/types/index.d.ts", "default": "./lib/index.js" },
  "./client":     { "types": "./lib/types/client/index.d.ts", "default": "./lib/client.js" },
  "./locale/*.json": "./locale/*.json",
  "./package.json": "./package.json"
}
```

`lib/index.js` 的导出只有 7 个：`{ Config, DEFAULTS, ENTRY_ID, apply, inject, name, resolveConfig }`（文件末尾 `:10347`）。

**结论：`Computer` / `AccessControl` / `OverlayController` / `HelperClient` / `NativeHelper` / `SkillStore` / `SessionGate` / `ScreenshotCache` / `createTools` / 坐标与按键工具函数全部不可 import** —— 类型声明在 `lib/types/**` 里齐全，但运行时入口没导出它们。要用只有三条路：

1. 抄代码（MIT，允许）；
2. `fork` 该包并自行加导出（推荐做法：把源仓库 `src/` 拿回来改，而不是补丁 425 KB 的打包产物）；
3. 走它暴露的"面"：`apply(ctx, config)` + 那 6 条 HTTP 路由 + composer 胶囊（仅 Web 客户端）。

### 9.2 可以直接抄（几乎零改动，纯函数/纯数据）

| 文件（TS 源名） | 内容 | 备注 |
|---|---|---|
| `coords.ts` | `screenshotSize` / `describeScreenshotSize` / `compactLimits` / `toPhysical` / `toScreenshot` / `regionToPhysical` / `contains` | 无依赖，坐标正确性的核心 |
| `keys.ts` | xdotool 键名 → VK 表、`parseKeys`（`"ctrl+a Delete"` → 多组合）、`parseModifiers` | 表很长，抄完就够用 |
| `text.ts` | `splitBlocks`（按空行/围栏/表格切块，拼回等于原文）、`typingPieces` | 流式输入的体验关键 |
| `target.ts` | `ROLES` 表、`parseTarget`、`normalizeName`、`matchTarget`、`suggest` | 纯函数，`UiElement` 结构对齐即可 |
| `access.ts` | `ALIASES`（60+ 中英别名）、`DEFAULT_BLOCKED`、`normalizeApp`/`sameApp`/`appMatches`、`denial()` 文案 | 想要一致的授权体验就整体抄 |
| `settings.ts` | `DEFAULTS` + `resolveConfig` | 客户端也要用，别塞 schemastery |
| `prompt.ts` | `promptText(mode)` 整段系统提示词 | 2000+ 字的精华，质量很高，建议原样保留再按需增补 |
| `sessions.ts` | `SessionGate` + `parentSessionChain` | 纯文件 IO，无平台依赖 |
| `skills.ts` 的解析/格式化 | `parseSkill`/`formatSkill`/`skillId`/`GENERIC_HOSTS` | 只要自己写目录扫描 |
| `effort.ts` | `isOperating` / `lowestEffort` / `retryMalformed` | 依赖 DSH 事件形状，但逻辑独立 |
| `browser-host.ts` | `isBrowser` / `httpOrigin` / `isHarnessAddress` / `safeSharedBrowserKeys` | DSH Web 标签保护的关键 |

### 9.3 必须重写（或者整块移植 C#）

| 模块 | 为什么必须重写/重接 |
|---|---|
| `helper-client.ts`（编译 + spawn + 行协议） | 绑死 `csc.exe` 路径、`%LOCALAPPDATA%\dsh-computer-use` 缓存目录、`host.ps1`。换包名要换缓存目录，否则新旧版本互相踩 |
| `CuHelper.cs`（3580 行） | **本身可以整体复用**（MIT），但要重新编译/签名；如果新插件不想带 C#，就得用 koffi 或别的 IPC 重写同样 40 条命令 |
| `overlay.ts` + `CuHelper.cs` 的 Overlay 段 | 决策层（何时显示/隐藏/暂停）可抄结构；绘制层与键鼠钩子必须跟着 helper 一起走 |
| `computer.ts` 的 `run()` 分发 | 依赖 helper 命令名与返回字段，重写 helper 时必然重写 |
| `tools.ts`（`createTools`） | 依赖 `@deepseek-ai/dsh-tools` 的 `defineTool` 形状 + `presentCall`/`output.render` 卡片协议 |
| `routes.ts` / `client/*` | 依赖 `webServer.register`、`slots.inject`、`ctx.remote.settings` 的具体 slot 名 |

### 9.4 合并时最容易踩的 3 个坑

1. **`lib/index.js` 是打包产物，里面塞了框架代码。** `defineTool`（`:6349`）、JSON schema 校验器、以及一段看起来属于代码解释器/工具调用沙箱的提示词文本（`:7371` 的 `dict[str, Any]`、`:7893` 的 `await tools.name(args)`）都被内联进来了 —— 它**不 import `@deepseek-ai/dsh-tools`**（`dsh-tools` 只是 devDependency）。所以：① 别拿这个文件当"源码"去 patch，改动会在下次 `tsdown` 时被覆盖；② 把它当成"冻结在 0.2.0-rc.2 时期的工具定义语义"，跟新版 DSH 的 `defineTool` 可能已经漂移；③ 合并时必须从 `src/`（GitHub `copylee711/dsh-computer-use`）动手。
2. **"无浮层才走 koffi"是正确性约束，不是性能开关。** `screenshot` 在有卡片时必须回 C#（要用放大镜 API 把卡片从画面里抹掉）；`move/click/keys/drag/scroll/type/windows/window_at` 在有 overlay 时必须回 C#（胶囊躲避、卡片临时隐藏、指令框等待、过滤自有窗口）。如果新实现把这两条白名单改宽或统一走进程内，会出现"截图里出现自己的光晕/卡片""点击打在胶囊上""window list 里混进自己的分层窗口"这三类难查的 bug。
3. **Esc 是被"吞掉"的全局低级钩子，而且和输入框、注入事件互相耦合。** `WH_KEYBOARD_LL` 必须：过滤 `LLKHF_INJECTED`（否则自己的注入按键会自触发暂停）、在指令框聚焦时放行（否则无法在框里按 Esc）、返回 1 把 Esc 吃掉（否则 DSH 会当成"停止生成"）。同时 `user_input` 事件是"用户打字→暂停"的唯一输入源，节流 250 ms、只认非修饰键。搬这块代码时若漏掉任意一条，表现是"按 Esc 没反应 / 按 Esc 把对话停了 / 打字时 agent 把自己暂停死"。另有一个易漏点：`window_card` 之后 helper 崩溃会让 DSH 窗口永久卡在右下角卡片 —— 必须实现 exit 回调里的 `window_recover`（`lib/index.js:1892-1899`）。

### 9.5 建议的重写顺序（最小可行→完整）

1. `coords + keys + text + target`（纯函数，可单测）→ 2. helper 协议（先只做 `ping/displays/screenshot/cursor/move/click/keys/type`）→ 3. `Computer.run()` 与 `screenshot/settle` 预算 → 4. `access + prompt` 与 4 个基础工具（`computer`/`screenshot`/`open_application`/`request_access`）→ 5. overlay（光晕 + 胶囊 + Esc 钩子）→ 6. `computer_batch + target/until + 语义 act` → 7. `ui_elements/clipboard/windows/switch_display` → 8. `skills + sessions + routes + 设置页` → 9. `pet 卡片 + koffi 加速 + 截图缓存清理`。

---

## 附：本次分析用到的源位置速查

| 主题 | 位置 |
|---|---|
| 工具定义 | `lib/index.js:9294-9902`（`actionProperties` + 10 个 `defineTool`） |
| `ACTIONS` / `MUTATING` / `KEYBOARD` / 常量 | `lib/index.js:748-805` |
| `Computer` 全类 | `lib/index.js:809-1660` |
| access 全量 | `lib/index.js:14-193` |
| target 匹配 | `lib/index.js:540-686` |
| `HelperClient`（编译/spawn/SAC） | `lib/index.js:1662-1946` |
| `NativeHelper`（koffi 分流） | `lib/index.js:1971-2127` |
| `OverlayController` | `lib/index.js:2129-2611` |
| `promptText` | `lib/index.js:2613-2635` |
| `SkillStore` | `lib/index.js:2637-2837` |
| `DEFAULTS` / `resolveConfig` | `lib/index.js:2839-2892` |
| `effort` | `lib/index.js:2894-2963` |
| routes | `lib/index.js:2965-3193` |
| `ScreenshotCache` | `lib/index.js:3195-3435` |
| `SessionGate` | `lib/index.js:3436-3520` |
| `Config` + `apply` | `lib/index.js:9904-10345` |
| C# 命令表 | `helper/CuHelper.cs:271-332` |
| C# 协议主循环 | `helper/CuHelper.cs:190-267` |
| C# `Settle` / `Capture` | `helper/CuHelper.cs:429-560` |
| C# `CardLayer` / `Windows.Card` | `helper/CuHelper.cs:987-1115` / `:1616-1674` |
| C# `Uia.Act` / `Uia.Text` | `helper/CuHelper.cs:2023-2067` / `:2343-2420` |
| C# `LayeredForm` / `Overlay` / `DrawGlow` | `helper/CuHelper.cs:2491-2571` / `:2622-3142` |
| C# Esc 钩子 | `helper/CuHelper.cs:3532-3578` |
| koffi worker | `lib/native-worker.js:1-728` |
| 客户端 slots | `lib/client.js:1581-1607`（apply）、`:340-432`（胶囊）、技能卡/设置页在 `~1200-1580` |
