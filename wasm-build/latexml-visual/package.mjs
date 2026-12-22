// Turn the output of build.sh into the files LibrePaper pins:
//   node wasm-build/latexml-visual/package.mjs BUILD_DIST OUTPUT
// latexml.wasm goes to LibrePaper's asset mirror. latexml-glue.json holds the
// worker, its JavaScript and CSS, and the licences, as text by file name: a
// worker has to come from the app's own address, so the app carries those.
import { createHash } from "node:crypto";
import { mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";

const [from, to] = process.argv.slice(2).map((path) => resolve(path));
if (!to) throw Error("usage: package.mjs BUILD_DIST OUTPUT");
const notices = join(import.meta.dirname, "notices");
const worker = "latexml-worker.js";
// The worker's importScripts and CSS_RESOURCES.
const names = [
  worker, "kpse-resolve.js", "bundle-mode.js", "latexml.js",
  "LaTeXML-blue.css", "LaTeXML-marginpar.css", "LaTeXML-navbar-left.css",
  "LaTeXML-navbar-right.css", "latexml.css", "ltx-amsart.css", "ltx-apj.css",
  "ltx-article.css", "ltx-book.css", "ltx-listings.css", "ltx-report.css",
  "ltx-svjour.css", "ltx-ulem.css",
];
const text = (path) => new TextDecoder("utf-8", { fatal: true }).decode(readFileSync(path));
const read = (folder, files) => Object.fromEntries([...files].sort().map((name) => [name, text(join(folder, name))]));

const files = read(from, names);
const licenses = read(notices, readdirSync(notices, { recursive: true })
  .map((name) => name.replaceAll("\\", "/")).filter((name) => statSync(join(notices, name)).isFile()));

// Stop here rather than in the browser when the provenance functions are missing.
const wasm = readFileSync(join(from, "latexml.wasm"));
const exported = new Set(WebAssembly.Module.exports(new WebAssembly.Module(wasm)).map(({ name }) => name));
for (const name of ["provenance_ptr", "provenance_len"]) {
  if (!exported.has(name) || !files["latexml.js"].includes("_" + name)) throw Error(`latexml.wasm and latexml.js need ${name}`);
}
if (!files[worker].includes("provenance: readText(moduleInstance._provenance_ptr(), provenanceLength)")) {
  throw Error(`${worker} does not answer with provenance`);
}

mkdirSync(to, { recursive: true });
const outputs = [["latexml-glue.json", Buffer.from(JSON.stringify({ files, licenses }) + "\n")], ["latexml.wasm", wasm]];
for (const [name, bytes] of outputs) writeFileSync(join(to, name), bytes);
writeFileSync(join(to, "SHA256SUMS"), outputs.map(([name, bytes]) =>
  `${createHash("sha256").update(bytes).digest("hex")}  ${name}\n`).join(""));
console.log(readFileSync(join(to, "SHA256SUMS"), "utf8").trimEnd());
