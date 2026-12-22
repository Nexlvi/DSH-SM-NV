#!/usr/bin/env node
/**
 * End-to-end smoke test for lib/engine.mjs against the real desktop.
 *
 *   node test/engine-smoke.mjs
 *
 * Prints `PASS|FAIL|SKIP <name> <evidence>` per item, then a summary, then exits
 * non-zero if anything failed. It opens ONE Notepad window, types an ASCII marker,
 * reads it back through UI Automation, and closes without saving. Nothing else is
 * touched, no system setting is changed, no message/form is submitted.
 */

import { spawnSync } from 'node:child_process'
import { writeFileSync, readFileSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import * as engine from '../lib/engine.mjs'

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const results = []
let notepadPid = null

function record(status, name, evidence) {
  results.push({ status, name, evidence })
  const line = status + ' ' + name + (evidence ? ' ' + evidence : '')
  console.log(line)
}

async function check(name, fn) {
  const t0 = Date.now()
  try {
    const evidence = await fn()
    record('PASS', name, '(' + (Date.now() - t0) + 'ms) ' + (evidence === undefined ? '' : String(evidence)))
    return true
  } catch (e) {
    record('FAIL', name, '(' + (Date.now() - t0) + 'ms) ' + (e && e.message ? e.message : String(e)))
    return false
  }
}

function skip(name, why) {
  record('SKIP', name, why)
}

function assert(cond, msg) {
  if (!cond) throw new Error(msg)
}

const info = engine.engineInfo()
console.log('# engine root      ' + info.root)
console.log('# runtimeDir       ' + info.runtimeDir)
console.log('# interruptDir     ' + info.interruptDir)
console.log('# powershell       ' + info.powershell)
console.log('# observationFile  ' + info.observationFile)
console.log('')

// ---------------------------------------------------------------------------
// 1. engineInfo (pure, synchronous)
// ---------------------------------------------------------------------------
await check('engineInfo', () => {
  assert(info.root && existsSync(info.root), 'root missing')
  for (const k of ['capture.ps1', 'inspect.ps1', 'input.ps1', 'act.ps1', 'policy.ps1']) {
    assert(existsSync(join(info.scriptsDir, k)), 'missing ' + k)
  }
  assert(info.interruptDir.startsWith(info.stateDir), 'interruptDir must live in stateDir')
  assert(!info.runtimeDir.startsWith(info.root), 'runtimeDir must NOT be inside the package')
  return 'scriptsDir ok, runtime outside package'
})

// ---------------------------------------------------------------------------
// 2. probe
// ---------------------------------------------------------------------------
let cursor = null
await check('probe', async () => {
  const r = await engine.probe()
  assert(r.ok === true, 'probe.ok=' + r.ok + ' ' + (r.error || ''))
  assert(r.cursor && typeof r.cursor.x === 'number', 'no cursor coords')
  cursor = r.cursor
  return 'cursor=' + cursor.x + ',' + cursor.y
})

// ---------------------------------------------------------------------------
// 3. screenshot (baseline: first frame of the scope => changedPercent null)
// ---------------------------------------------------------------------------
let shot1 = null
await check('screenshot', async () => {
  shot1 = await engine.screenshot()
  assert(shot1.imagePath && existsSync(shot1.imagePath), 'no png at ' + shot1.imagePath)
  assert(shot1.width > 0 && shot1.height > 0, 'bad size ' + shot1.width + 'x' + shot1.height)
  assert(/^[0-9a-f]{6,}$/i.test(shot1.captureId || ''), 'bad captureId ' + shot1.captureId)
  const cm = shot1.coordinateMapping
  assert(cm && typeof cm.scale_x === 'number' && typeof cm.scale_y === 'number', 'no coordinateMapping')
  assert(shot1.changedPercent === null, 'first frame should be null, got ' + shot1.changedPercent)
  return shot1.width + 'x' + shot1.height + ' id=' + shot1.captureId +
    ' scale=' + cm.scale_x + '/' + cm.scale_y +
    ' changed=null(first) fg=' + (shot1.foreground ? shot1.foreground.class : 'none')
})

await check('screenshot.captureId == observation.capture_id', async () => {
  assert(existsSync(info.observationFile), 'no observation file at ' + info.observationFile)
  // capture.ps1 writes it with `Set-Content -Encoding UTF8`, which on PowerShell
  // 5.1 means UTF-8 **with BOM**. JSON.parse rejects the BOM, so strip it.
  const obs = JSON.parse(readFileSync(info.observationFile, 'utf8').replace(/^\uFEFF/, ''))
  assert(obs.capture_id === shot1.captureId,
    'mismatch: observation=' + obs.capture_id + ' returned=' + shot1.captureId)
  return 'both=' + obs.capture_id + ' (BOM stripped)'
})

await check('screenshot.foreground', async () => {
  assert(shot1.foreground, 'no foreground on first shot')
  const fg = shot1.foreground
  assert(/^0x[0-9A-F]+$/.test(fg.handle), 'handle not hex: ' + fg.handle)
  assert(fg.pid > 0, 'pid missing')
  return fg.handle + ' ' + fg.class + ' pid=' + fg.pid + ' title="' + String(fg.title).slice(0, 40) + '"'
})

await check('screenshot.changedPercent (2nd frame is a number)', async () => {
  const s2 = await engine.screenshot()
  assert(typeof s2.changedPercent === 'number',
    'expected a number, got ' + JSON.stringify(s2.changedPercent))
  return 'changedPercent=' + s2.changedPercent
})

await check('screenshot(region) + scale', async () => {
  const r = await engine.screenshot({ region: [0, 0, 400, 300], detail: 'low' })
  assert(r.width === 200 && r.height === 150, 'expected 200x150, got ' + r.width + 'x' + r.height)
  assert(r.capturedRect.x === 0 && r.capturedRect.width === 400, 'bad capturedRect ' + JSON.stringify(r.capturedRect))
  return r.width + 'x' + r.height + ' capturedRect=' + JSON.stringify(r.capturedRect)
})

await check('screenshot(maxLongEdge) measures the desktop instead of guessing', async () => {
  const r = await engine.screenshot({ maxLongEdge: 800 })
  const longEdge = Math.max(r.width, r.height)
  assert(Math.abs(longEdge - 800) <= 2, 'long edge ' + longEdge + ' != ~800')
  assert(r.coordinateMapping.scale_x > 1, 'scale_x should be >1 when downscaled')
  return r.width + 'x' + r.height + ' longEdge=' + longEdge + ' scale=' + r.coordinateMapping.scale_x
})

// ---------------------------------------------------------------------------
// 4. windows
// ---------------------------------------------------------------------------
let winList = []
await check('windows', async () => {
  const r = await engine.windows()
  assert(Array.isArray(r.windows) && r.windows.length > 0, 'no windows')
  winList = r.windows
  const sample = r.windows[0]
  assert(typeof sample.handle === 'string', 'handle must be a string')
  assert(typeof sample.pid === 'number', 'pid must be a number')
  assert(sample.rect && typeof sample.rect.width === 'number', 'rect missing')
  assert(typeof r.capturedAt === 'number', 'capturedAt must be epoch ms')
  return r.windows.length + ' windows, sample class=' + sample.class
})

// ---------------------------------------------------------------------------
// 5. inspectUi tree + point
// ---------------------------------------------------------------------------
let hostWindow = null
await check('inspectUi(tree)', async () => {
  hostWindow = winList.find((w) => w.title.includes('DSH')) || winList.find((w) => w.class.includes('Chrome')) || winList[0]
  assert(hostWindow, 'no window to inspect')
  const tree = await engine.inspectUi({ handle: hostWindow.handle, depth: 3, max: 40, format: 'json' })
  assert(tree.ok === true, 'ok=false')
  assert(Array.isArray(tree.elements), 'no elements array')
  assert(typeof tree.element_count === 'number', 'no element_count')
  const withCp = tree.elements.filter((e) => e.click_point)
  return 'handle=' + hostWindow.handle + ' elements=' + tree.element_count +
    ' clickPoints=' + withCp.length + ' truncated=' + tree.truncated
})

await check('inspectUi(tree, compact)', async () => {
  const tree = await engine.inspectUi({ handle: hostWindow.handle, depth: 2, max: 10, format: 'compact' })
  assert(typeof tree.tree === 'string', 'compact tree must be a string')
  return 'first line: ' + String(tree.tree).split('\n')[0].slice(0, 60)
})

await check('inspectUi(point)', async () => {
  const pt = { x: cursor.x, y: cursor.y }
  const r = await engine.inspectUi({ mode: 'point', x: pt.x, y: pt.y })
  assert(r.ok === true, 'ok=false')
  assert(r.mode === 'point', 'mode=' + r.mode)
  assert(r.window && r.window.handle, 'no window in point result')
  return 'at ' + pt.x + ',' + pt.y + ' -> class=' + r.window.class
})

await check('inspectUi(tree) with no handle resolves the foreground window', async () => {
  const r = await engine.inspectUi({ depth: 2, max: 8, format: 'compact' })
  assert(r.ok === true, 'ok=false')
  assert(r.window && r.window.handle, 'no window resolved')
  return 'resolved handle=' + r.window.handle + ' class=' + r.window.class +
    ' title="' + String(r.window.title).slice(0, 30) + '"'
})

// ---------------------------------------------------------------------------
// 6. act: one sleep step (latency) + one capture step
// ---------------------------------------------------------------------------
const SLEEP_MS = 300
let lastActWall = 0
await check('act(sleep) latency', async () => {
  const t0 = Date.now()
  const r = await engine.act({ steps: [{ action: 'sleep', ms: SLEEP_MS }], budgetMs: 0 })
  const wall = Date.now() - t0
  assert(r.ok === true, 'ok=false exit=' + r.exitCode + ' ' + (r.error || ''))
  assert(r.results.length === 1 && r.results[0].verb === 'sleep', 'bad results ' + JSON.stringify(r.results))
  assert(r.results[0].ms_slept === SLEEP_MS, 'ms_slept=' + r.results[0].ms_slept)
  lastActWall = wall
  return 'wall=' + wall + 'ms overhead~' + (wall - SLEEP_MS) + 'ms step.ms=' + r.results[0].ms
})

await check('act(capture)', async () => {
  const r = await engine.act({ steps: [{ action: 'capture' }] })
  assert(r.ok === true, 'ok=false exit=' + r.exitCode + ' ' + (r.error || ''))
  assert(r.results[0].captured && existsSync(r.results[0].captured), 'no capture file')
  assert(/^[0-9a-f]+$/i.test(String(r.results[0].capture_id || '')), 'no capture_id on the step')
  assert(r.imagePath && existsSync(r.imagePath), 'no verification frame')
  assert(r.frameDiff && typeof r.frameDiff.changedPercent === 'number', 'no frameDiff')
  return 'step.captured ok, capture_id=' + r.results[0].capture_id +
    ' frameDiff=' + r.frameDiff.changedPercent + '% guard=' + (r.guard ? r.guard.state : '?')
})

// ---------------------------------------------------------------------------
// 7. patched act.ps1 behaviour (PATCH #1 and #2)
// ---------------------------------------------------------------------------
await check('act patch#2 (step rejection keeps prior results)', async () => {
  const r = await engine.act({ steps: [{ action: 'sleep', ms: 10 }, { action: 'setvalue' }] })
  assert(r.ok === false, 'should not be ok')
  assert(r.exitCode === 2, 'expected exit 2, got ' + r.exitCode)
  assert(r.raw && Array.isArray(r.raw.results), 'no results array in payload (patch #2 missing)')
  assert(r.raw.results.length === 1, 'expected 1 completed step, got ' + r.raw.results.length)
  assert(/needs 'element'/.test(String(r.error)), 'unexpected error: ' + r.error)
  return 'exit=2 results=' + r.raw.results.length + ' error="' + String(r.error).slice(0, 48) + '"'
})

// ---------------------------------------------------------------------------
// 8. notepad round trip: run -> focus -> tree -> gate -> text -> gettext -> close
//
// The shared policy file (C:\Users\<user>\.dsh-cvc\policy.json) almost certainly
// does not list notepad.exe, and gettext IS gated. Rather than mutating the user's
// policy, the gate is first proven on notepad (refusal), then relaxed for THIS
// PROCESS ONLY via DSH_CVC_ALLOW_ALL (children inherit it). Restored before the
// policy section so its evidence shows the machine's real state.
// ---------------------------------------------------------------------------
const prevAllowAll = process.env.DSH_CVC_ALLOW_ALL
const marker = 'dsh-cc smoke ' + Date.now()
const baseline = new Set(winList.map((w) => w.handle))
let np = null

const opened = await check('act(run notepad)', async () => {
  await engine.act({ steps: [{ action: 'run', command: 'notepad.exe' }] })
  for (let i = 0; i < 20; i++) {
    await sleep(500)
    const ws = (await engine.windows()).windows
    const hit = ws.find((w) => !baseline.has(w.handle) &&
      (/notepad|记事本/i.test(w.class) || /notepad|记事本/i.test(w.title)))
    if (hit) { np = hit; notepadPid = hit.pid; return 'handle=' + hit.handle + ' class=' + hit.class + ' pid=' + hit.pid }
  }
  throw new Error('notepad window never appeared')
})

if (opened && np) {
  await check('focusWindow', async () => {
    const r = await engine.focusWindow({ handle: np.handle, focusChild: true })
    assert(r.ok === true, 'ok=false ' + (r.error || ''))
    assert(r.is_foreground === true, 'is_foreground=' + r.is_foreground)
    return 'method=' + r.foreground_method + ' fg=' + r.is_foreground +
      ' child=' + (r.focused_child ? r.focused_child.class : 'none')
  })

  let npDocId = null
  await check('inspectUi(notepad) withPatterns (PATCH #4)', async () => {
    const tree = await engine.inspectUi({ handle: np.handle, depth: 6, max: 120, withPatterns: true })
    const doc = (tree.elements || []).find((e) => e.control_type === 'Document') ||
      (tree.elements || []).find((e) => e.control_type === 'Edit')
    assert(doc, 'no Document/Edit element in the tree')
    assert(doc.id, 'element has no path id')
    assert(typeof doc.background_ok === 'string', 'withPatterns produced no background_ok')
    npDocId = doc.id
    return 'doc id=' + doc.id + ' patterns=' + JSON.stringify(doc.patterns) + ' background_ok=' + doc.background_ok
  })

  await check('policy gate refuses an un-granted app', async () => {
    const r = await engine.act({ steps: [{ action: 'gettext', element: npDocId, hwnd: np.handle }] })
    assert(r.ok === false, 'expected refusal, got ok=true ' + JSON.stringify(r.results).slice(0, 80))
    const why = String(r.error || '')
    assert(/not authorised/.test(why), 'unexpected error: ' + why.slice(0, 160))
    const m = why.match(/"app":"([^"]+)"/)
    return 'refused app=' + (m ? m[1] : '?') + ' (gate works, nothing was sent)'
  })

  // Gate proven on a real target; relax it for THIS PROCESS ONLY from here on.
  process.env.DSH_CVC_ALLOW_ALL = '1'
  console.log('# note: DSH_CVC_ALLOW_ALL=1 from here on (process env only, policy file untouched)')

  await check('act(text) into notepad', async () => {
    const r = await engine.act({ steps: [{ action: 'text', text: marker, method: 'unicode' }] })
    assert(r.ok === true, 'ok=false ' + (r.error || ''))
    assert(r.results[0].length === marker.length, 'length=' + r.results[0].length)
    return 'typed ' + marker.length + ' chars method=' + r.results[0].method
  })

  await check('act(gettext) read back (PATCH #1)', async () => {
    const r = await engine.act({ steps: [{ action: 'gettext', element: npDocId, hwnd: np.handle }] })
    assert(r.ok === true, 'ok=false ' + (r.error || ''))
    const step = r.results[0]
    assert(typeof step.text === 'string', 'PATCH #1 missing: no .text in the step result')
    assert(typeof step.via === 'string', 'PATCH #1 missing: no .via in the step result')
    assert(step.text.includes(marker), 'read back "' + step.text.slice(0, 60) + '" does not contain the marker')
    return 'via=' + step.via + ' len=' + step.length + ' text="' + step.text.trim().slice(0, 40) + '"'
  })

  await check('screenshot after typing (changedPercent > 0)', async () => {
    const s = await engine.screenshot()
    assert(typeof s.changedPercent === 'number', 'changedPercent not a number: ' + s.changedPercent)
    assert(s.changedPercent > 0, 'screen did not change (' + s.changedPercent + ')')
    return 'changedPercent=' + s.changedPercent + ' fg=' + (s.foreground ? s.foreground.class : 'none')
  })

  await check('close notepad without saving', async () => {
    await engine.focusWindow({ handle: np.handle })
    await engine.act({ steps: [{ action: 'key', key: 'F4', modifiers: 'ALT' }] })
    await sleep(1200)
    const ws = (await engine.windows()).windows
    const dlg = ws.find((w) => w.pid === np.pid && w.handle !== np.handle)
    let how = 'no dialog (already closed)'
    if (dlg) {
      const tree = await engine.inspectUi({ handle: dlg.handle, depth: 8, max: 160, withPatterns: true })
      const btn = (tree.elements || []).find((e) => /不保存|Don't Save/i.test(String(e.name || '')))
      if (btn) {
        await engine.act({ steps: [{ action: 'click', element: btn.id, hwnd: dlg.handle }] })
        how = 'UIA click "' + btn.name + '" (background, no keys)'
      } else {
        await engine.act({ steps: [{ action: 'key', key: 'N' }] })
        how = 'key N (no matching UIA button)'
      }
    }
    for (let i = 0; i < 10; i++) {
      await sleep(400)
      const left = (await engine.windows()).windows.filter((w) => w.pid === np.pid)
      if (left.length === 0) return how + ' -> notepad gone'
    }
    // Last resort: the window belongs to the notepad WE started; never leave it dirty.
    spawnSync('taskkill', ['/PID', String(np.pid), '/T', '/F'], { windowsHide: true })
    await sleep(500)
    const left = (await engine.windows()).windows.filter((w) => w.pid === np.pid)
    assert(left.length === 0, 'notepad still open after taskkill')
    return how + ' -> taskkill fallback used'
  })
} else {
  skip('focusWindow', 'notepad did not open')
  skip('inspectUi(notepad) withPatterns (PATCH #4)', 'notepad did not open')
  skip('policy gate refuses an un-granted app', 'notepad did not open')
  skip('act(text) into notepad', 'notepad did not open')
  skip('act(gettext) read back (PATCH #1)', 'notepad did not open')
  skip('screenshot after typing (changedPercent > 0)', 'notepad did not open')
  skip('close notepad without saving', 'notepad did not open')
}

// Restore the environment before the policy section, so its evidence reflects the
// machine's real configuration rather than our temporary relaxation.
if (prevAllowAll === undefined) delete process.env.DSH_CVC_ALLOW_ALL
else process.env.DSH_CVC_ALLOW_ALL = prevAllowAll

// ---------------------------------------------------------------------------
// 9. policy
// ---------------------------------------------------------------------------
await check('policy(status)', async () => {
  const r = await engine.policy({ action: 'status' })
  assert(r.ok === true, 'ok=false ' + JSON.stringify(r).slice(0, 120))
  assert(Array.isArray(r.allow) || r.allow === undefined, 'allow is not an array')
  assert(typeof r.policy_path === 'string', 'no policy_path')
  return 'path=' + r.policy_path + ' allow=' + JSON.stringify(r.allow) +
    ' deny=' + (Array.isArray(r.deny) ? r.deny.length : '?') + ' allow_all=' + r.allow_all
})

await check('policy(allow) rejects non-ASCII app safely', async () => {
  const r = await engine.policy({ action: 'allow', app: '记事本.exe' })
  assert(r.ok === false, 'should refuse a non-ASCII app name')
  assert(/ASCII/.test(String(r.error)), 'unexpected error: ' + r.error)
  return 'refused: ' + r.error
})

// ---------------------------------------------------------------------------
// 10. interruptState / clearInterrupt  (pure fs, must be fast)
// ---------------------------------------------------------------------------
await check('interruptState (no latch)', async () => {
  const t0 = process.hrtime.bigint()
  const r = await engine.interruptState('smoke-' + process.pid)
  const us = Number(process.hrtime.bigint() - t0) / 1000
  assert(r.latched === false, 'should not be latched')
  assert(us < 5000, 'took ' + us.toFixed(0) + 'us (>5ms): is it spawning a process?')
  return us.toFixed(0) + 'us latched=false'
})

await check('interruptState (latch + sanitized key + corrupt = latched)', async () => {
  const key = 'smoke/' + process.pid + ':x'
  const safe = key.replace(/[^A-Za-z0-9._-]/g, '_')
  const file = join(info.interruptDir, safe + '.json')
  writeFileSync(file, JSON.stringify({
    reason: 'physical_escape', session: key, at: new Date().toISOString(), pid: 4321, cwd: 'C:\\tmp',
  }), 'utf8')
  const t0 = process.hrtime.bigint()
  const r = await engine.interruptState(key)
  const us = Number(process.hrtime.bigint() - t0) / 1000
  assert(r.latched === true, 'should be latched')
  assert(r.reason === 'physical_escape', 'reason=' + r.reason)
  assert(r.pid === 4321, 'pid=' + r.pid)
  assert(us < 5000, 'took ' + us.toFixed(0) + 'us (>5ms)')
  writeFileSync(file, '{ this is not json', 'utf8')
  const bad = await engine.interruptState(key)
  assert(bad.latched === true && bad.reason === 'unreadable-latch', 'corrupt latch must stay latched')
  return us.toFixed(0) + 'us file=' + safe + '.json corrupt=>' + bad.reason
})

await check('clearInterrupt', async () => {
  const key = 'smoke/' + process.pid + ':x'
  const r = await engine.clearInterrupt(key)
  assert(r.cleared === true, 'cleared=' + r.cleared)
  assert(r.wasLatched === true, 'wasLatched=' + r.wasLatched)
  assert(r.reason === 'unreadable-latch', 'reason not carried over: ' + r.reason)
  const after = await engine.interruptState(key)
  assert(after.latched === false, 'still latched after clear')
  return 'cleared=true wasLatched=true reason=' + r.reason
})

// ---------------------------------------------------------------------------
// 11. hud (script not present yet => must be a soft failure, never a throw)
// ---------------------------------------------------------------------------
await check('hud (missing script is not an error)', async () => {
  const r = await engine.hud('status')
  assert(typeof r.ok === 'boolean', 'no ok flag')
  if (!existsSync(join(info.scriptsDir, 'hud.ps1'))) {
    assert(r.ok === false && r.error === 'hud script missing', 'expected "hud script missing", got ' + JSON.stringify(r))
    return 'hud script missing -> ' + JSON.stringify(r)
  }
  return 'hud present -> ' + JSON.stringify(r).slice(0, 80)
})

// ---------------------------------------------------------------------------
// 12. dispose
// ---------------------------------------------------------------------------
await check('dispose', async () => {
  await engine.dispose()
  await engine.dispose() // must be safe twice
  const p = await engine.probe() // must stay usable afterwards
  assert(p.ok === true, 'module unusable after dispose')
  return 'twice, then probe still ok'
})

// ---------------------------------------------------------------------------
// summary
// ---------------------------------------------------------------------------
const pass = results.filter((r) => r.status === 'PASS').length
const fail = results.filter((r) => r.status === 'FAIL').length
const skipped = results.filter((r) => r.status === 'SKIP').length
console.log('')
console.log('--- summary: ' + pass + ' passed, ' + fail + ' failed, ' + skipped + ' skipped ---')
if (lastActWall) console.log('act single-step latency: wall=' + lastActWall + 'ms for a ' + SLEEP_MS + 'ms sleep step')
if (fail > 0) {
  console.log('failed: ' + results.filter((r) => r.status === 'FAIL').map((r) => r.name).join(', '))
}
process.exit(fail > 0 ? 1 : 0)
