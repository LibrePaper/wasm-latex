import assert from 'node:assert/strict'
import fs from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { spawnSync } from 'node:child_process'

// LuaTeX's link map names its own archives by relative path followed by the
// member list, e.g. `libluatex.a(luatex-luatex.o)`. They must reach the inventory.
const root = fs.mkdtempSync(path.join(tmpdir(), 'wasm-latex-link-relative-'))
const tool = fileURLToPath(new URL('./link-inventory.mjs', import.meta.url))
try {
  fs.mkdirSync(path.join(root, 'dist'))
  fs.writeFileSync(path.join(root, 'dist/fixture.map'), [
    'libluatex.a(luatex-luatex.o):',
    'lib/lib.a(lib-basechsuffix.o):',
    '/build/libs/zlib/libz.a(adler32.o):',
    '.rodata.sqlite3LogEst.a',
  ].join('\n') + '\n')
  fs.writeFileSync(path.join(root, 'linked-components.json'), JSON.stringify({
    schemaVersion: 1,
    families: { fixture: { modules: ['fixture'], combinedTerms: 'GPL-2.0-only', combinedTermsReason: 'fixture' } },
    archives: [
      { match: 'libluatex.a', component: 'LuaTeX core', license: 'GPL-2.0-or-later', notices: [], source: 'fixture', staticLinkObligation: 'gpl-source' },
      { match: '/lib.a', component: 'web2c lib', license: 'GPL-2.0-or-later', notices: [], source: 'fixture', staticLinkObligation: 'gpl-source' },
      { match: 'libs/zlib/libz.a', component: 'zlib', license: 'Zlib', notices: [], source: 'fixture', staticLinkObligation: 'notice' },
    ],
    objectGroups: [{ match: '.', component: 'objects', license: 'GPL-2.0-or-later', notices: [], source: 'fixture', staticLinkObligation: 'gpl-source' }],
  }))
  const out = path.join(root, 'out.json')
  const result = spawnSync(process.execPath, [tool, '--root', root, '--dist', path.join(root, 'dist'), '--family', 'fixture', '--out', out, '--quiet'], { encoding: 'utf8' })
  assert.equal(result.status, 0, result.stderr)
  const inventory = JSON.parse(fs.readFileSync(out, 'utf8'))
  assert.equal(inventory.modules[0].archives, 3)
  const paths = inventory.linked.flatMap((entry) => entry.selectedAs ?? [])
  assert.ok(paths.includes('libluatex.a'))
  assert.ok(paths.includes('lib/lib.a'))
  assert.ok(!paths.includes('/lib.a'))
  console.log('link-inventory: relative archive detection checked')
} finally {
  fs.rmSync(root, { recursive: true, force: true })
}
