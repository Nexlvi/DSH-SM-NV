# 合并决策记录（cvc × dsh-computer-use → dsh-computer-control）

写这份文档是为了回答三个问题：**哪些能力进了新插件、哪些被故意丢掉、为什么用现在的架构。**

## 1. 两边的真实差异（实测，不是宣传语）

| 维度 | cvc（本机 MCP） | dsh-computer-use | 新插件取谁 |
| --- | --- | --- | --- |
| 指针注入 | UIA pattern → MSAA → 窗口消息，**物理光标不动、不抢前台** | `SendInput` + `SetCursorPos`，真的动鼠标 | **cvc**（`mode:"physical"` 才用真鼠标，保留逃生口） |
| 坐标语义 | 模型必须自己乘 `scale_x/scale_y`（事故高发） | 插件内部换算 | **合**：模型给截图像素，插件换算并保留溯源 |
| 动作后验证 | 帧差分 `changed_percent`（但 act 结果丢字段） | 截图去重 + 自动截图 | **cvc 的差分 + 会话级去重** |
| 元素寻址 | `element` 路径 / `name`，能点被遮挡控件 | 语义 `target`（按名字找控件） | **合**：`element` + `target` 同义，都落到 UIA |
| 授权 | 按应用 allow/deny + 硬拒绝表（DSH/密码管理器/UAC） | 按应用 grant + DSH 审批弹窗 | **cvc 的策略文件 + 新工具面暴露 `access`**（审批弹窗留 v2） |
| 操控可见性 | 只有合成指针的蓝环 | 每屏橙色光晕 + 迷你卡片 | **光晕（原生重做），卡片丢弃** |
| 中断 | 批次内有 500 单位鼠标/点击/Esc 守卫；空闲时无 | 全局 Esc（吞键）+ 卡片停止 | **合**：批次内守卫 + HUD 的全局 Esc 写同一把闩锁 |
| 应用知识 | 无 | 10 个应用的快捷键笔记 | **保留**，改为首次进入某应用时附一段 |
| 托盘/后台应用、剪贴板工具、窗口管理（最小化/平铺） | 无 | 有 | **v1 丢弃**（`run` + `activate` + 系统快捷键够用） |
| 会话级开关、设置页、思考卡片 | 无 | 有（客户端半） | **v2** |

## 2. 冲突与裁决

1. **两个全局 Esc 钩子会打架**：先装的吞掉按键，后装的就收不到。裁决：新插件是唯一的钩子持有者（HUD 进程），computer-use 在验证通过后停用。
2. **两个叠加层**：computer-use 的光晕在它自己的 C# 助手进程里。裁决：不用它的；新插件写自己的 `hud.ps1`（同一台机器上 `vcursor.ps1` 已验证的分层窗口技术），并设 `WDA_EXCLUDEFROMCAPTURE` 让光晕**不进任何截图**（否则模型会被自己的叠加层污染帧差分）。
3. **两套坐标语义**：cvc 要屏幕像素，computer-use 要截图像素。裁决：对模型只有一种（截图像素），换算在插件层一次做完；引擎层的 `captureId` 溯源仍然生效。
4. **两套授权**：cvc 的 `policy.json` 已经和 `input.ps1`/`act.ps1` 打通。裁决：不重造，工具面只暴露 `access`，审批弹窗（DSH approval 服务）留 v2。
5. **工具命名**：computer-use 已占 `computer`/`computer_batch`/`ui_elements`…；cvc 的 MCP 工具是 `mcp__cvc__*`。裁决：新面用 `desktop` / `desktop_read` / `desktop_session`，三个名字互不冲突，且一眼能分清"动手 / 看数据 / 管会话"。

## 3. 顺手修掉的 cvc 缺陷（vendored 副本上）

1. `act` 的 step 结果白名单丢字段 → 补 `gettext.text/via`、`setvalue.value`、`activate.is_foreground`、`focus.focused` 等。**"读回来验收"的判据必须在结果里**。
2. `act.ps1` 的 `Fail()` 在 step 循环里 `exit 2` 且不产出 JSON → 改为先输出 `{ok:false, results:[…]}` 再退出，整批结果不再丢。
3. 两种"停"（闩锁拒绝 vs 本批次被抢）形状不同 → 在 `engine.mjs` 归一化成 `interrupted` / `userTookOver` / `interrupt{reason,latched,session,file}`。
4. **授权闸门原本不是安全边界**：只有元素寻址的 4 个动词受检，`text`/`key`/坐标点击/`activate`/`run` 全都不查（实测未授权 notepad 上 `text` 成功）。补丁 #5 / #6 把闸门加到每一种注入动词，并给 `run` 加了启动前的硬拒绝表。
5. **`target`/`element` 必须自带窗口句柄**，于是"先 activate 再点控件"在同一批里必失败（句柄是批次开始时的）。补丁 #7 改为在注入瞬间回落到前台窗口。

细节与回灌正本的建议 patch：`docs/research/vendored-patches.md`。

## 4. 架构

```
DSH Host
 └─ dsh-sm-nv (lib/index.js)
      ├─ 工具面（3 个工具）+ 会话状态 + 光晕/闩锁编排 + 应用笔记
      ├─ lib/engine.mjs  ──spawn──► engine/scripts/{act,capture,input,inspect,policy,vcursor}.ps1
      │                     └──────► engine/scripts/hud.ps1（常驻，named pipe dsh-cc-hud）
      └─ lib/skills.mjs（engine/skills/*.md）
```

- **不引入 node-gyp / C# 编译**：引擎仍是 PowerShell（这台机器上已经调通的那套），插件只重写 node 层。
- **不往命令行塞用户字符串**：含中文的参数一律走 UTF-8 文件（`-InFile`），这是 cvc 踩过的编码坑。
- **不共享源码树**：脚本以 vendored 副本进包（`npm run vendor` 从正本刷新），安装后不依赖 `Desktop\AGI\dsh-cvc` 是否还在。
- **状态只落两处**：`~/.dsh-cvc/policy.json`（授权，与旧 cvc 共用）和 `%LOCALAPPDATA%\dsh-computer-control\`（运行时、闩锁、截图）。

## 5. 验证清单（装好后逐条跑）

1. `node test/engine-smoke.mjs` — 引擎六个面逐个 PASS。
2. `powershell -File test/hud-smoke.ps1` — 光晕：不抢焦点、点击穿透、不进截图、Esc 写闩锁。
3. `node test/plugin-smoke.mjs` — 三个工具的 schema、坐标换算、批量分段、实机 sleep/截图/状态。
4. 新会话里让模型：打开记事本 → 输入 → 读回 → 关闭不保存，检查**用户鼠标没动**、前台窗口没变。
5. 手动按 Esc → 再让模型动一步，确认被拒绝且提示 resume；确认后 resume 恢复。
6. 光晕是否肉眼可见、是否只在操控期间出现、闲时是否退场。

结果记录在本文末尾（`## 6. 验证结果`）。

## 6. 验证结果

| 项目 | 结果 | 证据 |
| --- | --- | --- |
| 引擎六个面 | **30/31 PASS** | `node test/engine-smoke.mjs`。唯一 FAIL 是「未授权应用被拒」这一项：我在跑测试前已把 notepad 加进 allow，测试前提自破，不是缺陷；随后单独做了拒绝/放行对照（见下） |
| 光晕 / Esc / 不进截图 | **19/19 PASS** | `powershell -File test/hud-smoke.ps1`。关键三条：`GetWindowDisplayAffinity=17 (0x11)`；隐藏 vs 工作中的屏幕像素差 `dR≈-7, chroma≈0.01`，而 `-ExposeToCapture` 对照组 `chroma=11.67` —— 说明≈0 是排除生效，不是"什么都没画"；点击穿透 6 点命中 0；前台 hwnd 前后不变 |
| 插件三工具 | **15/15 PASS** | `node test/plugin-smoke.mjs` |
| 语义寻址 | **6/6 PASS + 1 有意的 SKIP** | `node test/target-smoke.mjs`：自己开记事本（不碰已有窗口）→ `activate handle` → 同批 `click target:"文件"` → `uia-invoke`（0.7s）；SKIP 的那条是"测试结束后关掉自己开的窗口"——Windows 11 记事本会恢复未保存缓冲，丢弃是用户的决定，所以故意留着 |
| 授权闸门 | **通过** | 未授权 notepad 上 `text` 被拒（消息点名 `notepad.exe`，reason=`deny-list`）；notepad 关闭后前台回落到 DSH，`key N` 被拒（`deepseek harness.exe` 硬拒绝）；授权后 `text` 成功 |
| DSH 内闭环 | **通过** | `desktop`：`run`+`text`+`key`+`text` → `changed 22.75%` + 截图附件 + 记事本应用笔记；`desktop_read windows/tree`；`desktop_session status/stop`；HUD `working → idle`、`guard=armed → off` |
| 真人按 Esc | **未验证** | 守卫按设计过滤 `LLKHF_INJECTED`，自动化按键造不出来。HUD 侧用模拟路径验证过：写出的闩锁正好 5 个键、`reason=physical_escape`、无 BOM、`session` 已净化 |
| 插件页图标/文案渲染 | **未验证** | 唯一可靠的检查方式是驱动 DSH 自己的界面，而 DSH 在永不接受列表里（这是对的） |

**运行期开销**（实测，本机 12 核）：`probe` 0.7~0.95s，`screenshot` 0.8~1.5s，`windows` 0.6s，`act` 固定开销 ≈1.8s（PowerShell 冷启动 + `Add-Type` 编译），所以**一个批次塞多步**才划算；HUD `working` 与 `idle` 的 CPU 都是 0%。

**测试留下的状态**：`~/.dsh-cvc/policy.json` 里多了 `notepad.exe`（授权）与 `vmware.exe`（此前就有）；记事本里有一个被测试文本改过的未保存标签页，插件没有保存也没有关闭它。

## 7. 旧入口停用记录（2026-12-12）

用 `plugin_manager set_plugin enabled:false` 停用了两条旧入口，profile `desktop` 的 `cordis.patch.yml` 末尾已写入：

```yaml
- id: copylee-computer-use
  disabled: true
- id: mcp-computer-vision-control
  disabled: true
```

**运行时核对**（不是只看文件）：`list_plugins` 里两行都是 `enabled: false, fiberPhase: null`；
`cordis_inspect_query` `Tool.listTools` 的实时清单里 `mcp__cvc__*` 出现 0 次、`computer_batch/open_application/ui_elements/request_access` 出现 0 次，
`desktop` / `desktop_read` / `desktop_session` 各出现 1 次 —— 工具面只剩一套。

**遗留一个孤儿进程**：`node.exe ... dsh-cvc/mcp-server/server.mjs`（约 60 MB，0.05 s CPU）。
杀掉会立刻被 MCP 客户端的 `reconnect.enabled: true` 监督循环重新拉起（实测连杀三次、三次 10 s 内复活）。
它不再对外暴露任何工具，唯一的清法是**重启一次 DSH**——重启后该行使 `disabled: true`，不会再 spawn。

## 8. v0.2.0：融合 Codex 桌面版 26.1215.41732 的交互契约（2026-12-22）

逆向对象是本机 `%LOCALAPPDATA%\OpenAI\Codex` 的 `cua_repl`（`@oai/cua` 0.2.10 tinyskyAlt + `@oai/sky` 0.8.8 + Swift helper），
完整证据与逐条适配见 [`CODEX-REVERSE.md`](CODEX-REVERSE.md)。本次不是搬运它的功能面（浏览器 lane / OCR / 隐藏桌面等仍未做），
而是把它最值钱的那层**状态契约**嫁接到融合版已有的引擎上：

- `desktop_read state` = Codex 的 `getApp/getScreenshot/getAXState` 合成一拍：窗口绑定、截图、可选 AX 树、`focused_element`/`selected_text`；
- 每次观察签发 `observation_id`，坐标/element 步骤必须引用且必须最新，旧 id/旧 element/无帧 AX/遮挡窗口坐标全部在注入前拒绝；
- 动作后自动刷新的新观察；`return_state:true` 支持"动作+AX 刷新"同调用；无可信结果时 `OUTCOME_UNKNOWN` 不盲重试；
- 安全侧取 Codex Windows 规则中可本地落地的两条：Win/Meta 组合键硬拦（`blockSystemKeys`，可关），密码框 `IsPassword` 永不代填（补丁 #9）。

验证：`test/codex-contract-smoke.mjs` 34/34、`test/plugin-smoke.mjs` 15/15、`test/target-smoke.mjs` 6/6 + 1 有意 SKIP；
实机记事本遮挡窗口按 `observation_id + element` 点菜单成功（`uia-invoke`），随后旧观察坐标被拒。
