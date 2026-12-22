#!/usr/bin/env node
/**
 * Plugin-level smoke test. Runs without a Harness: it fakes the context the
 * tools need and calls the real engine bridge, so a pass here means the
 * merge logic and the live desktop are both usable.
 *
 *   node test/plugin-smoke.mjs
 */
import { internals } from '../lib/index.js'

const { DEFAULTS, createTools, planSegments, stepToEngine, toScreen } = internals

const results = []
function check(name, ok, detail = '') {
  results.push({ name, ok, detail })
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`)
}

const fakeAttachments = {
  async saveImage(input) {
    return {
      attachmentId: `smoke-${Date.now()}`,
      mediaType: input.mediaType,
      bytes: input.data.length,
      width: 32,
      height: 32,
      name: input.name,
    }
  },
}

const ctx = {
  get(key) {
    return key === 'attachments' ? fakeAttachments : undefined
  },
}

const controller = new AbortController()
const exec = {
  agent: { session: { id: 'smoke', requestHeader: () => ({ config: {} }) } },
  signal: controller.signal,
}

// --- pure logic ------------------------------------------------------------
const tools = createTools(ctx, { ...DEFAULTS })
check('three tools registered', tools.length === 3, tools.map((tool) => tool.name).join(', '))
for (const tool of tools) {
  check(`schema ${tool.name}`, typeof tool.parameters === 'object' && typeof tool.output?.render === 'function')
}

const segments = planSegments([
  { action: 'click', x: 1, y: 2 },
  { action: 'wait', until: 'window:保存' },
  { action: 'text', text: 'a' },
  { action: 'look' },
])
check('segments split at wait/look', segments.map((segment) => segment.kind).join('|') === 'engine|wait|engine|look', segments.map((segment) => segment.kind).join('|'))

const view = { coordinateMapping: { scale_x: 2.5, scale_y: 2.5 } }
check('coordinate conversion', toScreen({ x: 100, y: 40 }, view).x === 250 && toScreen({ x: 100, y: 40 }, view).y === 100)

const engineStep = stepToEngine({ action: 'double_click', x: 10, y: 20 }, { view, provenanceId: 'abc', mode: 'auto' })
check('double_click becomes click count 2', engineStep.action === 'click' && engineStep.count === 2 && engineStep.x === 25 && engineStep.y === 50, JSON.stringify(engineStep))
check('exact capture id attached (not a loose provenance flag)', engineStep.captureId === 'abc')

let threw = false
try {
  stepToEngine({ action: 'click' }, { view, provenanceId: undefined, mode: 'auto' })
} catch {
  threw = true
}
check('click without coordinates or target throws', threw)

const physical = stepToEngine({ action: 'key', key: 'ENTER' }, { view, provenanceId: undefined, mode: 'physical' })
check('physical mode forwarded', physical.mode === 'physical')

// --- live engine -----------------------------------------------------------
const [desktop, desktopRead, desktopSession] = tools

try {
  const verdict = await desktopRead.execute({ kind: 'cursor' }, exec)
  check('desktop_read cursor', /Cursor at screen \d+,\d+/.test(verdict.text) || /unavailable/.test(verdict.text), verdict.text)
} catch (error) {
  check('desktop_read cursor', false, String(error))
}

try {
  const windows = await desktopRead.execute({ kind: 'windows' }, exec)
  check('desktop_read windows', windows.text.length > 0, `${windows.text.split('\n').length} line(s)`)
} catch (error) {
  check('desktop_read windows', false, String(error))
}

try {
  const result = await desktop.execute({ steps: [{ action: 'sleep', ms: 80 }], look: false }, exec)
  check('desktop sleep step', /#1 sleep/.test(result.text), result.text.slice(0, 120))
} catch (error) {
  check('desktop sleep step', false, String(error))
}

try {
  const result = await desktop.execute({ steps: [{ action: 'sleep', ms: 80 }] }, exec)
  const hasImage = result.image !== undefined
  const hasDiff = /Screen changed/.test(result.text)
  check('desktop verdict screenshot', hasImage || /Screenshot/.test(result.text) || /cannot view images/.test(result.text), `image=${hasImage} diff=${hasDiff}`)
} catch (error) {
  check('desktop verdict screenshot', false, String(error))
}

try {
  const status = await desktopSession.execute({ action: 'status' }, exec)
  check('desktop_session status', /control:/.test(status.text), status.text.split('\n')[0])
} catch (error) {
  check('desktop_session status', false, String(error))
}

const failed = results.filter((result) => !result.ok)
console.log(`\n${results.length - failed.length}/${results.length} passed`)
process.exit(failed.length === 0 ? 0 : 1)
