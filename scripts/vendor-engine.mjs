#!/usr/bin/env node
/**
 * Refresh the vendored engine scripts from their source of truth.
 *
 * The plugin ships a copy of `dsh-cvc/scripts/*.ps1` so that installing the
 * bundle does not depend on the checkout. Local patches to those copies are
 * listed in `docs/research/vendored-patches.md`; this script prints them so a
 * refresh cannot silently drop a fix.
 *
 *   node scripts/vendor-engine.mjs            # copy + write engine/VENDOR.json
 *   node scripts/vendor-engine.mjs --check    # only report drift, exit 1 on drift
 */
import { createHash } from 'node:crypto'
import { copyFile, mkdir, readFile, readdir, writeFile } from 'node:fs/promises'
import { dirname, join, relative } from 'node:path'
import { fileURLToPath } from 'node:url'

const HERE = dirname(fileURLToPath(import.meta.url))
const ROOT = join(HERE, '..')
const DEST = join(ROOT, 'engine', 'scripts')
const MANIFEST = join(ROOT, 'engine', 'VENDOR.json')

// Upstream checkout is machine-specific: point DSH_CVC_SOURCE at a dsh-cvc
// checkout's scripts directory (the vendored copies in engine/scripts are all
// that is needed to run the plugin).
const sourceDir = process.env.DSH_CVC_SOURCE
if (!sourceDir) {
  console.error('Set DSH_CVC_SOURCE to the scripts directory of a dsh-cvc checkout, e.g. DSH_CVC_SOURCE=C:/src/dsh-cvc/scripts')
  process.exit(2)
}

const SOURCES = [
  { dir: sourceDir, pattern: /\.ps1$/, note: 'dsh-cvc engine' },
]

const checkOnly = process.argv.includes('--check')

async function sha256(path) {
  const data = await readFile(path)
  return createHash('sha256').update(data).digest('hex')
}

const manifest = {}
let drift = 0
let copied = 0

await mkdir(DEST, { recursive: true })
for (const source of SOURCES) {
  const names = (await readdir(source.dir)).filter((name) => source.pattern.test(name)).sort()
  for (const name of names) {
    const from = join(source.dir, name)
    const to = join(DEST, name)
    const [fromHash, toHash] = await Promise.all([
      sha256(from),
      sha256(to).catch(() => undefined),
    ])
    manifest[name] = { from: source.dir, sha256: fromHash }
    if (fromHash === toHash) continue
    drift += 1
    console.log(`${toHash === undefined ? 'missing' : 'drifted'}  ${name}  ${fromHash.slice(0, 12)}  ${toHash ? toHash.slice(0, 12) : '-'}`)
    if (!checkOnly) {
      await copyFile(from, to)
      copied += 1
    }
  }
}

if (!checkOnly) {
  await writeFile(MANIFEST, `${JSON.stringify({
    generatedBy: relative(ROOT, fileURLToPath(import.meta.url)),
    sources: SOURCES.map((source) => source.dir),
    files: manifest,
  }, null, 2)}\n`, 'utf8')
}

if (checkOnly) {
  if (drift > 0) {
    console.error(`${drift} file(s) differ from the source of truth. Run without --check to refresh, then re-apply docs/research/vendored-patches.md.`)
    process.exit(1)
  }
  console.log('engine scripts match the source of truth')
} else {
  console.log(copied === 0 ? 'engine scripts already current' : `copied ${copied} file(s); re-apply docs/research/vendored-patches.md if any of them were patched`)
}
