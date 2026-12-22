/**
 * App notes: the per-application hints the model receives when it starts
 * working inside a well-known Windows app. Notes are Markdown files vendored
 * from `@copylee/dsh-computer-use` (MIT) into `engine/skills/`.
 *
 * Matching is best-effort and title/class based; the authoritative path is the
 * explicit `desktop_session { action: "skill", app: "notepad" }` lookup.
 *
 * @module dsh-computer-control/skills
 */
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'

/** Friendly aliases (English and Chinese) → note id. */
const ALIASES = new Map(Object.entries({
  notepad: 'notepad',
  '记事本': 'notepad',
  word: 'word',
  '文档': 'word',
  winword: 'word',
  excel: 'excel',
  '表格': 'excel',
  '工作簿': 'excel',
  powerpoint: 'powerpoint',
  ppt: 'powerpoint',
  '演示文稿': 'powerpoint',
  chrome: 'chrome',
  '谷歌浏览器': 'chrome',
  browser: 'chrome',
  explorer: 'explorer',
  '资源管理器': 'explorer',
  '文件资源管理器': 'explorer',
  typora: 'typora',
  obsidian: 'obsidian',
  qq: 'qq',
  weixin: 'weixin',
  wechat: 'weixin',
  '微信': 'weixin',
}))

/** Window class or title fragments → note id. Checked in order. */
const WINDOW_RULES = [
  [/^(Notepad|RichEditD2DPT)$/i, 'notepad'],
  [/^CabinetWClass$|^ExploreWClass$/, 'explorer'],
  [/^Excel\./i, 'excel'],
  [/^OpusApp$/i, 'word'],
  [/^PPTFrameClass$|^screenClass$/i, 'powerpoint'],
  [/记事本|Notepad/i, 'notepad'],
  [/\.xlsx|\.xlsm|Excel/i, 'excel'],
  [/(\.docx?|\.docm|Word)/i, 'word'],
  [/\.pptx?|PowerPoint/i, 'powerpoint'],
  [/Typora/i, 'typora'],
  [/Obsidian/i, 'obsidian'],
  [/微信|WeChat/i, 'weixin'],
  [/^\s*QQ|腾讯QQ/i, 'qq'],
  // Chrome and every Electron app share Chrome_WidgetWin_1, so match the
  // window title instead: the harness's own window must never get a note.
  [/- Google Chrome\b/i, 'chrome'],
]

/** Windows that must never be treated as an app to advise about. */
const SKIP = [/DeepSeek Harness/i, /^dsh\b/i]

const cache = new Map()

/**
 * @param {string} id note id
 * @returns {Promise<string|undefined>}
 */
export async function noteText(id, dir) {
  if (!id || !dir) return undefined
  const cached = cache.get(id)
  if (cached !== undefined) return cached
  try {
    const text = await readFile(join(dir, `${id}.md`), 'utf8')
    cache.set(id, text)
    return text
  } catch {
    cache.set(id, undefined)
    return undefined
  }
}

/**
 * Resolve a user-supplied app name to a note id.
 * @param {string} app
 * @returns {string|undefined}
 */
export function resolveApp(app) {
  if (!app) return undefined
  const key = String(app).trim().toLowerCase().replace(/\.exe$/, '')
  if (ALIASES.has(key)) return ALIASES.get(key)
  if (ALIASES.has(String(app).trim())) return ALIASES.get(String(app).trim())
  // Any note id is also a name.
  return /^[a-z0-9-]+$/.test(key) ? key : undefined
}

/**
 * Guess the note for a window from its class and title.
 * @param {{class?:string,title?:string}} win
 * @returns {string|undefined}
 */
export function matchWindow(win) {
  if (!win) return undefined
  const cls = win.class ?? ''
  const title = win.title ?? ''
  if (title && SKIP.some((re) => re.test(title))) return undefined
  for (const [re, id] of WINDOW_RULES) {
    if (cls && re.test(cls)) return id
  }
  for (const [re, id] of WINDOW_RULES) {
    if (title && re.test(title)) return id
  }
  return undefined
}

/**
 * Note ids this plugin ships, for `desktop_session action:"skill"` listings.
 * @returns {string[]}
 */
export function knownApps() {
  return [...new Set(WINDOW_RULES.map(([, id]) => id))].sort()
}
