#!/usr/bin/env node
/**
 * Codex-CUA observation-contract smoke test.
 *
 * Pure section: no desktop touched. Live section: read-only observations plus
 * sleep-only batches; it never clicks/types into any real window. Refusals are
 * verified by their structured error codes and by checking the session state
 * was not advanced by input.
 *
 *   node test/codex-contract-smoke.mjs
 */
import { internals } from '../lib/index.js'

const {
  DEFAULTS, createTools, beginObservation, validateObservation, assertKeyAllowed,
  stepToEngine, toScreen, toViewPoint, stateOf, resetSessions,
} = internals

const results = []
const check = (name, ok, detail = '') => {
  results.push({ name, ok: Boolean(ok) })
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`)
}

// ---------------------------------------------------------------------------
// Pure observation contract
// ---------------------------------------------------------------------------
resetSessions()
const state = stateOf('pure')
const cfg = { ...DEFAULTS }

const fakeShot = (extra = {}) => ({
  captureId: 'cap-1',
  coordinateMapping: { scale_x: 2, scale_y: 2, mode: 'window' },
  width: 400,
  height: 300,
  capturedRect: { x: 100, y: 50, width: 800, height: 600 },
  imagePath: 'x.png',
  windowHandle: '0x00AB',
  windowTitle: 'Demo',
  windowOccluded: false,
  foreground: { handle: '0xAB', class: 'Demo', title: 'Demo' },
  ...extra,
})

const shotObs = beginObservation(state, { shot: fakeShot(), handle: '0x00AB' })
check('observation id mints and binds window', /^obs-\d+$/.test(shotObs.id) && internals.canonicalHandle(shotObs.handle) === '0xab', `${shotObs.id} ${shotObs.handle}`)
check('screenshot observation carries frame', shotObs.hasScreenshot === true && shotObs.windowShot === true && shotObs.width === 400)

const click = [{ action: 'click', x: 20, y: 30 }]
check('missing observation_id refused for coordinates', validateObservation(click, state, undefined, cfg).code === 'MISSING_OBSERVATION')
check('stale observation_id refused', validateObservation(click, state, 'obs-999', cfg).code === 'STALE_OBSERVATION')
check('valid observation_id licenses coordinates', validateObservation(click, state, shotObs.id, cfg).ok === true)
check('screenshot-only obs rejects element id', validateObservation([{ action: 'click', element: '0.1' }], state, shotObs.id, cfg).code === 'NO_TREE')

const axObs = beginObservation(state, {
  tree: { window: { handle: 171, title: 'Demo' }, elements: [{ id: '0.1', name: 'Save' }, { id: '0.2', name: 'Cancel' }] },
  handle: '171',
})
check('AX-only observation has no frame', axObs.hasScreenshot === false && axObs.tree?.ids.size === 2)
check('AX-only observation refuses coordinate input', validateObservation(click, state, axObs.id, cfg).code === 'NO_SCREENSHOT')
check('AX-only observation licenses a listed element', validateObservation([{ action: 'click', element: '0.1' }], state, axObs.id, cfg).ok === true)
check('element id outside the latest tree refused', validateObservation([{ action: 'click', element: '9.9' }], state, axObs.id, cfg).code === 'STALE_ELEMENT')

const occludedObs = beginObservation(state, {
  shot: fakeShot({ windowOccluded: true, captureWarning: 'PrintWindow used' }),
  tree: { window: { handle: '0x00AB' }, elements: [{ id: '0.1' }] },
  handle: '0x00AB',
})
check('occluded window refuses coordinate input', validateObservation(click, state, occludedObs.id, cfg).code === 'OCCLUDED_WINDOW')
check('occluded window still allows element addressing', validateObservation([{ action: 'click', element: '0.1' }], state, occludedObs.id, cfg).ok === true)

state.observation = undefined
check('no observation at all refused', validateObservation(click, state, undefined, cfg).code === 'MISSING_OBSERVATION')
check('explicit stale id after invalidation refused', validateObservation([{ action: 'text', text: 'hi' }], state, 'obs-1', cfg).code === 'STALE_OBSERVATION')

let blocked = false
try { assertKeyAllowed({ action: 'key', key: 'WIN' }, cfg) } catch (e) { blocked = e.code === 'BLOCKED_KEY' }
check('Win key blocked by default', blocked)
let blockedChord = false
try { assertKeyAllowed({ action: 'key', key: 'R', modifiers: 'CTRL,WIN' }, cfg) } catch (e) { blockedChord = e.code === 'BLOCKED_KEY' }
check('chord containing Win blocked', blockedChord)
let allowedCtrl = true
try { assertKeyAllowed({ action: 'key', key: 'R', modifiers: 'CTRL,SHIFT' }, cfg) } catch { allowedCtrl = false }
check('ordinary Ctrl/Shift chord still allowed', allowedCtrl)
let optOut = true
try { assertKeyAllowed({ action: 'key', key: 'WIN' }, { ...cfg, blockSystemKeys: false }) } catch { optOut = false }
check('blockSystemKeys:false opts out explicitly', optOut)

const view = { coordinateMapping: { scale_x: 2, scale_y: 2 }, capturedRect: { x: 100, y: 50, width: 800, height: 600 } }
const screenPoint = toScreen({ x: 25, y: 40 }, view)
const backPoint = toViewPoint(screenPoint, view)
check('screenshot<->screen mapping round-trips', screenPoint.x === 150 && screenPoint.y === 130 && backPoint.x === 25 && backPoint.y === 40)
check('stepToEngine cites exact captureId', stepToEngine({ action: 'click', x: 10, y: 20 }, { view, provenanceId: 'cap-1', mode: 'auto' }).captureId === 'cap-1')
const boundStep = stepToEngine({ action: 'click', target: '保存' }, { view, provenanceId: 'cap-1', mode: 'auto', observationHandle: '0x00AB' })
check('observation window becomes default target for semantic click', boundStep.name === '保存' && boundStep.hwnd === '0x00AB')
const explicitHandle = stepToEngine({ action: 'click', target: '保存', handle: '0xCC' }, { view, provenanceId: 'cap-1', mode: 'auto', observationHandle: '0x00AB' })
check('explicit step.handle overrides observation binding', explicitHandle.hwnd === '0xCC')

// ---------------------------------------------------------------------------
// Live section (read-only + sleep-only)
// ---------------------------------------------------------------------------
const attachments = {
  async saveImage(input) {
    return { attachmentId: `contract-${Date.now()}`, mediaType: input.mediaType, bytes: input.data.length, width: 1, height: 1, name: input.name }
  },
}
const ctx = { get: (key) => (key === 'attachments' ? attachments : undefined) }
const exec = {
  agent: { session: { id: 'codex-contract-smoke', requestHeader: () => ({ config: {} }) } },
  signal: new AbortController().signal,
}
const [desktop, desktopRead] = createTools(ctx, { ...DEFAULTS, overlay: false })
const liveState = stateOf('codex-contract-smoke')

try {
  const stateOut = await desktopRead.execute({ kind: 'state', include_text: true, depth: 4, max: 40 }, exec)
  const m = /observation_id: (obs-\d+)/.exec(stateOut.text)
  check('desktop_read state returns observation_id + AX tree', Boolean(m) && /tree included/.test(stateOut.text), m?.[1])
  check('desktop_read state attaches screenshot to a vision model', Boolean(stateOut.image))
  check('state observation has frame + tree internally', liveState.observation?.hasScreenshot === true && (liveState.observation?.tree?.ids.size ?? 0) > 0,
    `tree ids=${liveState.observation?.tree?.ids.size ?? 0} occluded=${liveState.observation?.occluded}`)

  const missing = await desktop.execute({ steps: [{ action: 'click', x: 5, y: 5 }] }, exec)
  check('live: coordinate action without observation_id is refused before input', /^MISSING_OBSERVATION/.test(missing.text), missing.text.slice(0, 60))
  const stale = await desktop.execute({ observation_id: 'obs-999', steps: [{ action: 'click', x: 5, y: 5 }] }, exec)
  check('live: wrong observation_id is refused before input', /^STALE_OBSERVATION/.test(stale.text), stale.text.slice(0, 60))

  const firstId = liveState.observation.id
  const verdict = await desktop.execute({ observation_id: firstId, steps: [{ action: 'sleep', ms: 20 }] }, exec)
  const m2 = /observation_id: (obs-\d+)/.exec(verdict.text)
  check('sleep-only batch mints fresh verdict observation', Boolean(m2) && m2[1] !== firstId && Boolean(verdict.image), `${firstId} -> ${m2?.[1]}`)
  check('previous observation id is now stale', /^STALE_OBSERVATION/.test((await desktop.execute({ observation_id: firstId, steps: [{ action: 'click', x: 5, y: 5 }] }, exec)).text))

  const blockedKey = await desktop.execute({ steps: [{ action: 'key', key: 'WIN', modifiers: 'CTRL' }] }, exec)
  check('live: Win chord rejected by policy before injection', /BLOCKED_KEY/.test(blockedKey.text), blockedKey.text.slice(0, 90))

  const withState = await desktop.execute({ observation_id: liveState.observation.id, steps: [{ action: 'sleep', ms: 20 }], return_state: true }, exec)
  check('return_state returns action+refresh under one new observation', /observation_id: obs-\d+/.test(withState.text) && /tree included/.test(withState.text) && (liveState.observation?.tree?.ids.size ?? 0) > 0,
    `tree ids=${liveState.observation?.tree?.ids.size ?? 0}`)
  check('return_state attaches the fresh verdict frame', Boolean(withState.image))

  const treeOut = await desktopRead.execute({ kind: 'tree', depth: 3, max: 20 }, exec)
  check('desktop_read tree is marked AX only', /AX only/.test(treeOut.text) && liveState.observation?.hasScreenshot === false)
  const coordAfterTree = await desktop.execute({ observation_id: liveState.observation.id, steps: [{ action: 'click', x: 5, y: 5 }] }, exec)
  check('coordinate input after AX-only read is refused', /^NO_SCREENSHOT/.test(coordAfterTree.text), coordAfterTree.text.slice(0, 60))
} catch (error) {
  check('live section completed', false, error instanceof Error ? `${error.message}\n${error.stack?.split('\n').slice(1, 4).join('\n')}` : String(error))
}

resetSessions()
const failed = results.filter((result) => !result.ok)
console.log(`\n${results.length - failed.length}/${results.length} passed`)
process.exit(failed.length === 0 ? 0 : 1)
