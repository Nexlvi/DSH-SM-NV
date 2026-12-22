/**
 * Desktop engine bridge: spawns the vendored PowerShell scripts and turns their
 * stdout JSON into typed objects. No MCP layer, no Win32 in node.
 *
 * Source of truth for behavior: upstream `dsh-cvc/mcp-server/server.mjs`
 * (read-only reference) and `docs/research/cvc-engine-contract.md`.
 * Scripts under `engine/scripts/` are vendored copies of
 * `dsh-cvc/scripts/*.ps1` plus the plugin's own
 * `hud.ps1`; `npm run vendor` refreshes the copies, so local edits to them must
 * be recorded in `docs/research/vendored-patches.md`.
 *
 * INVARIANT: user-controlled strings never go on a PowerShell command line
 * (Chinese turns into mojibake). Write a UTF-8 file and pass `-InFile`.
 * `act()` is the only place a step body is accepted, and it always goes through a
 * file. `focusWindow({title})` resolves a NON-ASCII title to a handle first (see
 * `resolveTitleToHandle`) so a Chinese window title never rides the argv.
 *
 * @module dsh-computer-control/engine
 */

import { spawn } from 'node:child_process'
import { createConnection } from 'node:net'
import {
  existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync,
} from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { tmpdir } from 'node:os'

/** @typedef {{x:number,y:number,width:number,height:number}} Rect */
/** @typedef {{scale_x:number,scale_y:number,mode:string}} CoordinateMapping */

// ---------------------------------------------------------------------------
// paths
// ---------------------------------------------------------------------------

const HERE = dirname(fileURLToPath(import.meta.url))
const ROOT = resolve(HERE, '..')
const SCRIPTS = join(ROOT, 'engine', 'scripts')
const PS = {
  capture: join(SCRIPTS, 'capture.ps1'),
  inspect: join(SCRIPTS, 'inspect.ps1'),
  input: join(SCRIPTS, 'input.ps1'),
  act: join(SCRIPTS, 'act.ps1'),
  policy: join(SCRIPTS, 'policy.ps1'),
  hud: join(SCRIPTS, 'hud.ps1'),
}

// Runtime state must not live inside the plugin package: an installed bundle can
// be read-only, and the package directory is shared between profiles.
const STATE_DIR = join(process.env.LOCALAPPDATA || tmpdir(), 'dsh-computer-control')
const INSTANCE_ID = String(process.env.DSH_CC_INSTANCE || process.pid).replace(/[^A-Za-z0-9._-]/g, '_')
const RUNTIME_DIR = join(STATE_DIR, 'runtime-' + INSTANCE_ID)
const INTERRUPT_DIR = join(STATE_DIR, 'interrupts')

// capture.ps1 hardcodes its observation record next to itself
// (`$PSScriptRoot\..\runtime\_last-observation.json`), so this path is NOT ours to
// choose. input.ps1 resolves the same default, which is why provenance works
// without passing -ObservationFile. See vendored-patches.md ("known constraints").
const OBSERVATION_FILE = join(ROOT, 'engine', 'runtime', '_last-observation.json')

const HUD_PIPE = 'dsh-cc-hud'

// Prefer the absolute path: the harness scrubs the child environment, so a bare
// `powershell.exe` depends on an inherited PATH we do not control.
const PS_ABS = join(
  process.env.SystemRoot || 'C:\\Windows',
  'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe',
)
const POWERSHELL = existsSync(PS_ABS) ? PS_ABS : 'powershell.exe'

// Timeouts mirror server.mjs so behavior does not drift from the reference.
const TIMEOUT = {
  screenshot: 30000,
  windows: 30000,
  inspect: 40000,
  focus: 30000,
  cursor: 20000,
  policy: 20000,
}

const POINTER_VERBS = new Set(['move', 'click', 'drag', 'scroll'])
const ACT_VERBS = new Set([
  'move', 'click', 'drag', 'scroll', 'text', 'key', 'activate', 'run', 'sleep',
  'capture', 'setvalue', 'gettext', 'focus',
])

/** @type {Set<import('node:child_process').ChildProcess>} */
const children = new Set()

// ---------------------------------------------------------------------------
// small helpers
// ---------------------------------------------------------------------------

const round4 = (n) => Math.round(n * 10000) / 10000

function ensureRuntime() {
  if (!existsSync(RUNTIME_DIR)) mkdirSync(RUNTIME_DIR, { recursive: true })
  if (!existsSync(INTERRUPT_DIR)) mkdirSync(INTERRUPT_DIR, { recursive: true })
}

/** Mirror of act.ps1's `Get-InterruptPath` sanitizer, so both sides hit one file. */
function safeSessionKey(key) {
  const k = String(key === undefined || key === null ? '' : key)
  const safe = k.replace(/[^A-Za-z0-9._-]/g, '_')
  return safe.length === 0 ? 'default' : safe
}

function interruptPath(sessionKey) {
  return join(INTERRUPT_DIR, safeSessionKey(sessionKey) + '.json')
}

/** Same lossy rule server.mjs uses: last line that looks like a JSON object wins. */
function extractJson(stdout) {
  let json = null
  for (const line of String(stdout).split(/\r?\n/)) {
    const t = line.trim()
    if (t.startsWith('{') && t.endsWith('}')) {
      try { json = JSON.parse(t) } catch { /* keep the previous one */ }
    }
  }
  return json
}

/** Mirror of server.mjs `jsonArgs`: false/null/undefined are omitted, true is a switch. */
function jsonArgs(pairs) {
  const args = []
  for (const [k, v] of pairs) {
    if (v === undefined || v === null) continue
    if (typeof v === 'boolean') { if (v) args.push('-' + k); continue }
    args.push('-' + k, String(v))
  }
  return args
}

function tail(text, n = 1200) {
  const s = String(text || '').trim()
  return s.length > n ? s.slice(-n) : s
}

function errText(r) {
  const stderr = tail(r.stderr)
  if (stderr) return stderr
  return 'exit ' + r.code + ' with no diagnostic'
}

/**
 * Run a sibling script. Never writes to stdout; resolves with the parsed JSON or a
 * diagnostic. `code: -1` is the module's "no process result" sentinel, matching
 * server.mjs (timeout or spawn failure).
 */
function runPS(script, args, timeoutMs) {
  return new Promise((resolvePromise) => {
    if (!existsSync(script)) {
      resolvePromise({ code: -2, stdout: '', stderr: 'script missing: ' + script, json: null })
      return
    }
    let child
    try {
      child = spawn(POWERSHELL, [
        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', script, ...args,
      ], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] })
    } catch (e) {
      resolvePromise({ code: -1, stdout: '', stderr: 'spawn failed: ' + e.message, json: null })
      return
    }
    children.add(child)
    let out = ''
    let err = ''
    let done = false
    const finish = (v) => {
      if (done) return
      done = true
      clearTimeout(timer)
      children.delete(child)
      resolvePromise(v)
    }
    const timer = setTimeout(() => {
      try { child.kill() } catch { /* already gone */ }
      finish({ code: -1, stdout: out, stderr: err + '\n[timeout after ' + timeoutMs + 'ms]', json: null })
    }, timeoutMs)

    child.stdout.on('data', (d) => { out += d.toString('utf8') })
    child.stderr.on('data', (d) => { err += d.toString('utf8') })
    child.on('error', (e) => finish({ code: -1, stdout: out, stderr: err + '\nspawn failed: ' + e.message, json: null }))
    child.on('close', (code) => finish({ code, stdout: out, stderr: err, json: extractJson(out) }))
  })
}

// ---------------------------------------------------------------------------
// public API
// ---------------------------------------------------------------------------

/**
 * Resolved paths and runtime facts. Cheap, synchronous, no child process.
 * @returns {{root:string, scriptsDir:string, runtimeDir:string, interruptDir:string, node:string, powershell:string}}
 */
export function engineInfo() {
  return {
    root: ROOT,
    scriptsDir: SCRIPTS,
    runtimeDir: RUNTIME_DIR,
    interruptDir: INTERRUPT_DIR,
    node: process.execPath,
    powershell: POWERSHELL,
    // extras (not in the stub typedef, harmless to callers that ignore them)
    stateDir: STATE_DIR,
    observationFile: OBSERVATION_FILE,
    hudScript: PS.hud,
    hudPipe: HUD_PIPE,
    instanceId: INSTANCE_ID,
  }
}

/**
 * Liveness probe that must not touch the desktop: read the cursor position.
 * @returns {Promise<{ok:boolean, cursor?:{x:number,y:number}, error?:string}>}
 */
export async function probe() {
  const r = await runPS(PS.input, ['-Action', 'cursor'], TIMEOUT.cursor)
  if (!r.json) return { ok: false, error: 'cursor read failed: ' + errText(r) }
  if (r.json.ok !== true) return { ok: false, error: String(r.json.error || 'cursor read returned ok:false') }
  const c = r.json.cursor || {}
  if (typeof c.x !== 'number' || typeof c.y !== 'number') {
    return { ok: false, error: 'cursor read returned no coordinates' }
  }
  return { ok: true, cursor: { x: c.x, y: c.y } }
}

/**
 * Build the module-level screenshot result from a capture.ps1 payload.
 * The scale factors are derived here rather than trusted from the script, so the
 * same arithmetic the MCP layer did (`server.mjs withCoordinateMapping`) is
 * available to plugin callers.
 */
function shotFromCapture(json, changedPercent, scope) {
  const cap = json.captured_rect || {}
  const out = json.output_size || {}
  const w = out.width || cap.width || 0
  const h = out.height || cap.height || 0
  const shot = {
    imagePath: json.file,
    width: w,
    height: h,
    capturedRect: { x: cap.left || 0, y: cap.top || 0, width: cap.width || w, height: cap.height || h },
    coordinateMapping: {
      scale_x: w ? round4((cap.width || w) / w) : 1,
      scale_y: h ? round4((cap.height || h) / h) : 1,
      mode: String(json.mode || 'full'),
      previewSize: { width: w, height: h },
      screenSize: { width: cap.width || w, height: cap.height || h },
      formula: 'screen_x = capturedRect.x + image_x * scale_x ; screen_y = capturedRect.y + image_y * scale_y',
    },
    captureId: String(json.capture_id || ''),
    changedPercent: typeof changedPercent === 'number' ? changedPercent : null,
    scope: scope || String(json.mode || 'full'),
    pixelSource: json.pixel_source,
  }
  // Codex-CUA-style per-window observation metadata (vendored capture.ps1
  // already supports Mode=window; these fields let the plugin refuse to treat
  // an occluded PrintWindow frame as live screen pixels).
  if (json.mode === 'window') {
    if (json.window_handle !== undefined && json.window_handle !== null) {
      shot.windowHandle = '0x' + Number(json.window_handle).toString(16).toUpperCase()
    }
    if (json.window_title !== undefined) shot.windowTitle = String(json.window_title ?? '')
    if (typeof json.window_occluded === 'boolean') shot.windowOccluded = json.window_occluded
    if (typeof json.window_cloaked === 'boolean') shot.windowCloaked = json.window_cloaked
    if (json.capture_warning) shot.captureWarning = String(json.capture_warning)
  }
  return shot
}

// ---------------------------------------------------------------------------
// frame-diff + foreground
// ---------------------------------------------------------------------------

/**
 * Previous 32x32 signature per capture scope. A capture scope is
 * `mode:geometry:scale`, so a region grab never diffs against a full-screen one.
 * @type {Map<string, Buffer>}
 */
const shotBaseline = new Map()

/**
 * Normalize the provider's foreground snapshot into the public shape.
 * `handle` is a 0x-prefixed hex string because that is what `input.ps1 -Hwnd`
 * accepts, so a caller can feed it straight back into `act()`.
 */
function normalizeForeground(fg) {
  if (!fg || typeof fg !== 'object') return undefined
  let handle
  if (typeof fg.handle === 'string' && fg.handle) handle = fg.handle
  else if (typeof fg.handle_decimal === 'number') {
    handle = '0x' + fg.handle_decimal.toString(16).toUpperCase().padStart(8, '0')
  }
  if (!handle) return undefined
  const out = {
    handle,
    class: String(fg.class === undefined || fg.class === null ? '' : fg.class),
    title: String(fg.title === undefined || fg.title === null ? '' : fg.title),
    pid: Number(fg.pid) || 0,
  }
  if (typeof fg.handle_decimal === 'number') out.handleDecimal = fg.handle_decimal
  return out
}

/**
 * Same arithmetic as act.ps1's Compare-FrameSignatures: 32x32 grid, per-cell
 * `(|dR|+|dG|+|dB|)/3` integer division, a cell counts as changed above 24.
 * @returns {{changedPercent:number, changedBBox?:{x:number,y:number,width:number,height:number}}|null}
 */
function diffSignature(key, sig) {
  if (!sig || !sig.file) return null
  let buf
  try { buf = readFileSync(sig.file) } catch { return null }
  const grid = Number(sig.grid) || 32
  const cells = grid * grid
  if (buf.length !== cells * 3) return null
  const prev = shotBaseline.get(key)
  shotBaseline.set(key, buf)
  if (!prev || prev.length !== buf.length) return null // first frame of this scope

  let changed = 0
  let minX = grid; let minY = grid; let maxX = -1; let maxY = -1
  for (let i = 0; i < cells; i++) {
    const o = i * 3
    const d = Math.trunc((
      Math.abs(prev[o] - buf[o]) +
      Math.abs(prev[o + 1] - buf[o + 1]) +
      Math.abs(prev[o + 2] - buf[o + 2])
    ) / 3)
    if (d > 24) {
      changed++
      const x = i % grid
      const y = (i - x) / grid
      if (x < minX) minX = x
      if (y < minY) minY = y
      if (x > maxX) maxX = x
      if (y > maxY) maxY = y
    }
  }
  const out = { changedPercent: Math.round((100 * changed / cells) * 100) / 100 }
  if (maxX >= 0) {
    const sx = (Number(sig.width) || 0) / grid
    const sy = (Number(sig.height) || 0) / grid
    out.changedBBox = {
      x: Math.floor(minX * sx),
      y: Math.floor(minY * sy),
      width: Math.ceil((maxX - minX + 1) * sx),
      height: Math.ceil((maxY - minY + 1) * sy),
    }
  }
  return out
}

/** Build a public screenshot result from a capture.ps1 payload (diff + foreground). */
function finishShot(json, scopeKey, o) {
  const shot = shotFromCapture(json, null, String(json.mode || 'full'))
  const fg = normalizeForeground(json.foreground)
  if (fg) shot.foreground = fg
  const diff = diffSignature(scopeKey, json.signature)
  // changedPercent is measured against the previous frame of the same scope;
  // the first frame of a scope has nothing to compare against and reports null.
  shot.changedPercent = diff ? diff.changedPercent : null
  if (diff && diff.changedBBox) shot.changedBBox = diff.changedBBox
  return withOptionalImage(shot, o)
}

/** One cheap 2%-scale pass just to learn the real desktop size (never assume it). */
async function probeDesktopSize() {
  ensureRuntime()
  const out = join(RUNTIME_DIR, 'probe-size.png')
  const r = await runPS(PS.capture, jsonArgs([
    ['Mode', 'full'], ['Scale', 0.02], ['Out', out],
  ]), TIMEOUT.screenshot)
  if (!r.json || !r.json.captured_rect) return null
  const cap = r.json.captured_rect
  return { width: cap.width, height: cap.height }
}

/**
 * Capture a screenshot to a PNG file.
 *
 * Every capture path goes through `capture.ps1`, which (in the vendored copy) also
 * writes a 32x32 signature next to the PNG; `changedPercent` is computed here in
 * node from the previous signature of the same scope, using the same grid and
 * threshold as `act.ps1`'s own diff. The first frame of a scope has no baseline and
 * reports `changedPercent: null`; every later one is a number.
 *
 * `foreground` is captured best-effort at frame time; it is omitted rather than
 * guessed when the provider cannot supply it.
 *
 * @param {{detail?:'high'|'low', region?:[number,number,number,number], force?:boolean,
 *          maxLongEdge?:number, includeImage?:boolean}} [opts]
 * @returns {Promise<{imagePath:string, width:number, height:number,
 *   capturedRect:Rect, coordinateMapping:CoordinateMapping, captureId:string,
 *   changedPercent:number|null, scope:string}>}
 */
export async function screenshot(opts) {
  const o = opts || {}
  ensureRuntime()

  const wantMax = Number.isFinite(o.maxLongEdge) && o.maxLongEdge > 0 ? Number(o.maxLongEdge) : 0
  const region = Array.isArray(o.region) && o.region.length === 4
    ? o.region.map((n) => Math.round(Number(n) || 0))
    : null
  const lowDetail = o.detail === 'low'

  // Per-window capture (Codex CUA's get_window_state analogue). capture.ps1
  // already implements Mode=window with occlusion detection + PrintWindow
  // fallback; this branch only exposes it to the plugin layer.
  if (o.windowHandle !== undefined && o.windowHandle !== null && String(o.windowHandle) !== '') {
    const handle = String(o.windowHandle)
    let scale = lowDetail ? 0.5 : 1
    if (wantMax) {
      // Need the window's real size to honour maxLongEdge. windows() is one
      // cheap inspect.ps1 call; failure just falls back to the un-clamped scale.
      try {
        const canon = (v) => {
          const raw = String(v ?? '').trim().toLowerCase()
          try { return raw.startsWith('0x') || /^\d+$/.test(raw) ? '0x' + BigInt(raw).toString(16) : raw } catch { return raw }
        }
        const want = canon(handle)
        const found = (await windows()).windows.find((w) => canon(w.handle) === want)
        const longest = found ? Math.max(found.rect.width, found.rect.height) : 0
        if (longest > 0) scale = Math.min(scale, wantMax / longest)
      } catch { /* keep scale */ }
    }
    const out = join(RUNTIME_DIR, 'window.png')
    const r = await runPS(PS.capture, jsonArgs([
      ['Mode', 'window'], ['Handle', handle],
      ['ClientArea', o.clientArea === true],
      ['Scale', scale], ['Out', out],
    ]), TIMEOUT.screenshot)
    if (!r.json) throw new Error('screenshot(window): capture.ps1 produced no JSON (' + errText(r) + ')')
    if (r.json.ok !== true) throw new Error('screenshot(window): ' + String(r.json.error || 'capture failed'))
    return finishShot(r.json, 'window:' + handle.toLowerCase() + ':s' + round4(scale), o)
  }

  let scale = lowDetail ? 0.5 : 1
  if (region) {
    const [, , rw, rh] = region
    if (wantMax && rw > 0 && rh > 0) scale = Math.min(1, wantMax / Math.max(rw, rh))
    const out = join(RUNTIME_DIR, 'shot.png')
    const r = await runPS(PS.capture, jsonArgs([
      ['Mode', 'rect'], ['X', region[0]], ['Y', region[1]],
      ['Width', region[2]], ['Height', region[3]], ['Scale', scale], ['Out', out],
    ]), TIMEOUT.screenshot)
    if (!r.json) throw new Error('screenshot: capture.ps1 produced no JSON (' + errText(r) + ')')
    if (r.json.ok !== true) throw new Error('screenshot: ' + String(r.json.error || 'capture failed'))
    return finishShot(r.json, 'rect:' + region.join(',') + ':s' + scale, o)
  }

  if (lowDetail || wantMax) {
    if (wantMax) {
      const size = await probeDesktopSize()
      if (size && size.width > 0 && size.height > 0) {
        scale = Math.min(1, wantMax / Math.max(size.width, size.height))
      }
    }
    const out = join(RUNTIME_DIR, 'shot.png')
    const r = await runPS(PS.capture, jsonArgs([
      ['Mode', 'full'], ['Scale', scale], ['Out', out],
    ]), TIMEOUT.screenshot)
    if (!r.json) throw new Error('screenshot: capture.ps1 produced no JSON (' + errText(r) + ')')
    if (r.json.ok !== true) throw new Error('screenshot: ' + String(r.json.error || 'capture failed'))
    return finishShot(r.json, 'full:s' + scale, o)
  }

  // Plain full-screen grab at native scale.
  const out = join(RUNTIME_DIR, 'shot.png')
  const r = await runPS(PS.capture, jsonArgs([
    ['Mode', 'full'], ['Scale', 1], ['Out', out],
  ]), TIMEOUT.screenshot)
  if (!r.json) throw new Error('screenshot: capture.ps1 produced no JSON (' + errText(r) + ')')
  if (r.json.ok !== true) throw new Error('screenshot: ' + String(r.json.error || 'capture failed'))
  return finishShot(r.json, 'full:s1', o)
}

function withOptionalImage(result, o) {
  if (o.includeImage === true && result.imagePath && existsSync(result.imagePath)) {
    try {
      result.imageBase64 = readFileSync(result.imagePath).toString('base64')
      result.mimeType = 'image/png'
    } catch { /* the path is still returned */ }
  }
  return result
}

/**
 * @returns {Promise<{windows:Array<{handle:string,class:string,title:string,pid:number,
 *   rect:Rect,foreground?:boolean,minimized?:boolean}>, capturedAt:number}>}
 */
export async function windows() {
  const r = await runPS(PS.inspect, ['-Mode', 'tree', '-ListWindows'], TIMEOUT.windows)
  if (!r.json) throw new Error('windows: inspect.ps1 produced no JSON (' + errText(r) + ')')
  if (r.json.ok !== true) throw new Error('windows: ' + String(r.json.error || 'inspect failed'))
  const rows = Array.isArray(r.json.windows) ? r.json.windows : []
  return {
    windows: rows.map((w) => {
      const rect = w.rect || {}
      const out = {
        // The provider emits int64; the public shape is a string so callers can
        // pass it straight back into act({hwnd}) / inspectUi({handle}).
        handle: String(w.handle),
        class: String(w.class || ''),
        title: String(w.title || ''),
        pid: Number(w.pid) || 0,
        rect: {
          x: Number(rect.left) || 0,
          y: Number(rect.top) || 0,
          width: Number(rect.width) || 0,
          height: Number(rect.height) || 0,
        },
      }
      // The vendored provider does not report these; pass them through only if a
      // future provider starts to.
      if (typeof w.foreground === 'boolean') out.foreground = w.foreground
      if (typeof w.minimized === 'boolean') out.minimized = w.minimized
      return out
    }),
    capturedAt: Date.now(),
  }
}

/**
 * Foreground window snapshot (handle/class/title/pid). Codex CUA binds inputs
 * to a returned Window object; our equivalent is this snapshot's handle. Uses
 * the cheapest probe available (a 1x1 capture) and returns undefined when it
 * cannot be resolved — never a guessed handle.
 *
 * @returns {Promise<{handle:string,class:string,title:string,pid:number}|undefined>}
 */
export async function foreground() {
  return foregroundWindow()
}

/**
 * Cheap foreground-window lookup. A 1x1 rect capture carries capture.ps1's
 * `foreground` snapshot without copying the screen, which is the cheapest correct
 * way to ask "which window is in front" (there is no dedicated probe script).
 */
async function foregroundWindow() {
  ensureRuntime()
  const out = join(RUNTIME_DIR, 'fg-probe.png')
  const r = await runPS(PS.capture, jsonArgs([
    ['Mode', 'rect'], ['X', 0], ['Y', 0], ['Width', 1], ['Height', 1],
    ['Scale', 1], ['Out', out],
  ]), TIMEOUT.screenshot)
  if (r.json && r.json.foreground) return normalizeForeground(r.json.foreground)
  return undefined
}

/**
 * UI Automation inspection.
 *
 * `mode:'tree'` without a handle inspects the FOREGROUND window (resolved with a
 * 1x1 capture). `inspect.ps1` itself demands -Title or -Handle, and the common
 * "what is in front of me" call should not need one.
 *
 * @param {{mode:'tree'|'point'|'cursor', handle?:string, x?:number, y?:number,
 *          depth?:number, max?:number, actionableOnly?:boolean, withPatterns?:boolean,
 *          format?:'json'|'compact'}} opts
 * @returns {Promise<object>} provider output, unchanged
 */
export async function inspectUi(opts) {
  const o = opts || {}
  const mode = o.mode || 'tree'

  // 'cursor' is not an inspect.ps1 mode; it reads the physical pointer through
  // input.ps1 and is here so a caller can decide tree-vs-point in one place.
  if (mode === 'cursor') {
    const r = await runPS(PS.input, ['-Action', 'cursor'], TIMEOUT.cursor)
    if (!r.json) throw new Error('inspectUi: cursor read failed (' + errText(r) + ')')
    return r.json
  }

  let handle = o.handle ? String(o.handle) : undefined
  if (mode === 'tree' && !handle) {
    const fg = await foregroundWindow()
    if (!fg) throw new Error('inspectUi: tree mode needs a handle (no foreground window could be resolved)')
    handle = fg.handle
  }
  const args = jsonArgs([
    ['Mode', mode], ['Handle', handle],
    ['Depth', o.depth], ['Max', o.max],
    ['ActionableOnly', o.actionableOnly === true],
    ['Format', o.format], ['WithPatterns', o.withPatterns === true],
    ['X', o.x], ['Y', o.y],
  ])
  const r = await runPS(PS.inspect, args, TIMEOUT.inspect)
  if (!r.json) throw new Error('inspectUi: inspect.ps1 produced no JSON (' + errText(r) + ')')
  return r.json
}

/** Shared act.ps1 invocation. Returns the raw process result plus the step count. */
async function runActBatch(preparedSteps, { guard, capture, sessionKey, budgetMs, clearInterrupt, requireGuard, allowUnguarded, noFailsafe }) {
  ensureRuntime()
  const stepFile = join(RUNTIME_DIR, 'steps.json')
  writeFileSync(stepFile, JSON.stringify(preparedSteps), 'utf8')

  const args = [
    '-InFile', stepFile,
    '-OutDir', RUNTIME_DIR,
    '-Capture', capture || 'after',
    '-SessionKey', String(sessionKey || 'default'),
    '-InterruptDir', INTERRUPT_DIR,
  ]
  if (guard === false) args.push('-NoUserActivityWatch')
  if (clearInterrupt === true) args.push('-ClearInterrupt')
  if (requireGuard === true) args.push('-RequireGuard')
  if (allowUnguarded === true) args.push('-AllowUnguarded')
  if (noFailsafe === true) args.push('-NoFailsafe')
  if (Number.isFinite(budgetMs) && budgetMs > 0) args.push('-BudgetMs', String(Math.round(budgetMs)))

  const n = preparedSteps.length
  const base = Math.min(60000 + n * 2000, 180000)
  // A caller-supplied budget may legitimately outlive the default formula.
  const timeout = Number.isFinite(budgetMs) && budgetMs > 0 ? Math.max(base, Math.round(budgetMs) + 15000) : base
  const r = await runPS(PS.act, args, timeout)
  return r
}

/** `action` -> `verb`, keeping every provider field verbatim (lossless). */
function normalizeStep(r) {
  const out = { ...r }
  out.verb = String(r.action || '')
  out.ok = r.ok === true
  return out
}

/**
 * Normalize the two different "the batch stopped" shapes into one:
 *  - latch refusal   : ok:false, interrupted:true, results:[], session, interrupt{reason,at,file,cleared}
 *  - human takeover  : ok:false, results:[...], user_took_over:true, interrupt{reason,latched,session,file}
 * Both exit 4. See cvc-engine-contract.md §1.8.4 / §3.19.
 */
function normalizeInterrupt(raw, sessionKey) {
  const i = raw.interrupt
  if (!i || typeof i !== 'object') return undefined
  return {
    reason: String(i.reason === undefined || i.reason === null ? 'unknown' : i.reason),
    // The refusal shape carries no `latched`; the refusal IS the proof it is latched.
    latched: i.latched === undefined ? true : i.latched === true,
    session: String(i.session || raw.session || sessionKey || 'default'),
    file: i.file === undefined ? undefined : String(i.file),
    at: i.at === undefined ? undefined : String(i.at),
  }
}

/**
 * Run a batch of steps. The single entry point for every input action.
 *
 * Step bodies are written to a UTF-8 file and passed with `-InFile`, so non-ASCII
 * text and non-ASCII `title`/`waitForTitle` values are safe here (unlike argv).
 *
 * @param {{steps:object[], mode?:'auto'|'background'|'physical', budgetMs?:number,
 *          provenance?:boolean, captureId?:string, clearInterrupt?:boolean,
 *          requireGuard?:boolean, allowUnguarded?:boolean, sessionKey?:string,
 *          noFailsafe?:boolean}} opts
 * @returns {Promise<{ok:boolean, exitCode:number,
 *   results:Array<{verb:string, ok:boolean, [k:string]:unknown}>,
 *   interrupted?:boolean, session?:string, userTookOver?:boolean,
 *   interrupt?:{reason:string, latched:boolean, session:string, file?:string},
 *   failsafeTriggered?:boolean,
 *   frameDiff?:{changedPercent:number|null, before?:string, after?:string},
 *   captureId?:string, imagePath?:string, error?:string, raw?:object}>}
 */
export async function act(opts) {
  const o = opts || {}
  const sessionKey = String(o.sessionKey || 'default')
  const steps = Array.isArray(o.steps) ? o.steps : []

  if (steps.length === 0) {
    return { ok: false, exitCode: -1, results: [], session: sessionKey, error: 'act: steps must be a non-empty array' }
  }
  for (let i = 0; i < steps.length; i++) {
    const s = steps[i]
    if (!s || typeof s !== 'object' || Array.isArray(s)) {
      return { ok: false, exitCode: -1, results: [], session: sessionKey, error: 'act: step ' + i + ' is not an object' }
    }
    if (!s.action || typeof s.action !== 'string') {
      return { ok: false, exitCode: -1, results: [], session: sessionKey, error: 'act: step ' + i + ' has no "action"' }
    }
    if (!ACT_VERBS.has(s.action)) {
      return { ok: false, exitCode: -1, results: [], session: sessionKey, error: 'act: step ' + i + ' has unknown action "' + s.action + '"' }
    }
  }

  const batchMode = o.mode === 'physical' ? 'physical' : 'auto'
  const prepared = steps.map((s) => {
    const copy = { ...s }
    if (copy.mode === undefined || copy.mode === null || copy.mode === 'background') copy.mode = batchMode
    if (POINTER_VERBS.has(copy.action)) {
      if (copy.captureId === undefined && o.captureId) copy.captureId = String(o.captureId)
      else if (copy.captureId === undefined && copy.provenance === undefined && o.provenance === true) copy.provenance = true
    }
    return copy
  })

  const r = await runActBatch(prepared, {
    guard: undefined, // the guard stays ON for real input batches
    capture: 'after',
    sessionKey,
    budgetMs: o.budgetMs,
    clearInterrupt: o.clearInterrupt === true,
    requireGuard: o.requireGuard === true,
    allowUnguarded: o.allowUnguarded === true,
    noFailsafe: o.noFailsafe === true,
  })

  const raw = r.json
  if (!raw) {
    return {
      ok: false,
      exitCode: r.code,
      results: [],
      session: sessionKey,
      error: 'act: act.ps1 produced no JSON (' + errText(r) + ')',
    }
  }

  const results = Array.isArray(raw.results) ? raw.results.map(normalizeStep) : []
  const interrupted = raw.interrupted === true
  const userTookOver = raw.user_took_over === true
  const interrupt = normalizeInterrupt(raw, sessionKey)
  const fd = raw.frame_diff

  let captureId
  if (raw.frame && raw.frame.capture_id) captureId = String(raw.frame.capture_id)
  else {
    const capStep = results.find((s) => s.verb === 'capture' && s.capture_id)
    if (capStep) captureId = String(capStep.capture_id)
  }

  const firstFailure = results.find((s) => !s.skipped && s.ok === false && s.error)
  const error = raw.error
    ? String(raw.error)
    : (raw.step_error ? String(raw.step_error)
      : (raw.ok === true ? undefined : (firstFailure ? String(firstFailure.error) : undefined)))

  const out = {
    ok: raw.ok === true && r.code === 0,
    exitCode: r.code,
    results,
    session: String(raw.session || (interrupt && interrupt.session) || sessionKey),
    failsafeTriggered: raw.failsafe_triggered === true,
    captureId,
    imagePath: raw.file ? String(raw.file) : undefined,
    error,
    raw,
  }
  if (interrupted) out.interrupted = true
  if (userTookOver) out.userTookOver = true
  if (interrupt) out.interrupt = interrupt
  if (fd && typeof fd === 'object') {
    out.frameDiff = {
      changedPercent: typeof fd.changed_percent === 'number' ? fd.changed_percent : null,
      before: raw.before_frame ? String(raw.before_frame) : undefined,
      after: raw.file ? String(raw.file) : undefined,
      bbox: fd.changed_bbox || undefined,
      verdict: fd.verdict ? String(fd.verdict) : undefined,
    }
  }
  if (raw.guard && typeof raw.guard === 'object') out.guard = raw.guard
  if (raw.budget_exhausted === true) out.budgetExhausted = true
  // End-of-batch foreground window (PATCH #3b in act.ps1). Best-effort: a batch
  // with -Capture none has no frame and therefore no foreground snapshot.
  const fg = raw.frame && raw.frame.foreground ? normalizeForeground(raw.frame.foreground) : undefined
  if (fg) out.foreground = fg
  return out
}

/**
 * `-Title` normally rides the command line, where a non-ASCII title is destroyed
 * before PowerShell ever sees it. Resolve it to a handle instead.
 */
async function resolveTitleToHandle(title) {
  const needle = String(title).toLowerCase()
  const { windows: list } = await windows()
  const exact = list.find((w) => w.title.toLowerCase() === needle)
  if (exact) return exact.handle
  const plain = needle.replace(/\*/g, '')
  const sub = list.find((w) => w.title.toLowerCase().includes(plain))
  return sub ? sub.handle : null
}

/**
 * Bring a window to the foreground and verify it.
 * @param {{title?:string, handle?:string, focusChild?:boolean}} opts
 * @returns {Promise<{ok:boolean, is_foreground?:boolean, foreground_method?:string,
 *   handle?:string, title?:string, error?:string}>}
 */
export async function focusWindow(opts) {
  const o = opts || {}
  if (!o.title && !o.handle) {
    return { ok: false, error: 'focusWindow needs title or handle' }
  }
  let handle = o.handle ? String(o.handle) : undefined
  if (!handle) {
    // eslint-disable-next-line no-control-regex
    const asciiOnly = !/[^\x00-\x7F]/.test(String(o.title))
    if (!asciiOnly) {
      handle = await resolveTitleToHandle(o.title)
      if (!handle) return { ok: false, error: 'focusWindow: no visible window matches title ' + JSON.stringify(o.title) }
    }
  }
  const args = jsonArgs([
    ['Action', 'activate'], ['Title', handle ? undefined : o.title], ['Handle', handle],
    ['FocusChild', o.focusChild === true], ['SettleMs', 250],
  ])
  const r = await runPS(PS.input, args, TIMEOUT.focus)
  if (!r.json) return { ok: false, error: 'focus failed: ' + errText(r) }
  const j = r.json
  if (j.ok !== true) return { ok: false, is_foreground: j.is_foreground, error: String(j.error || 'activate failed') }
  if (j.is_foreground !== true) {
    return {
      ok: false,
      is_foreground: false,
      foreground_method: j.foreground_method,
      handle: j.handle === undefined ? undefined : String(j.handle),
      title: j.title,
      error: 'target is NOT foreground; SendInput would be discarded',
    }
  }
  return {
    ok: true,
    is_foreground: true,
    foreground_method: j.foreground_method,
    handle: j.handle === undefined ? undefined : String(j.handle),
    title: j.title,
    focused_child: j.focused_child || undefined,
  }
}

/**
 * Read the persisted takeover latch (Esc / real mouse) for a session key.
 *
 * Pure filesystem I/O on purpose: the plugin calls this before every action and it
 * has to stay in the sub-millisecond range. A corrupt latch file counts as
 * LATCHED (reason `unreadable-latch`) — never as "carry on".
 *
 * @param {string} [sessionKey]
 * @returns {Promise<{latched:boolean, session?:string, file?:string, reason?:string}>}
 */
export async function interruptState(sessionKey) {
  const key = sessionKey === undefined ? 'default' : sessionKey
  const file = interruptPath(key)
  let raw
  try {
    raw = readFileSync(file, 'utf8')
  } catch {
    return { latched: false, session: String(key), file }
  }
  try {
    const o = JSON.parse(raw)
    if (!o || typeof o !== 'object' || Array.isArray(o)) throw new Error('not an object')
    return {
      latched: true,
      session: String(o.session === undefined || o.session === null ? key : o.session),
      file,
      reason: String(o.reason === undefined || o.reason === null ? 'unknown' : o.reason),
      at: o.at === undefined ? undefined : String(o.at),
      pid: typeof o.pid === 'number' ? o.pid : undefined,
      cwd: o.cwd === undefined ? undefined : String(o.cwd),
    }
  } catch {
    return { latched: true, session: String(key), file, reason: 'unreadable-latch' }
  }
}

/**
 * Clear the latch. Only call after the user agreed to resume.
 * `reason` is the latch's own reason, so the caller can tell the user WHAT was
 * acknowledged instead of a generic "resumed".
 * @param {string} [sessionKey]
 * @returns {Promise<{cleared:boolean, session?:string}>}
 */
export async function clearInterrupt(sessionKey) {
  const key = sessionKey === undefined ? 'default' : sessionKey
  const before = await interruptState(key)
  const file = interruptPath(key)
  try { unlinkSync(file) } catch { /* absent is fine */ }
  return {
    cleared: !existsSync(file),
    session: String(key),
    wasLatched: before.latched,
    reason: before.reason,
  }
}

/**
 * Per-application authorization stored next to the engine's own policy file.
 *
 * NOTE: `policy.ps1` hardcodes `%USERPROFILE%\.dsh-cvc\policy.json` and has no
 * override switch, so grants are SHARED with the reference dsh-cvc install. That
 * is deliberate: `input.ps1` enforces the same file, and pointing the reader
 * somewhere else would silently desynchronize "granted" from "enforced".
 *
 * @param {{action:'status'|'allow'|'deny'|'revoke', app?:string}} opts
 * @returns {Promise<object>}
 */
export async function policy(opts) {
  const o = opts || {}
  const action = o.action || 'status'
  if (!['status', 'allow', 'deny', 'revoke'].includes(action)) {
    return { ok: false, error: 'policy: unknown action "' + action + '"' }
  }
  if (action !== 'status' && !o.app) {
    return { ok: false, error: 'policy ' + action + ' needs app (e.g. notepad.exe)' }
  }
  if (o.app && !/^[\x20-\x7E]+$/.test(String(o.app))) {
    // policy.ps1 has no -InFile, so the app name is the one string that still has
    // to be ASCII-safe. Refusing is better than silently granting the wrong exe.
    return { ok: false, error: 'policy: app name must be printable ASCII (it cannot travel through argv safely)' }
  }
  const r = await runPS(PS.policy, jsonArgs([['Action', action], ['App', o.app]]), TIMEOUT.policy)
  if (!r.json) return { ok: false, error: 'policy: policy.ps1 produced no JSON (' + errText(r) + ')' }
  return r.json
}

// ---------------------------------------------------------------------------
// HUD (overlay host) — named pipe `dsh-cc-hud`
// ---------------------------------------------------------------------------

function pipeRoundTrip(pipeName, line, timeoutMs) {
  return new Promise((resolvePromise) => {
    let conn
    try {
      conn = createConnection({ path: '\\\\.\\pipe\\' + pipeName })
    } catch (e) {
      resolvePromise({ ok: false, error: e.code || e.message })
      return
    }
    let buf = ''
    let done = false
    const finish = (v) => {
      if (done) return
      done = true
      clearTimeout(timer)
      try { conn.destroy() } catch { /* closed already */ }
      resolvePromise(v)
    }
    const timer = setTimeout(() => finish({ ok: false, error: 'pipe timeout after ' + timeoutMs + 'ms' }), timeoutMs)
    conn.setEncoding('utf8')
    conn.on('connect', () => { try { conn.write(line + '\n') } catch (e) { finish({ ok: false, error: e.code || e.message }) } })
    conn.on('data', (d) => {
      buf += d
      const i = buf.indexOf('\n')
      if (i >= 0) finish({ ok: true, reply: buf.slice(0, i).replace(/\r$/, '') })
    })
    conn.on('error', (e) => finish({ ok: false, error: e.code || e.message }))
    conn.on('close', () => finish({ ok: false, error: 'closed' }))
  })
}

/**
 * Talk to the overlay host (`engine/scripts/hud.ps1`, named pipe `dsh-cc-hud`).
 * Starts it on demand; every call is a no-op when the HUD is disabled.
 *
 * Never throws: the overlay is cosmetic feedback, and a missing/broken HUD must
 * not be able to fail an action.
 *
 * @param {string} command e.g. 'status' | 'state working' | 'label 正在操控' | 'hide' | 'quit'
 * @param {{timeoutMs?:number}} [opts]
 * @returns {Promise<{ok:boolean, reply?:string, error?:string}>}
 */
export async function hud(command, opts) {
  const o = opts || {}
  const timeoutMs = Number.isFinite(o.timeoutMs) ? Number(o.timeoutMs) : 800
  if (process.env.DSH_CC_HUD_DISABLED === '1') return { ok: false, error: 'hud disabled' }
  if (!existsSync(PS.hud)) return { ok: false, error: 'hud script missing' }
  const line = String(command === undefined || command === null ? 'status' : command)

  const first = await pipeRoundTrip(HUD_PIPE, line, timeoutMs)
  if (first.ok) return first
  // Not running (or half-dead): start the host once, then retry.
  if (first.error === 'ENOENT' || first.error === 'ECONNREFUSED' || first.error === 'EPIPE' || first.error === 'closed') {
    try {
      const child = spawn(POWERSHELL, [
        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', PS.hud, '-Action', 'start',
      ], { windowsHide: true, stdio: 'ignore' })
      children.add(child)
      child.on('exit', () => children.delete(child))
      child.on('error', () => children.delete(child))
    } catch { /* fall through to the retry */ }
    const deadline = Date.now() + 6000
    while (Date.now() < deadline) {
      await new Promise((res) => setTimeout(res, 150))
      const again = await pipeRoundTrip(HUD_PIPE, line, timeoutMs)
      if (again.ok) return again
    }
    return { ok: false, error: 'hud host did not answer on pipe ' + HUD_PIPE + ' within 6s' }
  }
  return first
}

/**
 * Kill every child process this module started (HUD, capture helpers).
 * Safe to call twice; the module must stay usable afterwards.
 * @returns {Promise<void>}
 */
export async function dispose() {
  for (const child of children) {
    try { child.kill() } catch { /* gone */ }
  }
  children.clear()
}
