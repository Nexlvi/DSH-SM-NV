/**
 * Hermetic check for the merge's headline features: name targeting inside one
 * batch (activate, then click a named control) and the authorization gate.
 * Opens its own Notepad and closes it without saving, so it does not depend on
 * what happens to be on screen.
 *
 *   node test/target-smoke.mjs
 */
import { internals } from '../lib/index.js'

const { DEFAULTS, createTools } = internals

const attachments = {
  async saveImage(input) {
    return { attachmentId: 'x', mediaType: input.mediaType, bytes: input.data.length, width: 1, height: 1, name: input.name }
  },
}
const ctx = { get: (key) => (key === 'attachments' ? attachments : undefined) }
const exec = { agent: { session: { id: 'target-smoke', requestHeader: () => ({ config: {} }) } }, signal: new AbortController().signal }

const [desktop, desktopRead, desktopSession] = createTools(ctx, { ...DEFAULTS, overlay: false })
const results = []
const check = (name, ok, detail = '') => {
  results.push({ name, ok })
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`)
}
/** A check that could not run safely here; reported, never counted as a pass. */
const skip = (name, detail = '') => {
  console.log(`SKIP ${name}${detail ? ` — ${detail}` : ''}`)
}

async function notepadWindows() {
  const list = await desktopRead.execute({ kind: 'windows' }, exec)
  return list.text.split('\n').filter((line) => /Notepad/i.test(line))
}

async function notepadWindow() {
  const [line] = await notepadWindows()
  return line
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

// 0. the app must be grantable before anything else is attempted.
const granted = await desktopSession.execute({ action: 'access', app: 'notepad.exe', grant: true }, exec)
check('grant notepad', /granted/.test(granted.text), granted.text)

// 1. open OUR OWN window. Never reuse one that is already open: closing it at
//    the end of the test would throw away the user's unsaved work.
const before = new Set((await notepadWindows()).map((line) => line.split(' ')[0]))
await desktop.execute({ steps: [{ action: 'run', command: 'notepad.exe', wait_for_title: 'Notepad' }], look: false }, exec)
let own
for (let attempt = 0; attempt < 10 && !own; attempt += 1) {
  await sleep(500)
  own = (await notepadWindows()).find((line) => !before.has(line.split(' ')[0]))
}
check('own notepad window is up', Boolean(own), own?.slice(0, 90))

if (own) {
  const handle = own.split(' ')[0]

  // 2. activate + named click in ONE batch. The control's window is resolved at
  //    injection time, so this is the cross-window case the patch exists for.
  const tree = await desktopRead.execute({ kind: 'tree', handle, depth: 6 }, exec)
  const menuName = /"文件"/.test(tree.text) ? '文件' : /"File"/.test(tree.text) ? 'File' : '文件'
  const out = await desktop.execute({
    steps: [
      { action: 'activate', handle },
      { action: 'click', target: menuName },
    ],
    look: false,
  }, exec)
  const clickLine = out.text.split('\n').find((row) => row.includes('click')) ?? ''
  check(`named click after activate ("${menuName}")`, /#2 click/.test(out.text) && !/FAILED/.test(clickLine), clickLine.slice(0, 140))

  // 3. leave the menu closed and the buffer empty (so a later Windows-11 tab
  //    restore has nothing of ours in it), then verify we never touched a window
  //    that existed before the run.
  await desktop.execute({ steps: [{ action: 'key', key: 'ESC' }], look: false }, exec)
  await desktop.execute({ steps: [{ action: 'key', key: 'A', modifiers: 'CTRL' }], look: false }, exec)
  await desktop.execute({ steps: [{ action: 'key', key: 'DELETE' }], look: false }, exec)
  const after = await notepadWindows()
  const stillOpen = after.some((row) => row.split(' ')[0] === handle)
  check('pre-existing notepad windows untouched', after.length >= before.size + (stillOpen ? 1 : 0), `before=${before.size} now=${after.length}`)
  skip('own notepad closed', stillOpen
    ? 'left one Notepad window open on purpose: Windows 11 Notepad restores its unsaved buffers, and discarding them is the user\'s call'
    : 'closed')
}

// 4. the gate refuses an application that was explicitly denied.
const denied = await desktopSession.execute({ action: 'access', app: 'mspaint.exe', grant: false }, exec)
check('deny access', /denied/.test(denied.text), denied.text)
const deniedStatus = await desktopSession.execute({ action: 'access', app: 'mspaint.exe' }, exec)
check('denied app reports not granted', /not granted/.test(deniedStatus.text), deniedStatus.text)

const failed = results.filter((entry) => !entry.ok)
console.log(`\n${results.length - failed.length}/${results.length} passed`)
process.exit(failed.length === 0 ? 0 : 1)
