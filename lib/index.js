/**
 * Computer control for DeepSeek Harness.
 *
 * Merges two Windows control stacks into one tool surface:
 *  - the cvc engine (vendored PowerShell scripts): background pointer injection
 *    that never moves the user's mouse, UI Automation element addressing,
 *    capture provenance, frame diffing, and a persisted takeover latch;
 *  - the computer-use UX: a warm overlay while the machine is being driven,
 *    Esc to pause, per-application authorization, per-app notes, and one
 *    verdict screenshot per batch instead of one per tool call.
 *
 * Model-facing surface:
 *  - `desktop`         run steps (click/type/scroll/… and get one verdict screenshot
 *  - `desktop_read`    look at the screen as data: windows, UIA tree, point, cursor
 *  - `desktop_session` pause state, app authorization, app notes
 *
 * @module dsh-sm-nv
 */
import { readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'

import * as engine from './engine.mjs'
import { knownApps, matchWindow, noteText, resolveApp } from './skills.mjs'

export const name = 'dsh-sm-nv'
export const inject = ['tools']

const HERE = fileURLToPath(new URL('.', import.meta.url))
const SKILL_DIR = join(HERE, '..', 'engine', 'skills')

const DEFAULTS = {
  /** Draw the control-session glow. */
  overlay: true,
  /** Text shown in the glow's label while controlling. */
  overlayLabel: 'DSH 正在操控你的电脑',
  /** Post-action screenshot: 'high' | 'low' | 'off'. */
  autoShot: 'low',
  /** Longest edge of a returned screenshot, in pixels. */
  maxLongEdge: 1600,
  /** Quiet time before the verdict screenshot, ms. */
  settleMs: 600,
  /** Hide the glow after this much inactivity, ms. */
  hudIdleMs: 120000,
  /** Append an app's notes once per session when it is first driven. */
  appNotes: true,
  /** Extra applications that are always denied, merged into the engine policy. */
  blockedApps: [],
  /** Refuse pointer steps whose coordinates cite a stale screenshot. */
  provenance: true,
  /**
   * Codex-CUA observation contract: coordinate and element_id steps must cite
   * the observation_id they came from. False restores the old implicit-latest
   * behaviour (still refuses coordinates when no screenshot exists).
   */
  requireObservation: true,
  /**
   * Codex's Windows safety policy forbids the Windows/Meta key and every chord
   * containing it (Win+R, Win+L, Win+X ...). Set false only for deliberate
   * Start-menu automation on your own machine.
   */
  blockSystemKeys: true,
}

/** Verbs this plugin handles itself rather than forwarding to the engine. */
const PLUGIN_VERBS = new Set(['wait', 'look'])

const ENGINE_VERBS = new Map([
  ['click', 'click'],
  ['move', 'move'],
  ['drag', 'drag'],
  ['scroll', 'scroll'],
  ['text', 'text'],
  ['key', 'key'],
  ['setvalue', 'setvalue'],
  ['gettext', 'gettext'],
  ['focus', 'focus'],
  ['activate', 'activate'],
  ['run', 'run'],
  ['sleep', 'sleep'],
  ['capture', 'capture'],
])

const POINTER_VERBS = new Set(['click', 'move', 'drag', 'scroll'])
const KEYBOARD_VERBS = new Set(['text', 'key'])

const STEP_PROPERTIES = {
  action: {
    type: 'string',
    enum: [
      'click', 'double_click', 'right_click', 'middle_click', 'move', 'drag', 'scroll',
      'text', 'key', 'setvalue', 'gettext', 'focus', 'activate', 'run', 'sleep',
      'capture', 'wait', 'look',
    ],
    description: 'What to do. Prefer target over coordinates when the control has a visible name.',
  },
  x: { type: 'number', description: 'click/move/scroll/drag start x, in pixels of the screenshot you last saw.' },
  y: { type: 'number', description: 'Same pixel space as x.' },
  x2: { type: 'number', description: 'drag: end x.' },
  y2: { type: 'number', description: 'drag: end y.' },
  target: { type: 'string', description: 'Address the control by its visible name (e.g. "保存"). Works for controls covered by another window.' },
  element: { type: 'string', description: 'Address a control by the path id from desktop_read kind "tree" (e.g. "2.1").' },
  count: { type: 'integer', description: 'click: 1..3, 2 = double click.' },
  button: { type: 'string', enum: ['left', 'right', 'middle'], description: 'click/drag button; default left.' },
  amount: { type: 'integer', description: 'scroll: notches, positive = up, negative = down; default 3.' },
  text: { type: 'string', description: 'text: the literal text to enter.' },
  key: { type: 'string', description: 'key: ENTER, TAB, ESC, F5, A, PAGEUP, …' },
  modifiers: { type: 'string', description: 'key: comma separated, e.g. "CTRL,SHIFT".' },
  repeat: { type: 'integer', description: 'key: 1..50.' },
  method: { type: 'string', enum: ['auto', 'paste', 'unicode'], description: 'text: "paste" is exact for long text; "unicode" types key by key.' },
  ms: { type: 'integer', description: 'sleep/wait: milliseconds.' },
  until: { type: 'string', description: 'wait: "window:<title fragment>" or "target:<control name>".' },
  gone: { type: 'boolean', description: 'wait: wait for it to disappear instead.' },
  timeout_ms: { type: 'integer', description: 'wait: give up after this long; default 8000.' },
  value: { type: 'string', description: 'setvalue: the new value.' },
  title: { type: 'string', description: 'activate: window title fragment.' },
  handle: { type: 'string', description: 'activate: window handle from desktop_read kind "windows".' },
  command: { type: 'string', description: 'run: command line to start. The only step that changes system state on its own.' },
  wait_for_title: { type: 'string', description: 'run: wait for a window whose title contains this.' },
  detail: { type: 'string', enum: ['high', 'low'], description: 'look: image detail.' },
}

// ---------------------------------------------------------------------------
// session state
// ---------------------------------------------------------------------------

/** @type {Map<string, SessionState>} */
const sessions = new Map()

/**
 * @typedef {object} SessionState
 * @property {ShotView|undefined} lastShot
 * @property {{handle?:string,class?:string,title?:string}|undefined} foreground
 * @property {Set<string>} notesShown
 * @property {ReturnType<typeof setTimeout>|undefined} hudTimer
 * @property {boolean} hudVisible
 * @property {number} lastActionAt
 * @property {number} obsSeq
 * @property {Observation|undefined} observation
 *
 * @typedef {object} ShotView
 * @property {string} captureId
 * @property {{scale_x?:number,scale_y?:number}} coordinateMapping
 * @property {number} width
 * @property {number} height
 * @property {object} capturedRect
 * @property {string} imagePath
 * @property {number} at
 *
 * @typedef {object} Observation
 * @property {string} id
 * @property {number} seq
 * @property {number} at
 * @property {string|undefined} handle   window this observation is bound to (if any)
 * @property {string|undefined} title
 * @property {string|undefined} class
 * @property {boolean} hasScreenshot      true only if THIS observation produced a frame
 * @property {string|undefined} captureId
 * @property {number|undefined} width
 * @property {number|undefined} height
 * @property {boolean} windowShot         true when the frame is the bound window itself
 * @property {boolean} occluded
 * @property {string|undefined} captureWarning
 * @property {{handle:string|undefined, ids:Set<string>}|null} tree
 */

function stateOf(key) {
  let state = sessions.get(key)
  if (!state) {
    state = {
      lastShot: undefined, foreground: undefined, notesShown: new Set(), hudTimer: undefined,
      hudVisible: false, lastActionAt: 0, obsSeq: 0, observation: undefined,
    }
    sessions.set(key, state)
  }
  return state
}

function sessionKeyOf(exec) {
  return exec?.agent?.session?.id ?? 'default'
}

function nowMs() {
  return Date.now()
}

function sleep(ms, signal) {
  const delay = Number(ms)
  if (!(delay > 0)) return Promise.resolve()
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new Error('aborted'))
      return
    }
    const onAbort = () => {
      clearTimeout(timer)
      reject(new Error('aborted'))
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener?.('abort', onAbort)
      resolve()
    }, delay)
    signal?.addEventListener?.('abort', onAbort, { once: true })
  })
}

function trim(value, max) {
  const text = String(value ?? '')
  return text.length > max ? `${text.slice(0, max)}…` : text
}

/** Canonical handle for comparisons only ("1234" and "0x4D2" are one window). */
function canonicalHandle(value) {
  if (value === undefined || value === null || value === '') return undefined
  const raw = String(value).trim().toLowerCase()
  try {
    if (raw.startsWith('0x')) return '0x' + BigInt(raw).toString(16)
    if (/^\d+$/.test(raw)) return '0x' + BigInt(raw).toString(16)
  } catch { /* fall through */ }
  return raw
}

function sameHandle(a, b) {
  const ca = canonicalHandle(a)
  const cb = canonicalHandle(b)
  return ca !== undefined && ca === cb
}

function displayHandle(value) {
  return value === undefined || value === null ? '' : String(value)
}

// ---------------------------------------------------------------------------
// coordinate space
// ---------------------------------------------------------------------------

/** Screenshot pixel → screen pixel, using the engine's own mapping and capture origin. */
function toScreen(point, view) {
  const mapping = view?.coordinateMapping ?? {}
  const scaleX = Number(mapping.scale_x) || 1
  const scaleY = Number(mapping.scale_y) || 1
  const rect = view?.capturedRect ?? {}
  const left = Number(rect.left ?? rect.x ?? 0)
  const top = Number(rect.top ?? rect.y ?? 0)
  return {
    x: Math.round(left + Number(point.x) * scaleX),
    y: Math.round(top + Number(point.y) * scaleY),
  }
}

/** Screen pixel → the pixel space of the screenshot the model saw. */
function toViewPoint(point, view) {
  const mapping = view?.coordinateMapping ?? {}
  const scaleX = Number(mapping.scale_x) || 1
  const scaleY = Number(mapping.scale_y) || 1
  const rect = view?.capturedRect ?? {}
  const left = Number(rect.x ?? rect.left ?? 0)
  const top = Number(rect.y ?? rect.top ?? 0)
  return {
    x: Math.round((Number(point.x) - left) / scaleX),
    y: Math.round((Number(point.y) - top) / scaleY),
  }
}

function stepToEngine(step, ctx) {
  const action = String(step.action ?? '')
  const alias = action === 'double_click' ? 'click' : action === 'right_click' || action === 'middle_click' ? 'click' : action
  const verb = ENGINE_VERBS.get(alias)
  if (!verb) throw new Error(`unknown step action "${action}"`)

  const out = { action: verb }
  if (step.element) out.element = String(step.element)
  if (step.target) out.name = String(step.target)
  // Name/element targeting without a handle means "in the window that is in front
  // when the step runs": the engine resolves it at injection time (vendored
  // patch #7), so a mid-batch `activate` is honoured and no stale handle is used.
  if (step.handle && !out.handle) out.hwnd = String(step.handle)
  if (action === 'double_click') out.count = 2
  if (action === 'right_click') out.button = 'right'
  if (action === 'middle_click') out.button = 'middle'
  if (step.button) out.button = step.button
  if (step.count && verb === 'click') out.count = step.count
  if (verb === 'scroll') out.amount = Number(step.amount ?? 3)
  if (verb === 'text') {
    out.text = String(step.text ?? '')
    if (step.method) out.method = step.method
    if (step.ms !== undefined) out.wait = step.ms
  }
  if (verb === 'key') {
    out.key = String(step.key ?? '')
    if (step.modifiers) out.modifiers = step.modifiers
    if (step.repeat) out.repeat = step.repeat
    if (step.ms !== undefined) out.wait = step.ms
  }
  if (verb === 'sleep') out.ms = Number(step.ms ?? 200)
  if (verb === 'setvalue') out.value = String(step.value ?? '')
  if (verb === 'activate') {
    if (step.title) out.title = step.title
    if (step.handle) out.handle = step.handle
  }
  if (verb === 'run') {
    out.command = String(step.command ?? '')
    if (step.wait_for_title) out.waitForTitle = step.wait_for_title
    if (step.ms !== undefined) out.wait = step.ms
  }

  if (POINTER_VERBS.has(verb)) {
    const positioned = typeof step.x === 'number' && typeof step.y === 'number'
    if (positioned) {
      const point = toScreen(step, ctx.view)
      out.x = point.x
      out.y = point.y
      if (typeof step.x2 === 'number' && typeof step.y2 === 'number') {
        const end = toScreen({ x: step.x2, y: step.y2 }, ctx.view)
        out.x2 = end.x
        out.y2 = end.y
      }
      // Cite the exact frame, not "whatever is newest on disk": another capture
      // between our observation and this injection must make the engine refuse.
      if (ctx.provenanceId) out.captureId = String(ctx.provenanceId)
    } else if (!out.element && !out.name) {
      throw new Error(`${action} needs x/y, or element/target`)
    }
  }
  if (ctx.mode === 'physical' && (POINTER_VERBS.has(verb) || KEYBOARD_VERBS.has(verb))) out.mode = 'physical'
  // A window-scoped observation (Codex binds every action to a returned Window)
  // becomes the default target for semantic/element steps. Explicit step.handle wins.
  if (ctx.observationHandle && !out.handle && !out.hwnd) out.hwnd = String(ctx.observationHandle)
  if (step.handle && !out.handle && !out.hwnd) out.hwnd = String(step.handle)
  return out
}

// ---------------------------------------------------------------------------
// HUD
// ---------------------------------------------------------------------------

async function hudBegin(key, cfg) {
  if (!cfg.overlay) return
  const info = engine.engineInfo()
  await engine.hud(`latchdir ${info.interruptDir}`).catch(() => {})
  await engine.hud(`session ${key}`).catch(() => {})
  await engine.hud(`label ${cfg.overlayLabel}`).catch(() => {})
  await engine.hud('state working').catch(() => {})
}

function hudTouch(key, cfg) {
  const state = stateOf(key)
  state.lastActionAt = nowMs()
  if (!cfg.overlay) return
  if (!state.hudVisible) {
    state.hudVisible = true
    void hudBegin(key, cfg)
  } else {
    void engine.hud('state working').catch(() => {})
  }
  if (state.hudTimer) clearTimeout(state.hudTimer)
  state.hudTimer = setTimeout(() => {
    const current = stateOf(key)
    if (!current.hudVisible) return
    if (nowMs() - current.lastActionAt < cfg.hudIdleMs) return
    current.hudVisible = false
    void engine.hud('hide').catch(() => {})
  }, cfg.hudIdleMs + 1000)
  state.hudTimer.unref?.()
}

async function hudPaused(cfg) {
  if (!cfg.overlay) return
  await engine.hud('state paused').catch(() => {})
}

// ---------------------------------------------------------------------------
// screenshots and attachments
// ---------------------------------------------------------------------------

const attachmentSchema = {
  type: 'object',
  additionalProperties: false,
  required: ['attachmentId', 'mediaType', 'bytes', 'width', 'height'],
  properties: {
    attachmentId: { type: 'string' },
    mediaType: { type: 'string' },
    bytes: { type: 'integer' },
    width: { type: 'integer' },
    height: { type: 'integer' },
    name: { type: 'string' },
  },
}

const shotOutput = {
  schema: {
    type: 'object',
    additionalProperties: false,
    required: ['text'],
    properties: {
      text: { type: 'string' },
      image: attachmentSchema,
    },
  },
  render: (_args, value) => (value.image === undefined
    ? [{ type: 'text', text: value.text }]
    : [{ type: 'text', text: value.text }, { type: 'image', attachment: value.image }]),
}

const textOutput = {
  schema: { type: 'object', additionalProperties: false, required: ['text'], properties: { text: { type: 'string' } } },
  render: (_args, value) => [{ type: 'text', text: value.text }],
}

function attachmentJson(ref) {
  return {
    attachmentId: String(ref.attachmentId),
    mediaType: ref.mediaType,
    bytes: ref.bytes,
    width: ref.width,
    height: ref.height,
    ...(ref.name === undefined ? {} : { name: ref.name }),
  }
}

function rememberShot(state, shot) {
  state.lastShot = {
    captureId: shot.captureId,
    coordinateMapping: shot.coordinateMapping,
    width: shot.width,
    height: shot.height,
    capturedRect: shot.capturedRect,
    imagePath: shot.imagePath,
    at: nowMs(),
    windowHandle: shot.windowHandle,
    windowTitle: shot.windowTitle,
    windowOccluded: shot.windowOccluded,
    windowCloaked: shot.windowCloaked,
    captureWarning: shot.captureWarning,
  }
  if (shot.foreground) state.foreground = shot.foreground
  return state.lastShot
}

async function capture(ctx, key, cfg, opts = {}) {
  const state = stateOf(key)
  const shot = await engine.screenshot({
    detail: opts.detail ?? 'high',
    maxLongEdge: cfg.maxLongEdge,
    force: opts.force === true,
    windowHandle: opts.windowHandle,
    clientArea: opts.clientArea,
  })
  rememberShot(state, shot)
  return shot
}

// ---------------------------------------------------------------------------
// Codex-CUA-style observation contract
// ---------------------------------------------------------------------------
//
// Reverse-engineered from Codex 26.1215.41732's @oai/cua tinyskyAlt wrapper:
//   - screenshot regions and AX element indexes are valid only for the single
//     observation that produced them;
//   - an AX-only observation does not license coordinate input;
//   - a coordinate action must name the screenshot observation it came from;
//   - after any input, the old tree is stale until observed again.
// We keep one unified observation id per session instead of per-window region
// objects, because this plugin has one active control session at a time.

function treeRefOf(result) {
  const ids = new Set()
  if (Array.isArray(result?.elements)) {
    for (const element of result.elements) {
      if (element && element.id !== undefined && element.id !== null) ids.add(String(element.id))
    }
  }
  return {
    handle: result?.window?.handle !== undefined && result.window.handle !== null
      ? String(result.window.handle)
      : undefined,
    ids,
  }
}

/**
 * Mint a new observation id. Only observations that carry a frame make
 * coordinate input legal; only those carrying a tree make element ids legal.
 * @returns {Observation}
 */
function beginObservation(state, input = {}) {
  state.obsSeq = (state.obsSeq || 0) + 1
  const shot = input.shot
  const tree = input.tree ? treeRefOf(input.tree) : null
  const handle = input.handle !== undefined && input.handle !== null && input.handle !== ''
    ? String(input.handle)
    : (tree?.handle ?? shot?.windowHandle)
  const windowShot = Boolean(shot?.windowHandle)
  const fg = shot?.foreground
  const fgIsBound = Boolean(handle && fg && sameHandle(handle, fg.handle))
  let title = input.title
  if (title === undefined && input.tree?.window?.title !== undefined) title = String(input.tree.window.title)
  if (title === undefined && windowShot && shot?.windowTitle !== undefined) title = String(shot.windowTitle)
  if (title === undefined && fgIsBound) title = fg.title
  let cls = input.class
  if (cls === undefined && fgIsBound) cls = fg.class
  const obs = {
    id: `obs-${state.obsSeq}`,
    seq: state.obsSeq,
    at: nowMs(),
    handle,
    title,
    class: cls,
    hasScreenshot: Boolean(shot),
    captureId: shot?.captureId,
    width: shot?.width,
    height: shot?.height,
    windowShot,
    occluded: Boolean(windowShot && (shot?.windowOccluded === true || shot?.windowCloaked === true)),
    captureWarning: shot?.captureWarning,
    tree: tree ? { handle: tree.handle, ids: tree.ids } : null,
  }
  state.observation = obs
  return obs
}

function observationHeader(obs) {
  if (!obs) return ''
  const target = obs.handle
    ? `window ${displayHandle(obs.handle)}${obs.title ? ` "${trim(obs.title, 80)}"` : ''}`
    : 'full screen'
  const kind = [
    obs.hasScreenshot ? `screenshot ${obs.width}x${obs.height} capture=${obs.captureId}` : 'AX only (no screenshot)',
    obs.tree ? 'tree included' : '',
  ].filter(Boolean).join(' + ')
  return `observation_id: ${obs.id} — ${target}; ${kind}. Old observation ids are stale.`
}

function staleObservationText(current, cited, cfg) {
  const latest = current
    ? `${current.id}${current.handle ? ` (window ${displayHandle(current.handle)}${current.title ? ` "${trim(current.title, 60)}"` : ''})` : ' (full screen)'}`
    : 'none'
  return `STALE_OBSERVATION: ${cited ? `you cited ${cited}` : 'no observation_id was given'}, but the latest observation is ${latest}. No input was sent. `
    + 'Coordinates and element ids from an older observation are invalid. '
    + 'Call desktop_read { kind: "state", include_text: true } (or take a fresh look) and cite the new observation_id.'
}

const COORD_ACTIONS = new Set([
  'click', 'double_click', 'right_click', 'middle_click', 'move', 'scroll', 'drag',
])

/**
 * Validate every observation-derived argument BEFORE any step is executed.
 * This is the local equivalent of Codex's screenshotId / element_index checks:
 * a refusal here injects nothing.
 * @returns {{ok:true, obs:Observation|undefined}|{ok:false, error:string, code:string}}
 */
function validateObservation(steps, state, citedRaw, cfg) {
  const current = state.observation
  const cited = citedRaw === undefined || citedRaw === null || citedRaw === '' ? undefined : String(citedRaw)
  if (cited !== undefined && (!current || cited !== current.id)) {
    return { ok: false, code: 'STALE_OBSERVATION', error: staleObservationText(current, cited, cfg) }
  }

  let needsCoords = false
  let needsElement = false
  for (const step of steps) {
    if (!step || typeof step !== 'object') continue
    const action = String(step.action ?? '')
    if (COORD_ACTIONS.has(action) && typeof step.x === 'number' && typeof step.y === 'number') needsCoords = true
    if (step.element !== undefined && step.element !== null && step.element !== '') needsElement = true
  }
  if ((!needsCoords && !needsElement) && cited === undefined) return { ok: true, obs: current }

  // With the strict contract on, an observation id must be explicitly cited.
  if (cfg.requireObservation !== false && cited === undefined) {
    return {
      ok: false,
      code: 'MISSING_OBSERVATION',
      error: 'MISSING_OBSERVATION: coordinate and element steps must cite the observation_id they came from. No input was sent. '
        + 'Call desktop_read { kind: "state", include_text: true } first, then pass its observation_id.',
    }
  }
  const obs = current
  if (!obs) {
    return { ok: false, code: 'MISSING_OBSERVATION', error: staleObservationText(undefined, cited, cfg) }
  }
  if (needsCoords) {
    if (!obs.hasScreenshot) {
      return {
        ok: false,
        code: 'NO_SCREENSHOT',
        error: `NO_SCREENSHOT: ${obs.id} is an accessibility-only observation, so it does not license coordinate input. No input was sent. `
          + 'Call desktop_read { kind: "state", include_text: true } to get a frame and a tree together, then cite the new observation_id.',
      }
    }
    if (obs.windowShot && obs.occluded) {
      return {
        ok: false,
        code: 'OCCLUDED_WINDOW',
        error: `OCCLUDED_WINDOW: ${obs.id} is a capture of an obscured or cloaked window${obs.title ? ` ("${trim(obs.title, 60)}")` : ''}. `
          + 'Its frame may come from PrintWindow, so a screen-coordinate click could land on the window covering it. No input was sent. '
          + 'Use target/element addressing on this observation, or activate the window and re-observe.',
      }
    }
  }
  if (needsElement) {
    if (!obs.tree) {
      return {
        ok: false,
        code: 'NO_TREE',
        error: `NO_TREE: ${obs.id} has no accessibility tree. No input was sent. `
          + 'Call desktop_read { kind: "tree" } (AX only) or { kind: "state", include_text: true } and use an element id from that result.',
      }
    }
    for (const step of steps) {
      if (!step || step.element === undefined || step.element === null || step.element === '') continue
      if (!obs.tree.ids.has(String(step.element))) {
        return {
          ok: false,
          code: 'STALE_ELEMENT',
          error: `STALE_ELEMENT: element "${step.element}" is not in observation ${obs.id}'s tree. No input was sent. `
            + 'The UI may have changed since it was read; call desktop_read { kind: "state", include_text: true } and use an id from the new tree.',
        }
      }
    }
  }
  return { ok: true, obs }
}

const SYSTEM_KEY_NAMES = new Set([
  'win', 'windows', 'meta', 'cmd', 'command', 'super', 'os', 'lwin', 'rwin',
])

/** Codex CUA refuses the Windows/Meta key and every chord containing it. */
function assertKeyAllowed(step, cfg) {
  if (cfg.blockSystemKeys === false) return
  const action = String(step?.action ?? '')
  if (action !== 'key') return
  const key = String(step.key ?? '').trim().toLowerCase()
  const mods = String(step.modifiers ?? '').split(',').map((part) => part.trim().toLowerCase()).filter(Boolean)
  const keyHead = key.split(/[+\s]/)[0]
  if (SYSTEM_KEY_NAMES.has(keyHead) || mods.some((mod) => SYSTEM_KEY_NAMES.has(mod))) {
    const error = new Error(`BLOCKED_KEY: key "${step.key}"${step.modifiers ? ` with modifiers "${step.modifiers}"` : ''} uses the Windows/Meta key. `
      + 'blockSystemKeys is on (Codex Windows automation safety), so nothing was sent. Use an application-level route, or disable blockSystemKeys for deliberate Start-menu automation.')
    error.code = 'BLOCKED_KEY'
    throw error
  }
}

function stepsMayInput(steps) {
  return Array.isArray(steps) && steps.some((step) => {
    const action = String(step?.action ?? '')
    return !['sleep', 'wait', 'look', 'capture'].includes(action)
  })
}

async function attach(ctx, shot) {
  const attachments = ctx.get('attachments')
  if (!attachments?.saveImage) return undefined
  const data = await readFile(shot.imagePath)
  const ref = await attachments.saveImage({ data, mediaType: 'image/png', name: 'screenshot.png' })
  return attachmentJson(ref)
}

// ---------------------------------------------------------------------------
// app notes
// ---------------------------------------------------------------------------

async function autoNoteText(key, cfg, state, interacted) {
  if (!cfg.appNotes || !interacted || !state.foreground) return ''
  const id = matchWindow(state.foreground)
  if (!id) return ''
  const note = await noteText(id, SKILL_DIR)
  if (!note) return ''
  if (state.notesShown.has(id)) return ''
  state.notesShown.add(id)
  return `\nNotes for ${id} (first time in this session, rest of the note: desktop_session { action: "skill", app: "${id}" }):\n${trim(note, 900)}`
}

// ---------------------------------------------------------------------------
// waiting
// ---------------------------------------------------------------------------

async function probeCondition(kind, needle) {
  if (kind === 'window') {
    const result = await engine.windows()
    const list = Array.isArray(result?.windows) ? result.windows : []
    return list.some((win) => String(win.title ?? '').includes(needle))
  }
  if (kind === 'target') {
    const result = await engine.inspectUi({ mode: 'tree', depth: 8, max: 400, actionableOnly: true, format: 'compact' })
    return JSON.stringify(result).includes(needle)
  }
  return undefined
}

async function waitCondition(step, signal) {
  const until = String(step.until ?? '')
  const [rawKind, ...rest] = until.split(':')
  const kind = rawKind.trim()
  const needle = rest.join(':').trim()
  const gone = step.gone === true
  const timeout = Math.max(200, Math.min(60000, Number(step.timeout_ms ?? 8000)))
  const started = nowMs()
  let present
  for (;;) {
    if (signal?.aborted) throw new Error('aborted')
    present = await probeCondition(kind, needle)
    if (present === undefined) return { ok: false, waited_ms: 0, detail: `unknown wait kind "${kind}"` }
    if (present !== gone) return { ok: true, waited_ms: nowMs() - started }
    if (nowMs() - started >= timeout) {
      return { ok: false, waited_ms: nowMs() - started, detail: `timed out after ${timeout}ms waiting for "${until}"` }
    }
    await sleep(400, signal)
  }
}

// ---------------------------------------------------------------------------
// step formatting
// ---------------------------------------------------------------------------

function stepLine(index, step, result) {
  const verb = step?.action ?? 'step'
  if (result?.skipped) return `#${index} ${verb} skipped: ${result.reason ?? 'stopped'}`
  if (!result?.ok) return `#${index} ${verb} FAILED: ${trim(result?.error ?? 'no diagnostic', 400)}`
  const parts = [`#${index} ${verb}`]
  if (result.injection) parts.push(`[${result.injection}]`)
  else if (result.method) parts.push(`[${result.method}]`)
  if (result.text !== undefined) parts.push(`→ ${JSON.stringify(trim(result.text, 1200))}`)
  if (result.value !== undefined) parts.push(`→ ${JSON.stringify(trim(result.value, 200))}`)
  if (result.is_foreground !== undefined) parts.push(`foreground=${result.is_foreground}`)
  if (result.window_appeared !== undefined) parts.push(`window_appeared=${result.window_appeared}`)
  if (result.warning) parts.push(`(warning: ${trim(result.warning, 200)})`)
  if (typeof result.ms === 'number') parts.push(`${result.ms}ms`)
  return parts.join(' ')
}

function formatWindows(result) {
  const list = Array.isArray(result?.windows) ? result.windows : []
  if (list.length === 0) return 'No visible windows.'
  const lines = list.slice(0, 60).map((win) => {
    const rect = win.rect ?? {}
    const left = rect.left ?? rect.x ?? 0
    const top = rect.top ?? rect.y ?? 0
    const flags = [win.foreground ? 'foreground' : '', win.minimized ? 'minimized' : ''].filter(Boolean).join(' ')
    return `${win.handle} ${win.class ?? ''} "${trim(win.title, 90)}" pid=${win.pid ?? '?'} ${left},${top} ${rect.width ?? 0}x${rect.height ?? 0}${flags ? ` [${flags}]` : ''}`
  })
  if (list.length > 60) lines.push(`… ${list.length - 60} more`)
  return lines.join('\n')
}

function formatTree(result, view) {
  const lines = []
  if (view?.coordinateMapping?.scale_x && view.coordinateMapping.scale_x !== 1) {
    lines.push(`Coordinates below are pixels of your screenshot (screen = pixel × ${Number(view.coordinateMapping.scale_x).toFixed(4)}).`)
  }
  if (result?.focused_element) lines.push(`Focused element: ${trim(result.focused_element, 300)}`)
  if (result?.selected_text) lines.push(`Selected text: ${JSON.stringify(trim(result.selected_text, 600))}`)
  if (Array.isArray(result?.selected_elements) && result.selected_elements.length) {
    lines.push(`Selected elements: ${trim(result.selected_elements.join(', '), 400)}`)
  }
  const walk = (node, depth) => {
    if (!node || typeof node !== 'object' || depth > 12) return
    const nodeDepth = typeof node.depth === 'number' ? Math.max(0, node.depth - 1) : depth
    const bits = ['  '.repeat(nodeDepth) + String(node.id ?? '')]
    const type = node.control_type ?? node.controlType ?? node.type
    if (type) bits.push(String(type))
    if (node.name) bits.push(`"${trim(node.name, 80)}"`)
    if (node.automation_id) bits.push(`#${node.automation_id}`)
    if (node.click_point && typeof node.click_point.x === 'number') {
      // Same pixel space the model actually sees: screenshot pixels when a
      // frame is attached, otherwise raw screen coordinates.
      const point = view?.coordinateMapping ? toViewPoint(node.click_point, view) : node.click_point
      bits.push(view?.coordinateMapping ? `click(${point.x},${point.y})` : `at(${point.x},${point.y})`)
    }
    if (node.patterns && Array.isArray(node.patterns) && node.patterns.length) bits.push(`patterns=${node.patterns.join(',')}`)
    if (node.value !== undefined) bits.push(`value="${trim(node.value, 60)}"`)
    if (bits.length > 1) lines.push(bits.join(' '))
    for (const child of node.children ?? node.items ?? []) walk(child, depth + 1)
  }
  const roots = Array.isArray(result?.elements) ? result.elements : Array.isArray(result?.tree) ? result.tree : [result]
  for (const root of roots) walk(root, 0)
  if (lines.length === 0) return trim(JSON.stringify(result, null, 2), 4000)
  return trim(lines.slice(0, 200).join('\n'), 12000)
}

function describeList(value) {
  if (!value) return 'none'
  const list = Array.isArray(value) ? value : [value]
  return list.length === 0 ? 'none' : list.join(', ')
}

function normalizeApp(app) {
  const text = String(app ?? '').trim().toLowerCase()
  return text.endsWith('.exe') ? text : `${text}.exe`
}

// ---------------------------------------------------------------------------
// the step runner
// ---------------------------------------------------------------------------

function planSegments(steps) {
  const segments = []
  let batch = []
  for (const step of steps) {
    const action = String(step.action ?? '')
    if (PLUGIN_VERBS.has(action)) {
      if (batch.length > 0) {
        segments.push({ kind: 'engine', steps: batch })
        batch = []
      }
      segments.push({ kind: action, step })
      continue
    }
    batch.push(step)
  }
  if (batch.length > 0) segments.push({ kind: 'engine', steps: batch })
  return segments
}

/**
 * @returns {Promise<{text:string, image?:object}>}
 */
async function runDesktop(args, exec, ctx, cfg) {
  const key = sessionKeyOf(exec)
  const signal = exec.signal
  const state = stateOf(key)
  const steps = Array.isArray(args.steps) ? args.steps : []
  if (steps.length === 0) throw new Error('steps must be a non-empty array')

  const latch = await engine.interruptState(key).catch(() => ({ latched: false }))
  if (latch?.latched) {
    await hudPaused(cfg)
    return { text: pausedText(latch) }
  }
  // Codex-style preflight. Contract violations return before any capture or
  // input: missing/stale observation, stale element id, stale frame, blocked
  // system key. Nothing has been sent when these fire.
  const check = validateObservation(steps, state, args.observation_id, cfg)
  if (!check.ok) return { text: check.error }
  const bound = check.obs
  const boundWindow = bound?.handle
    ? { handle: bound.handle, title: bound.title, class: bound.class }
    : undefined
  if (stepsMayInput(steps)) {
    for (let i = 0; i < steps.length; i += 1) {
      try {
        assertKeyAllowed(steps[i], cfg)
      } catch (error) {
        return { text: `#${i + 1} ${String(steps[i]?.action ?? 'step')} FAILED: ${error instanceof Error ? error.message : String(error)}` }
      }
    }
  }
  if (args.capture_id !== undefined && args.capture_id !== state.lastShot?.captureId) {
    return {
      text: `STALE_CAPTURE: capture_id ${args.capture_id} is not the current screenshot (${state.lastShot?.captureId ?? 'none'}). No input was sent. `
        + 'Call desktop_read { kind: "state" } again and cite the new observation_id.',
    }
  }

  if (!state.lastShot) await capture(ctx, key, cfg, { detail: 'high', force: true })
  hudTouch(key, cfg)

  const provenanceId = args.capture_id ?? (cfg.provenance ? (bound?.captureId ?? state.lastShot?.captureId) : undefined)
  const mode = args.mode === 'physical' ? 'physical' : 'auto'
  const budget = Number(args.budget_ms) || 0
  const started = nowMs()
  const lines = []
  let failed
  let index = 0
  let finalShot
  let lookCaptured = false
  let interacted = false
  let outcomeUnknown = false
  let windowRecaptureError
  let finalTree
  let finalTreeError

  const segments = planSegments(steps)
  for (const segment of segments) {
    if (signal?.aborted) throw new Error('aborted')
    if (failed) break

    if (segment.kind === 'wait') {
      index += 1
      const step = segment.step
      if (!step.until) {
        const ms = Math.max(0, Math.min(30000, Number(step.ms ?? 1000)))
        await sleep(ms, signal)
        lines.push(`#${index} wait ${ms}ms`)
        continue
      }
      const outcome = await waitCondition(step, signal)
      lines.push(`#${index} wait ${step.until} ${outcome.ok ? 'met' : 'timed out'} after ${outcome.waited_ms}ms`)
      if (!outcome.ok) failed = outcome.detail
      continue
    }

    if (segment.kind === 'look') {
      index += 1
      await sleep(cfg.settleMs, signal)
      finalShot = await capture(ctx, key, cfg, {
        detail: segment.step.detail ?? 'high', force: true, windowHandle: boundWindow?.handle,
      })
      lookCaptured = true
      lines.push(`#${index} look ${finalShot.width}x${finalShot.height}`)
      break
    }

    const engineSteps = []
    for (const step of segment.steps) {
      try {
        engineSteps.push(stepToEngine(step, {
          view: state.lastShot,
          provenanceId,
          mode,
          foregroundHandle: state.foreground?.handle,
          observationHandle: boundWindow?.handle,
        }))
        index += 1
        if (!['sleep', 'capture'].includes(String(step.action))) interacted = true
      } catch (error) {
        failed = `#${index + 1} ${step.action}: ${error instanceof Error ? error.message : String(error)}`
        break
      }
    }
    if (failed) break
    if (budget && nowMs() - started > budget) {
      failed = `budget of ${budget}ms used up`
      break
    }

    const mutated = engineSteps.some((step) => !['sleep', 'capture'].includes(String(step.action)))
    const result = await engine.act({
      steps: engineSteps,
      mode,
      budgetMs: budget || undefined,
      sessionKey: key,
      clearInterrupt: false,
    })
    // Any action may have changed the UI. Old element ids and old observation
    // ids are stale from this point until a new observation is minted below.
    if (mutated) state.observation = undefined

    const firstIndex = index - engineSteps.length + 1
    const results = Array.isArray(result.results) ? result.results : []
    results.forEach((item, i) => {
      lines.push(stepLine(firstIndex + i, segment.steps[i], item))
      if (item.window && typeof item.window === 'object') state.foreground = item.window
    })
    if (result.foreground && typeof result.foreground === 'object') state.foreground = result.foreground
    if (result.captureId) state.lastShot = { ...(state.lastShot ?? {}), captureId: result.captureId, at: nowMs() }

    if (result.interrupted) {
      await hudPaused(cfg)
      return { text: `${lines.join('\n')}\n${pausedText({ reason: result.interrupt?.reason })}`.trim() }
    }
    if (result.userTookOver) {
      await hudPaused(cfg)
      const reason = result.interrupt?.reason ?? 'user input'
      return {
        text: `${lines.join('\n')}\nThe user took over the mouse or keyboard (${reason}). The actions after that were skipped and this session stays paused until the user agrees to resume.`.trim(),
      }
    }
    if (result.failsafeTriggered) {
      return { text: `${lines.join('\n')}\nFailsafe: the pointer entered the top-left corner, so the batch stopped. Ask the user before continuing.`.trim() }
    }
    if (!result.ok) {
      // Codex's "outcome unknown; reobserve before retrying" rule: if the
      // engine produced no trustworthy JSON, or earlier steps already landed,
      // the model must not blindly replay the failed action.
      const err = String(result.error ?? 'the engine reported a failure')
      const refusal = /refus|not authori|blocked|policy|needs |must |captureId|unknown action|needs a non-empty|steps must/i.test(err)
      const anyApplied = results.some((item) => item.ok === true && !['sleep', 'capture'].includes(String(item.verb)))
      if (result.exitCode === -1 || (!refusal && (results.length === 0 || anyApplied))) outcomeUnknown = true
      failed = `batch stopped: ${trim(err, 500)}`
    }
  }

  const wantShot = args.look !== false && cfg.autoShot !== 'off'
  if (wantShot && !lookCaptured) {
    await sleep(cfg.settleMs, signal)
    try {
      finalShot = await engine.screenshot({
        windowHandle: boundWindow?.handle,
        detail: args.detail ?? cfg.autoShot,
        maxLongEdge: cfg.maxLongEdge,
      })
      rememberShot(state, finalShot)
    } catch (error) {
      if (!boundWindow?.handle) throw error
      windowRecaptureError = `Window ${boundWindow.handle} could not be recaptured after the batch (${error instanceof Error ? error.message : String(error)}); showing the full screen instead.`
      finalShot = await engine.screenshot({ detail: args.detail ?? cfg.autoShot, maxLongEdge: cfg.maxLongEdge })
      rememberShot(state, finalShot)
    }
    if (finalShot.foreground) state.foreground = finalShot.foreground
  } else if (wantShot && finalShot?.foreground) {
    state.foreground = finalShot.foreground
  }

  // Codex's action+refresh loop in one call: optionally return the fresh AX
  // state (with focused_element / selected_text) alongside the new frame.
  if (args.return_state === true) {
    let treeHandle = finalShot?.windowHandle
      ?? (finalShot ? finalShot.foreground?.handle : undefined)
      ?? boundWindow?.handle
    if (!treeHandle) {
      try { treeHandle = (await engine.foreground())?.handle } catch { /* handled below */ }
    }
    if (treeHandle) {
      try {
        finalTree = await engine.inspectUi({
          mode: 'tree',
          handle: String(treeHandle),
          depth: args.depth ?? 6,
          max: args.max ?? 120,
          format: 'json',
        })
      } catch (error) {
        finalTreeError = error instanceof Error ? error.message : String(error)
      }
    } else {
      finalTreeError = 'no target window could be resolved'
    }
  }

  let finalObs
  if (finalShot || finalTree) {
    // Bind to the window the frame/state actually belongs to. A full-screen
    // verdict stays unbound unless return_state resolved its foreground window.
    const obsHandle = finalTree?.window?.handle !== undefined
      ? String(finalTree.window.handle)
      : (finalShot?.windowHandle ?? undefined)
    finalObs = beginObservation(state, {
      shot: finalShot,
      tree: finalTree,
      handle: obsHandle,
      title: finalTree?.window?.title,
    })
  }

  const bits = []
  if (finalObs) bits.push(observationHeader(finalObs))
  if (windowRecaptureError) bits.push(windowRecaptureError)
  if (lines.length) bits.push(lines.join('\n'))
  if (failed) bits.push(failed)
  if (outcomeUnknown) {
    bits.push('OUTCOME_UNKNOWN: the failed step may already have reached the app. Do not replay it blindly; inspect the fresh state above (or call desktop_read kind:"state") and decide from what actually changed.')
  }
  if (finalShot && typeof finalShot.changedPercent === 'number') {
    bits.push(finalShot.changedPercent < 0.05
      ? `Screen changed only ${finalShot.changedPercent.toFixed(2)}%: the action had no visible effect, so re-look before continuing.`
      : `Screen changed ${finalShot.changedPercent.toFixed(2)}% since your previous view.`)
  }
  if (finalTree) bits.push(formatTree(finalTree, finalShot ?? state.lastShot))
  if (finalTreeError) bits.push(`return_state failed: ${trim(finalTreeError, 300)}`)
  if (interacted && !finalObs) {
    bits.push('No new observation was returned (look:false / autoShot off), so the previous observation is now stale. Call desktop_read { kind: "state" } before the next coordinate or element action.')
  }
  bits.push(await autoNoteText(key, cfg, state, interacted && !failed))

  let image
  if (finalShot && cfg.autoShot !== 'off') {
    const vision = await supportsVision(ctx, exec.agent, signal)
    if (vision) image = await attach(ctx, finalShot)
  }
  if (!bits.length) bits.push('Nothing to do.')
  if (image) bits.push(`Screenshot ${finalShot.width}x${finalShot.height} attached; the next coordinates are its pixels. Cite ${finalObs?.id ?? 'its observation_id'} when acting on them.`)
  return { text: bits.filter(Boolean).join('\n'), ...(image ? { image } : {}) }
}

function pausedText(latch) {
  const reason = latch?.reason ? ` (${latch.reason})` : ''
  return `Control is paused${reason}: no input was sent. Ask the user whether to continue, then call desktop_session with action "resume" and user_confirmed true.`
}

// ---------------------------------------------------------------------------
// tools
// ---------------------------------------------------------------------------

function supportsVision(ctx, agent, signal) {
  const route = agent?.session?.requestHeader?.()?.config ?? agent?.options
  const provider = route?.provider
  const model = route?.model
  const llm = ctx.get('llm')
  if (!provider || !model || typeof llm?.resolveModelInfo !== 'function') return Promise.resolve(true)
  return llm.resolveModelInfo(provider, model, signal)
    .then((info) => info.inputModalities === undefined || info.inputModalities.includes('image'))
    .catch(() => true)
}

function card(title) {
  return { card: 'generic', title, kind: 'other' }
}

function createTools(ctx, cfg) {
  const desktop = {
    name: 'desktop',
    description:
      'Act on Windows after observing (Codex-CUA loop). Call desktop_read {kind:"state"} first; it returns an observation_id, a screenshot, and optionally the AX tree. '
      + 'Then call desktop with that observation_id: every step with x/y or element MUST cite the observation that produced it, or the plugin refuses before sending input. '
      + 'After a desktop call that returns a screenshot you get a fresh observation_id; old ids, coordinates and element ids are stale. '
      + 'Coordinates are pixels of that observation\'s screenshot (window-relative for a window state), converted by the plugin — never rescale them yourself. '
      + 'Pointer input is background by default: the user\'s cursor does not move and no window is forced to the front. Typing/keys still need the target foreground; activate first. '
      + 'Prefer target (control name, resolved live) or element (id from the cited observation tree) over coordinates; target also reaches covered controls. '
      + 'Each call returns a verdict frame + frame-diff %; changed_percent below 0.05 means no visible effect, so re-observe before retrying. '
      + 'After a failed step that may have been sent, treat the outcome as unknown and inspect fresh state instead of replaying. The Windows/Meta key is blocked by default.',
    parameters: {
      steps: {
        type: 'array',
        description: 'Ordered steps; the batch stops at the first failure. Each step may use target or element instead of coordinates.',
        items: { type: 'object', additionalProperties: false, required: ['action'], properties: STEP_PROPERTIES },
      },
      required: ['steps'],
      mode: {
        type: 'string',
        enum: ['auto', 'physical'],
        description: 'auto (default) injects in the background and never moves the user\'s mouse. physical drives the real cursor and may take the foreground; use it only when an app ignores background input and the user is away.',
      },
      look: { type: 'boolean', description: 'Take the verdict screenshot at the end; default true. Set false when you will read text with desktop_read instead.' },
      detail: { type: 'string', enum: ['high', 'low'], description: 'Verdict screenshot detail; default from config.' },
      budget_ms: { type: 'integer', description: 'Stop and report what already ran after this much time.' },
      observation_id: { type: 'string', description: 'Required for x/y and element steps: the observation_id from desktop_read state/tree or the previous desktop verdict. Missing or stale ids are refused before input.' },
      return_state: { type: 'boolean', description: 'Action+refresh in one call: after the steps also return a fresh AX tree (with focused element/selected text) under the new observation_id.' },
      depth: { type: 'integer', description: 'return_state: AX depth; default 6.' },
      max: { type: 'integer', description: 'return_state: max AX elements; default 120.' },
      capture_id: { type: 'string', description: 'Legacy explicit frame id; must equal the current screenshot capture id or the call is refused before input.' },
    },
    output: shotOutput,
    timeoutMs: 18e5,
    isConcurrencySafe: () => false,
    async execute(args, exec) {
      try {
        return await runDesktop(args, exec, ctx, cfg)
      } catch (error) {
        if (exec.signal?.aborted) throw error
        const detail = error instanceof Error ? error.message : String(error)
        if (stepsMayInput(args?.steps)) {
          return {
            text: 'OUTCOME_UNKNOWN: desktop stopped without a verified result, so input in this batch may already have reached the app. '
              + 'Do not replay it blindly: call desktop_read { kind: "state", include_text: true } and inspect what changed first. '
              + `Detail: ${detail}`,
          }
        }
        return { text: `desktop failed before any input: ${detail}` }
      }
    },
    presentCall: (args) => {
      const steps = Array.isArray(args?.steps) ? args.steps : []
      const first = steps[0]?.action ?? 'step'
      return card(steps.length > 1 ? `电脑操作 · ${first} 等 ${steps.length} 步` : `电脑操作 · ${first}`)
    },
  }

  const desktopRead = {
    name: 'desktop_read',
    description:
      'Observe before acting. kind:"state" is the Codex-style observation cell: it captures one window (default the foreground window) and optionally returns its UI Automation tree, focused element and selected text; '
      + 'the result carries an observation_id, a screenshot you can see, and coordinates relative to that screenshot. '
      + 'kind:"tree" returns an AX-only observation (its observation_id licenses element steps, not coordinate steps). '
      + 'kind:"windows" lists handles, kind:"point" inspects what is under a screenshot point, kind:"cursor" probes liveness. '
      + 'Coordinates and element ids are valid only for the single observation that produced them.',
    parameters: {
      kind: { type: 'string', enum: ['state', 'windows', 'tree', 'point', 'cursor'], description: 'state: window screenshot + optional AX tree. windows/tree/point/cursor as before.' },
      required: ['kind'],
      handle: { type: 'string', description: 'state/tree: window handle from kind "windows"; default the foreground window for state, resolved foreground for tree.' },
      include_screenshot: { type: 'boolean', description: 'state: capture and attach a screenshot of the window; default true.' },
      include_text: { type: 'boolean', description: 'state: also return the UI Automation tree, focused element and selected text; default false. AX-only observations do not license coordinate input.' },
      detail: { type: 'string', enum: ['high', 'low'], description: 'state: screenshot detail; default high.' },
      x: { type: 'number', description: 'point: x in pixels of your last screenshot.' },
      y: { type: 'number', description: 'point: y in the same pixel space.' },
      depth: { type: 'integer', description: 'state/tree: how deep to walk; default 6.' },
      max: { type: 'integer', description: 'state/tree: stop after this many elements; default 120.' },
      actionable_only: { type: 'boolean', description: 'state/tree: only elements you can click or type into.' },
    },
    output: shotOutput,
    timeoutMs: 12e5,
    isConcurrencySafe: () => true,
    async execute(args, exec) {
      const key = sessionKeyOf(exec)
      const state = stateOf(key)
      const kind = String(args.kind ?? '')
      if (kind === 'cursor') {
        const probe = await engine.probe()
        return { text: probe.ok ? `Cursor at screen ${probe.cursor.x},${probe.cursor.y}.` : `Cursor unavailable: ${probe.error ?? 'unknown reason'}` }
      }
      if (kind === 'windows') return { text: formatWindows(await engine.windows()) }
      if (kind === 'point') {
        const point = toScreen({ x: args.x, y: args.y }, state.lastShot)
        return { text: trim(JSON.stringify(await engine.inspectUi({ mode: 'point', x: point.x, y: point.y }), null, 2), 6000) }
      }
      if (kind === 'state') {
        let handle = args.handle !== undefined && args.handle !== null && args.handle !== '' ? String(args.handle) : undefined
        const wantShot = args.include_screenshot !== false
        const wantText = args.include_text === true
        if (!wantShot && !wantText) throw new Error('state needs include_screenshot (default true) or include_text: true')
        let shot
        let treeResult
        if (!handle && wantShot) {
          const fg = await engine.foreground()
          if (!fg?.handle) throw new Error('state: no foreground window could be resolved; pass a handle from desktop_read kind:"windows"')
          handle = fg.handle
        }
        if (wantShot) {
          try {
            shot = await engine.screenshot({
              windowHandle: handle,
              detail: args.detail ?? 'high',
              maxLongEdge: cfg.maxLongEdge,
            })
          } catch (error) {
            throw new Error(`state: window capture failed for ${handle}: ${error instanceof Error ? error.message : String(error)}. `
              + 'Refresh handles with desktop_read kind:"windows", or omit handle to follow the foreground window.')
          }
          rememberShot(state, shot)
        }
        if (wantText) {
          treeResult = await engine.inspectUi({
            mode: 'tree',
            handle,
            depth: args.depth ?? 6,
            max: args.max ?? 120,
            actionableOnly: args.actionable_only === true,
            format: 'json',
          })
          if (!handle && treeResult?.window?.handle !== undefined) handle = String(treeResult.window.handle)
        }
        const obs = beginObservation(state, {
          shot,
          tree: treeResult,
          handle,
          title: treeResult?.window?.title ?? shot?.windowTitle,
        })
        const parts = [observationHeader(obs)]
        if (shot?.captureWarning) parts.push(`CAPTURE WARNING: ${shot.captureWarning}`)
        if (obs.occluded) {
          parts.push('This window is obscured/cloaked. Coordinate steps citing this observation will be refused; use target/element addressing, or activate it and re-observe.')
        }
        if (treeResult) parts.push(formatTree(treeResult, shot ? state.lastShot : null))
        let image
        if (shot) {
          const vision = await supportsVision(ctx, exec.agent, exec.signal)
          if (vision) image = await attach(ctx, shot)
        }
        if (image) parts.push(`Screenshot ${shot.width}x${shot.height} attached (pixels = window-relative coordinates). Cite ${obs.id} in desktop; old observation ids are refused before input.`)
        return { text: parts.join('\n'), ...(image ? { image } : {}) }
      }
      if (kind === 'tree') {
        const result = await engine.inspectUi({
          mode: 'tree',
          handle: args.handle,
          depth: args.depth ?? 6,
          max: args.max ?? 120,
          actionableOnly: args.actionable_only === true,
          format: 'json',
        })
        const obs = beginObservation(state, {
          tree: result,
          handle: result?.window?.handle !== undefined ? String(result.window.handle) : undefined,
          title: result?.window?.title,
        })
        return { text: `${observationHeader(obs)}\n${formatTree(result, null)}` }
      }
      throw new Error(`unknown kind "${kind}"`)
    },
    presentCall: (args) => card(`电脑读取 · ${args?.kind ?? ''}`),
  }

  const desktopSession = {
    name: 'desktop_session',
    description:
      'Control-session housekeeping: whether control is paused, resume after the user agreed, grant or revoke an application, and read an app\'s operating notes. '
      + 'Input only reaches granted applications; the Harness itself, password managers, the lock screen and UAC consent are never controllable.',
    parameters: {
      action: { type: 'string', enum: ['status', 'resume', 'stop', 'access', 'skill'], description: 'status | resume | stop | access | skill.' },
      required: ['action'],
      app: { type: 'string', description: 'access: application, e.g. "notepad.exe" or "记事本". skill: whose notes to read.' },
      grant: { type: 'boolean', description: 'access: true grants, false denies.' },
      user_confirmed: { type: 'boolean', description: 'resume: true only when the user explicitly said to continue.' },
    },
    output: textOutput,
    timeoutMs: 12e5,
    isConcurrencySafe: () => true,
    async execute(args, exec) {
      const key = sessionKeyOf(exec)
      const state = stateOf(key)
      const action = String(args.action ?? '')
      if (action === 'status') {
        const latch = await engine.interruptState(key).catch(() => ({ latched: false }))
        const policy = await engine.policy({ action: 'status' }).catch(() => undefined)
        const age = state.lastShot ? `${Math.round((nowMs() - state.lastShot.at) / 1000)}s ago` : 'none'
        const obs = state.observation
        const obsLine = obs
          ? `${obs.id} ${obs.handle ? `window ${displayHandle(obs.handle)}${obs.title ? ` "${trim(obs.title, 60)}"` : ''}` : 'full screen'}${obs.hasScreenshot ? '' : ' (AX only)'}${obs.tree ? ' + tree' : ''}`
          : 'none'
        return {
          text: [
            `control: ${latch?.latched ? `paused (${latch.reason ?? 'takeover'})` : 'active'}`,
            `observation: ${obsLine}`,
            `last screenshot: ${age}${state.lastShot ? ` (${state.lastShot.width}x${state.lastShot.height})` : ''}`,
            `overlay: ${cfg.overlay ? (state.hudVisible ? 'shown' : 'available') : 'off'}`,
            `granted: ${describeList(policy?.allow)}`,
            `denied: ${describeList(policy?.deny)}`,
            policy?.allow_all ? 'allow list skipped: DSH_CVC_ALLOW_ALL is set' : '',
          ].filter(Boolean).join('\n'),
        }
      }
      if (action === 'resume') {
        if (args.user_confirmed !== true) {
          return { text: 'Resume needs the user to agree first. Ask them, then call resume with user_confirmed true.' }
        }
        const cleared = await engine.clearInterrupt(key).catch(() => ({ cleared: false }))
        await engine.hud('state working').catch(() => {})
        return { text: cleared?.cleared ? `Control resumed (cleared: ${cleared.reason ?? 'pause'}).` : 'Control resumed.' }
      }
      if (action === 'stop') {
        await engine.clearInterrupt(key).catch(() => {})
        await engine.hud('hide').catch(() => {})
        state.hudVisible = false
        state.observation = undefined
        state.lastShot = undefined
        return { text: 'Control ended and the overlay is hidden. Nothing is injected until the next desktop call.' }
      }
      if (action === 'access') {
        const app = String(args.app ?? '').trim()
        if (!app) {
          const policy = await engine.policy({ action: 'status' })
          return { text: `granted: ${describeList(policy?.allow)}\ndenied: ${describeList(policy?.deny)}` }
        }
        const exe = normalizeApp(app)
        if (args.grant === undefined) {
          const policy = await engine.policy({ action: 'status' })
          const allowed = (Array.isArray(policy?.allow) ? policy.allow : []).map((item) => normalizeApp(item)).includes(exe)
          return { text: `${exe} is ${allowed ? 'granted' : 'not granted'}. Pass grant true or false to change it.` }
        }
        await engine.policy({ action: args.grant ? 'allow' : 'deny', app: exe })
        return { text: `${exe} ${args.grant ? 'granted' : 'denied'}.` }
      }
      if (action === 'skill') {
        const id = resolveApp(String(args.app ?? ''))
        if (!id) return { text: `Known notes: ${knownApps().join(', ')}` }
        const note = await noteText(id, SKILL_DIR)
        return { text: note ? `Notes for ${id}:\n\n${trim(note, 4000)}` : `No note for "${args.app}". Known notes: ${knownApps().join(', ')}` }
      }
      throw new Error(`unknown action "${action}"`)
    },
    presentCall: (args) => card(`电脑会话 · ${args?.action ?? ''}`),
  }

  return [desktop, desktopRead, desktopSession]
}

// ---------------------------------------------------------------------------
// plugin
// ---------------------------------------------------------------------------

/**
 * Test seam: the tool factory and the pure planning helpers, so
 * `test/plugin-smoke.mjs` can exercise them without a Harness context.
 * Not part of the plugin's API.
 * @internal
 */
export const internals = {
  DEFAULTS, createTools, planSegments, stepToEngine, toScreen, toViewPoint,
  beginObservation, validateObservation, assertKeyAllowed, staleObservationText,
  canonicalHandle, stateOf, resetSessions: () => sessions.clear(),
}

/**
 * @param {import('@deepseek-ai/cordis').Context} ctx
 * @param {Partial<typeof DEFAULTS>|undefined} config
 */
export function apply(ctx, config) {
  const cfg = { ...DEFAULTS, ...(config ?? {}) }
  for (const tool of createTools(ctx, cfg)) {
    ctx.effect(() => ctx.tools.register(tool), `computer-control: tool ${tool.name}`)
  }

  const blocked = Array.isArray(cfg.blockedApps) ? cfg.blockedApps : []
  if (blocked.length > 0) {
    ctx.effect(() => {
      let alive = true
      void (async () => {
        for (const app of blocked) {
          if (!alive) return
          try {
            await engine.policy({ action: 'deny', app: normalizeApp(app) })
          } catch {
            /* the engine still refuses unlisted apps */
          }
        }
      })()
      return () => {
        alive = false
      }
    }, 'computer-control: blocked apps')
  }

  ctx.effect(() => () => {
    for (const state of sessions.values()) {
      if (state.hudTimer) clearTimeout(state.hudTimer)
    }
    sessions.clear()
    void engine.dispose().catch(() => {})
  }, 'computer-control: teardown')
}
