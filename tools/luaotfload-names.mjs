#!/usr/bin/env node
// Build luaotfload-names.lua, the font-names database luaotfload (LuaLaTeX's
// font loader) needs for \setmainfont{Family Name}. In the browser luaotfload
// cannot scan font directories, so luatex-worker.js loads a prebuilt database
// by resolving the name luaotfload-names.lua as kpse format 51. No such file
// ships in TeX Live; it is generated here, at build time, by running
// luaotfload-tool --update with the pinned native LuaHBTeX inside the
// `luatex-wasm` Docker image (built by wasm-build/build-luatex-fromsource.sh).
// The container has no network, the texmf tree is mounted read-only, and only
// TeX Live fonts are indexed (config in wasm-build/luaotfload-names/).
//
// Ships as the bundle member tex/luatex/luaotfload-names/luaotfload-names.lua
// (see docs/build.md and tools/build-bundles.mjs's --extra flag).
//
//   node tools/luaotfload-names.mjs --texmf <texmf-dist dir> --out <file> \
//     [--image luatex-wasm] [--epoch 1772323200]
//
// Deterministic: directory listings are sorted and the clock is pinned to the
// epoch (default: TeX Live 2026 release date, as in tools/build-format.mjs),
// so the output is byte-identical across runs.

import { execFileSync } from 'node:child_process'
import crypto from 'node:crypto'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { gunzipSync } from 'node:zlib'

const DEFAULT_EPOCH = 1772323200
const CONFIG_DIR = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'wasm-build', 'luaotfload-names')
const CONFIG_FILES = ['texmf.cnf', 'luaotfload.conf', 'deterministic-tool.lua']
const SCRIPT =
  'mkdir -p /tmp/bin && ln -s /build/native/texk/web2c/luahbtex /tmp/bin/texlua && ' +
  'ln -s /build/native/texk/web2c/luahbtex /tmp/bin/luatex && ' +
  'PATH=/tmp/bin:$PATH texlua /work/deterministic-tool.lua ' +
  '/texlive/texmf-dist/scripts/luaotfload/luaotfload-tool.lua --update --force'

function sanityCheck(text) {
  if (!text.startsWith('return {')) throw new Error('luaotfload-names: output does not start with "return {"')
  if (!text.includes('["location"]="texmf"')) throw new Error('luaotfload-names: no texmf fonts in output')
  for (const bad of ['system', 'local']) {
    if (text.includes(`["location"]="${bad}"`)) throw new Error(`luaotfload-names: output has location="${bad}" entries (system fonts leaked in)`)
  }
  const stray = text.match(/(?<![\w.\-])\/(?!texlive\/texmf-dist\/)[A-Za-z0-9_][\w.\-]*(?:\/[\w.\-]+)+/g)
  if (stray) throw new Error(`luaotfload-names: output has absolute paths outside /texlive/texmf-dist/, e.g. ${stray[0]}`)
}

export function buildLuaotfloadNames(texmfDist, { image = 'luatex-wasm', epoch = DEFAULT_EPOCH, log = () => {} } = {}) {
  const texmf = path.resolve(texmfDist)
  if (!fs.existsSync(texmf)) throw new Error(`luaotfload-names: texmf dir not found: ${texmf}`)
  const work = fs.mkdtempSync(path.join(os.tmpdir(), 'luaotfload-names-'))
  try {
    for (const f of CONFIG_FILES) fs.copyFileSync(path.join(CONFIG_DIR, f), path.join(work, f))
    const varDir = path.join(work, 'var')
    fs.mkdirSync(varDir)
    log(`running luaotfload-tool in image ${image} (epoch ${epoch})`)
    execFileSync('docker', [
      'run', '--rm', '--platform', 'linux/amd64', '--network', 'none',
      '-v', `${texmf}:/texlive/texmf-dist:ro`,
      '-v', `${work}:/work`,
      '-v', `${varDir}:/work/var`,
      '-w', '/work',
      // Run as the invoking user so the files the container writes into the
      // temporary work dir are ours to delete afterwards.
      ...(process.getuid ? ['--user', `${process.getuid()}:${process.getgid()}`] : []),
      '-e', 'TEXMFCNF=/work', '-e', 'HOME=/work/home', '-e', 'TERM=dumb',
      '-e', `SOURCE_DATE_EPOCH=${epoch}`,
      '--entrypoint', 'sh', image, '-c', SCRIPT,
    ], { stdio: ['ignore', 'ignore', 'inherit'] })
    const gz = fs.readFileSync(path.join(varDir, 'luatex-cache', 'generic', 'names', 'luaotfload-names.lua.gz'))
    const buf = gunzipSync(gz)
    const text = buf.toString('utf8')
    sanityCheck(text)
    const count = text.split('["location"]="texmf"').length - 1
    log(`${count} fonts, sha256 ${crypto.createHash('sha256').update(buf).digest('hex')}`)
    return buf
  } finally {
    try {
      fs.rmSync(work, { recursive: true, force: true })
    } catch (e) {
      log(`warning: could not remove ${work} (root-owned files?): ${e.message}`)
    }
  }
}

// --- CLI -----------------------------------------------------------------------

function isMain() {
  return import.meta.url === `file://${process.argv[1]}`
}

if (isMain()) {
  function arg(name, fallback) {
    const i = process.argv.indexOf(`--${name}`)
    return i > 0 && process.argv[i + 1] !== undefined ? process.argv[i + 1] : fallback
  }
  const texmf = arg('texmf')
  const out = arg('out')
  if (!texmf || !out) {
    console.error('usage: node tools/luaotfload-names.mjs --texmf <texmf-dist dir> --out <file> [--image luatex-wasm] [--epoch 1772323200]')
    process.exit(2)
  }
  const epoch = Number(arg('epoch', process.env.SOURCE_DATE_EPOCH ?? DEFAULT_EPOCH))
  try {
    const buf = buildLuaotfloadNames(texmf, { image: arg('image', 'luatex-wasm'), epoch, log: (...a) => console.error(...a) })
    const outPath = path.resolve(out)
    fs.mkdirSync(path.dirname(outPath), { recursive: true })
    fs.writeFileSync(outPath, buf)
    console.error(`wrote ${path.relative(process.cwd(), outPath)}`)
  } catch (e) {
    console.error(e.message)
    process.exit(1)
  }
}
