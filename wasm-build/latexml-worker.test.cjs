// Protocol check for the authored LaTeXML worker. This deliberately runs the
// real resolver and BundleMode code in a worker-like VM, while replacing only
// the generated Emscripten module and browser fetch/XHR boundary.

const assert = require('node:assert/strict')
const crypto = require('node:crypto')
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')

const root = path.resolve(__dirname)
const workerSource = fs.readFileSync(path.join(root, 'latexml-worker.js'), 'utf8')
const kpseSource = fs.readFileSync(path.join(root, 'kpse-resolve.cjs'), 'utf8')
const bundleSource = fs.readFileSync(path.join(root, 'bundle-mode.js'), 'utf8')

class MockFS {
  constructor() {
    this.files = new Map()
    this.dirs = new Set(['/'])
  }

  mkdirTree(name) {
    const parts = name.split('/').filter(Boolean)
    let current = ''
    for (const part of parts) {
      current += `/${part}`
      this.dirs.add(current)
    }
  }

  writeFile(name, data) {
    const bytes = typeof data === 'string' ? new TextEncoder().encode(data) : new Uint8Array(data)
    this.mkdirTree(name.slice(0, name.lastIndexOf('/')))
    this.files.set(name, bytes.slice())
  }

  readFile(name, options = {}) {
    const bytes = this.files.get(name)
    if (!bytes) throw new Error(`missing ${name}`)
    return options.encoding === 'binary' ? bytes.slice() : new TextDecoder().decode(bytes)
  }

  readdir(name) {
    if (!this.dirs.has(name)) throw new Error(`missing directory ${name}`)
    const prefix = name === '/' ? '/' : `${name}/`
    const children = new Set(['.', '..'])
    for (const directory of this.dirs) {
      if (!directory.startsWith(prefix) || directory === name) continue
      const rest = directory.slice(prefix.length)
      if (rest && !rest.includes('/')) children.add(rest)
    }
    for (const file of this.files.keys()) {
      if (!file.startsWith(prefix)) continue
      const rest = file.slice(prefix.length)
      if (rest && !rest.includes('/')) children.add(rest)
    }
    return [...children]
  }

  stat(name) {
    if (this.dirs.has(name)) return { mode: 0o040000 }
    if (this.files.has(name)) return { mode: 0o100000 }
    throw new Error(`missing ${name}`)
  }

  isDir(mode) { return (mode & 0o170000) === 0o040000 }
  unlink(name) { this.files.delete(name) }
  rmdir(name) { this.dirs.delete(name) }

  analyzePath(name) {
    return { exists: this.dirs.has(name) || this.files.has(name) }
  }
}

function tarHeader(name, size) {
  const header = Buffer.alloc(512)
  header.write(name, 0, 'utf8')
  header.write('0000644\0', 100, 'ascii')
  header.write('0000000\0', 108, 'ascii')
  header.write('0000000\0', 116, 'ascii')
  header.write(size.toString(8).padStart(11, '0') + '\0', 124, 'ascii')
  header.write('00000000000\0', 136, 'ascii')
  header.fill(0x20, 148, 156)
  header[156] = 0x30
  header.write('ustar\0', 257, 'ascii')
  header.write('00', 263, 'ascii')
  let sum = 0
  for (const byte of header) sum += byte
  header.write(sum.toString(8).padStart(6, '0') + '\0 ', 148, 'ascii')
  return header
}

function tarFile(name, content) {
  const bytes = Buffer.from(content)
  const padding = Buffer.alloc((512 - (bytes.length % 512)) % 512)
  return Buffer.concat([tarHeader(name, bytes.length), bytes, padding, Buffer.alloc(1024)])
}

function makeModule() {
  const buffer = new ArrayBuffer(2 * 1024 * 1024)
  const module = {
    HEAPU8: new Uint8Array(buffer),
    FS: new MockFS(),
    allocations: [],
    deallocations: [],
    files: new Map(),
    main: '',
    output: { pointer: 0, length: 0 },
    diagnostics: { pointer: 0, length: 0 },
    sources: { pointer: 0, length: 0 },
    next: 1024,
  }
  module.growMemory = () => {
    const grown = new Uint8Array(module.HEAPU8.length * 2)
    grown.set(module.HEAPU8)
    module.HEAPU8 = grown
  }
  module._alloc = (length) => {
    const pointer = module.next
    module.next += Math.max(length, 1)
    module.allocations.push({ pointer, length })
    return pointer
  }
  module._dealloc = (pointer, length) => module.deallocations.push({ pointer, length })
  const read = (pointer, length) => new TextDecoder().decode(module.HEAPU8.subarray(pointer, pointer + length))
  const write = (text) => {
    const bytes = new TextEncoder().encode(text)
    const pointer = module._alloc(bytes.length)
    module.HEAPU8.set(bytes, pointer)
    return { pointer, length: bytes.length }
  }
  module.UTF8ToString = (pointer) => {
    let end = pointer
    while (module.HEAPU8[end]) end++
    return read(pointer, end - pointer)
  }
  module._add_file = (pathPointer, pathLength, bodyPointer, bodyLength) => {
    const name = read(pathPointer, pathLength)
    module.files.set(name, module.HEAPU8.slice(bodyPointer, bodyPointer + bodyLength))
  }
  module._clear_files = () => module.files.clear()
  module._set_main = (pointer, length) => { module.main = read(pointer, length) }
  module._compile = (sourcePointer, sourceLength, namePointer, nameLength) => {
    module.statusValue = 1
    assert.equal(read(namePointer, nameLength), module.main)
    assert.equal(read(sourcePointer, sourceLength), new TextDecoder().decode(module.files.get(module.main)))
    module.FS.writeFile('/output/processed.png', Uint8Array.of(3, 4, 5))
    const output = write('<html><head><link rel="stylesheet" href="LaTeXML.css"><link rel="stylesheet" href="ltx-book.css"></head><body><img src="img.png"><svg><image xlink:href="img.png"></image></svg><img src="processed.png" width="42" height="21"></body></html>')
    const diagnostics = write('one recoverable warning')
    module.output = output
    module.diagnostics = diagnostics
    module.sources = write('/work/main.tex\n/texmf/foo.sty')
  }
  module.warmCalls = []
  module.bodyCalls = []
  module.statusValue = 1
  module.stackPointer = 4096
  module.stackSave = () => module.stackPointer
  module.stackRestore = (value) => { module.stackPointer = value }
  module._warm = (sourcePointer, sourceLength, namePointer, nameLength) => {
    module.warmCalls.push(read(sourcePointer, sourceLength))
    module.warmed = true
    module.HEAPU8[100] = 7 // engine state that the snapshot must preserve
    module.statusValue = module.failWarm ? 3 : 0
  }
  module._compile_body = (sourcePointer, sourceLength, offsetLines) => {
    module.bodyCalls.push({ body: read(sourcePointer, sourceLength), offsetLines, state: module.HEAPU8[100] })
    module.HEAPU8[100] = 99 // a body dirties the heap
    module.stackPointer += 64
    module.output = write('<html><body>body</body></html>')
    module.diagnostics = write('')
    module.sources = write('/work/main.tex')
    module.statusValue = module.failBody ? 3 : 1
  }
  module._status = () => module.statusValue
  module._output_ptr = () => module.output.pointer
  module._output_len = () => module.output.length
  module._diagnostics_ptr = () => module.diagnostics.pointer
  module._diagnostics_len = () => module.diagnostics.length
  module._sources_ptr = () => module.sources.pointer
  module._sources_len = () => module.sources.length
  return module
}

// takeSnapshot and restoreSnapshot are top-level functions of the worker
// script, so the vm context exposes them as globals, like kpse_find_file_impl.
function checkSparseSnapshot(context) {
  const { takeSnapshot, restoreSnapshot } = context
  const PAGE = 65536
  const heap = new Uint8Array(4 * PAGE)
  heap[5] = 1 // page 0: non-zero
  heap[2 * PAGE + 100] = 9 // page 2: non-zero; pages 1 and 3 stay zero
  const expected = heap.slice()

  const snapshot = takeSnapshot(heap)
  assert.equal(snapshot.length, 4 * PAGE)
  assert.deepEqual([...snapshot.pages.keys()], [0, 2], 'zero pages are not stored')
  assert.ok(snapshot.pages.get(0) instanceof Uint8Array)
  assert.equal(snapshot.pages.get(0).length, PAGE)
  heap[5] = 42
  assert.equal(snapshot.pages.get(0)[5], 1, 'a stored page is a copy, not a view of the heap')
  heap[5] = 1

  // Round trip after dirtying every page, zero and non-zero alike.
  heap.fill(0xff)
  restoreSnapshot(heap, snapshot)
  assert.deepEqual(heap, expected, 'restore reproduces the snapshot exactly')

  // A zero page that stays zero is never written: no set or fill touches it.
  const writes = []
  const spied = new Uint8Array(heap.buffer)
  const realSet = spied.set.bind(spied)
  const realFill = spied.fill.bind(spied)
  spied.set = (source, offset) => { writes.push({ kind: 'set', start: offset }); return realSet(source, offset) }
  spied.fill = (value, start, end) => { writes.push({ kind: 'fill', start }); return realFill(value, start, end) }
  restoreSnapshot(spied, snapshot)
  assert.equal(Buffer.compare(Buffer.from(spied.buffer), Buffer.from(expected.buffer)), 0)
  const zeroPageWrites = writes.filter(({ start }) => start === PAGE || start === 3 * PAGE)
  assert.deepEqual(zeroPageWrites, [], 'untouched zero pages are not written')
  assert.deepEqual(writes.map(({ kind, start }) => `${kind}@${start / PAGE}`), ['set@0', 'set@2'],
    'only stored pages are written when the heap is otherwise unchanged')

  // A zero page that was dirtied is zeroed again with a fill; clean zero pages are still skipped.
  writes.length = 0
  spied[PAGE + 7] = 5
  restoreSnapshot(spied, snapshot)
  assert.deepEqual(writes.map(({ kind, start }) => `${kind}@${start / PAGE}`), ['set@0', 'fill@1', 'set@2'],
    'a dirtied zero page is filled, and clean zero pages are skipped')
  assert.equal(Buffer.compare(Buffer.from(spied.buffer), Buffer.from(expected.buffer)), 0)
}

async function main() {
  const module = makeModule()
  const messages = []
  const self = {
    location: { href: 'https://mirror.test/engines/r/latexml.worker.js' },
    postMessage: (message) => messages.push(message),
    close: () => { self.closed = true },
  }
  const context = {
    self,
    URL,
    TextEncoder,
    TextDecoder,
    Uint8Array,
    ArrayBuffer,
    Map,
    Set,
    Promise,
    Response,
    btoa: (text) => Buffer.from(text, 'binary').toString('base64'),
    fetch: async () => ({ ok: true, text: async () => 'body { color: red; }' }),
    console,
    performance,
    setTimeout,
    clearTimeout,
    XMLHttpRequest: class {},
    moduleInstance: null,
  }
  context.importScripts = (...names) => {
    for (const name of names) {
      if (name === 'kpse-resolve.js') vm.runInContext(kpseSource, context)
      else if (name === 'bundle-mode.js') vm.runInContext(bundleSource, context)
      else if (name === 'latexml.js') self.LatexmlModule = () => Promise.resolve(module)
      else throw new Error(`unexpected import ${name}`)
    }
  }
  vm.createContext(context)
  vm.runInContext(workerSource, context, { filename: 'latexml-worker.js' })
  await new Promise((resolve) => setImmediate(resolve))
  const message = () => JSON.parse(JSON.stringify(messages.shift()))
  assert.deepEqual(message(), { result: 'ok' })

  const tar = tarFile('tex/latex/base/foo.sty', 'package')
  const digest = crypto.createHash('sha256').update(tar).digest('hex')
  const longName = `tex/latex/base/${'long-'.repeat(80)}.sty`
  const index = new TextEncoder().encode(JSON.stringify({
    schemaVersion: 1,
    bundles: { core: { url: `b/${digest}/core.tar`, sha256: digest, size: tar.length, files: 1 } },
    files: { 'tex/latex/base/foo.sty': 'core', [longName]: 'core' },
  }))
  self.onmessage({ data: { cmd: 'loadbundleindex', data: index.buffer, msgId: 1 } })
  await new Promise((resolve) => setImmediate(resolve))
  assert.deepEqual(message(), { result: 'ok', cmd: 'loadbundleindex', msgId: 1 })
  self.onmessage({
    data: {
      cmd: 'loadworkingset',
      resolutions: [[26, 'foo.sty', 'tex/latex/base/foo.sty'], [26, longName.split('/').pop(), longName]],
      files: context.BundleMode.writeTar([
        ['tex/latex/base/foo.sty', new TextEncoder().encode('package')],
        [longName, new TextEncoder().encode('long')],
      ]).buffer,
      msgId: 2,
    },
  })
  assert.deepEqual(message(), { result: 'ok', cmd: 'loadworkingset', msgId: 2, files: 2 })

  const pointer = module._alloc(32)
  module.HEAPU8.set(new TextEncoder().encode('foo.sty\0'), pointer)
  const before = module.allocations.length
  const resolved = self.kpse_find_file_impl(pointer, 26, 1)
  assert.equal(module.UTF8ToString(resolved), '/texmf/tex/latex/base/foo.sty')
  const afterFirst = module.allocations.length
  assert.equal(afterFirst, before + 1, 'first resolver hit allocates one reusable result buffer')
  module.growMemory()
  assert.equal(module.UTF8ToString(resolved), '/texmf/tex/latex/base/foo.sty', 'resolver pointer survives heap growth')
  for (let i = 0; i < 20; i++) assert.equal(self.kpse_find_file_impl(pointer, 26, 1), resolved)
  assert.equal(module.allocations.length, afterFirst, 'repeated resolver hits reuse the result buffer')
  const longRequest = longName.split('/').pop()
  const longPointer = module._alloc(longRequest.length + 1)
  module.HEAPU8.set(new TextEncoder().encode(`${longRequest}\0`), longPointer)
  const grownResolved = self.kpse_find_file_impl(longPointer, 26, 1)
  assert.notEqual(grownResolved, 0, 'long indexed path resolves')
  assert.notEqual(grownResolved, resolved, 'a long path grows the resolver arena')
  assert.ok(module.deallocations.some(({ pointer }) => pointer === resolved),
    'growing the resolver arena releases the old allocation')
  assert.equal(message().cmd, 'resolver')
  messages.length = 0

  self.onmessage({ data: { cmd: 'writefile', url: 'main.tex', src: '\\documentclass{article}' } })
  assert.deepEqual(message(), { result: 'ok', cmd: 'writefile' })
  self.onmessage({ data: { cmd: 'writefile', url: 'img.png', src: new Uint8Array([0, 1, 2]) } })
  assert.deepEqual(message(), { result: 'ok', cmd: 'writefile' })
  self.onmessage({ data: { cmd: 'setmainfile', url: 'main.tex' } })
  self.onmessage({ data: { cmd: 'compilelatex' } })
  const compile = messages.shift()
  assert.equal(compile.result, 'ok')
  assert.equal(compile.cmd, 'compile')
  assert.match(compile.html, /data-latexml-css="latexml.css"/)
  assert.match(compile.html, /data-latexml-css="ltx-book.css"/)
  assert.match(compile.html, /data:image\/png;base64,AAEC/)
  assert.match(compile.html, /src="data:image\/png;base64,AwQF" width="42" height="21"/)
  assert.equal((compile.html.match(/data:image\/png;base64,AAEC/g) || []).length, 2,
    'project images in HTML and SVG xlink attributes are both inlined')
  assert.deepEqual(JSON.parse(JSON.stringify(compile.diagnostics)), [{ severity: 'warning', message: 'one recoverable warning' }])
  assert.equal(compile.log, 'one recoverable warning')
  assert.deepEqual(JSON.parse(JSON.stringify(compile.sources)), ['main.tex', null])
  assert.ok(module.deallocations.some(({ pointer, length }) => pointer === grownResolved && length > 0),
    'resolver result allocation is released after compile')

  const failurePointer = module._alloc(8)
  module.HEAPU8.set(new TextEncoder().encode('foo.sty\0'), failurePointer)
  const failureResolved = self.kpse_find_file_impl(failurePointer, 26, 1)
  messages.length = 0
  module._compile = () => { throw new Error('mock compiler failure') }
  self.onmessage({ data: { cmd: 'compilelatex' } })
  const failedCompile = messages.shift()
  assert.equal(failedCompile.result, 'failed')
  assert.ok(module.deallocations.some(({ pointer }) => pointer === failureResolved),
    'resolver result allocation is released after a failed compile')

  self.onmessage({ data: { cmd: 'readfile', url: 'main.tex', encoding: 'utf8' } })
  assert.deepEqual(message(), { result: 'ok', cmd: 'readfile', url: 'main.tex', data: '\\documentclass{article}' })
  self.onmessage({ data: { cmd: 'flushcache' } })
  assert.deepEqual(message(), { result: 'ok', cmd: 'flushcache' })
  assert.equal(module.FS.analyzePath('/output/processed.png').exists, false)
  assert.equal(module.files.size, 0)
  assert.equal(self.closed, undefined)
  // Warm preamble: reuse, re-warm and fallback.
  self.onmessage({ data: { cmd: 'flushcache' } })
  messages.length = 0
  module._compile = () => { module.fullCompiles = (module.fullCompiles || 0) + 1; module.statusValue = 1; module.output = { pointer: 0, length: 0 } }
  const send = (src) => { self.onmessage({ data: { cmd: 'compilelatex', warm: true, source: src } }); return messages.shift() }
  const doc = '\\documentclass{article}\n% \\begin{document}\n\\begin{document}'
  let reply = send(`${doc}\nHello\n\\end{document}`)
  assert.equal(reply.result, 'ok')
  assert.match(reply.html, /body/)
  assert.match(reply.log, /warmed preamble in \d+ ms/)
  assert.equal(module.warmCalls.length, 1)
  assert.equal(module.warmCalls[0], doc, 'the preamble stops at the first un-commented begin{document}')
  assert.equal(module.bodyCalls[0].offsetLines, 2)
  assert.equal(module.bodyCalls[0].body, '\nHello\n\\end{document}')
  reply = send(`${doc}\nWorld\n\\end{document}`)
  assert.equal(module.warmCalls.length, 1, 'same preamble reuses the snapshot')
  assert.equal(module.bodyCalls[1].state, 7, 'the heap is restored before each body')
  assert.equal(module.stackPointer, 4096 + 64, 'the stack pointer is restored')
  const book = `${doc.replace('article', 'book')}\nx`
  send(book)
  assert.equal(module.warmCalls.length, 2, 'a preamble change re-warms')
  // The app's per-compile sequence: flushcache, writefile of every file (the
  // main file differs each time), setmainfile, compilelatex.
  const appCycle = (mainSrc, extra) => {
    self.onmessage({ data: { cmd: 'flushcache' } })
    messages.shift()
    for (const [name, src] of [['main.tex', mainSrc], ...extra]) {
      self.onmessage({ data: { cmd: 'writefile', url: name, src } })
      messages.shift()
    }
    self.onmessage({ data: { cmd: 'setmainfile', url: 'main.tex' } })
    return send(book)
  }
  appCycle('frag one', [['a.tex', 'one']])
  assert.equal(module.warmCalls.length, 3, 'a new non-main file re-warms')
  appCycle('frag two', [['a.tex', 'one']])
  assert.equal(module.warmCalls.length, 3, 'a changed main file alone does not re-warm')
  appCycle('frag three', [['a.tex', 'one']])
  assert.equal(module.warmCalls.length, 3, 'repeated cycles keep the snapshot')
  appCycle('frag three', [['a.tex', 'two']])
  assert.equal(module.warmCalls.length, 4, 'a changed non-main file re-warms')
  appCycle('frag three', [])
  assert.equal(module.warmCalls.length, 5, 'a removed non-main file re-warms')
  self.onmessage({ data: { cmd: 'setmainfile', url: 'other.tex' } })
  send(book)
  assert.equal(module.warmCalls.length, 6, 'a different main-file name re-warms')
  self.onmessage({ data: { cmd: 'setmainfile', url: 'main.tex' } })
  // No begin{document}: a normal compile, and the warm state is dropped.
  const fullBefore = module.fullCompiles || 0
  send('\\documentclass{article}')
  assert.equal(module.fullCompiles, fullBefore + 1)
  // Fallback: body failure restores and compiles normally.
  module.failBody = true
  const callsBefore = module.warmCalls.length
  send(`${doc}\nbad`)
  assert.equal(module.fullCompiles, fullBefore + 2, 'a failed body falls back to a full compile')
  module.failBody = false
  // Fallback: warm failure.
  module.failWarm = true
  send(`${doc.replace('article', 'report')}\nbad`)
  assert.equal(module.fullCompiles, fullBefore + 3, 'a failed warm-up falls back to a full compile')
  assert.equal(module.warmCalls.length, callsBefore + 2)
  module.failWarm = false
  // Without warm: unchanged behaviour.
  self.onmessage({ data: { cmd: 'compilelatex', source: `${doc}\nplain` } })
  messages.shift()
  assert.equal(module.fullCompiles, fullBefore + 4)
  assert.equal(module.warmCalls.length, callsBefore + 2)
  checkSparseSnapshot(context)
  console.log('latexml-worker: startup, bundle protocol, resolver arena, resource inlining, I/O, and flush checked')
}

main().catch((error) => {
  console.error(error.stack || error)
  process.exitCode = 1
})
