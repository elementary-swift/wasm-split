// Node check of the built demo (run ./build.sh first): `node test.mjs`
// The app needs a DOM, so this checks the build instead of running it:
//   - every .wasm in dist/ and dist-nosplit/ validates,
//   - each page's load order (from the manifest) provides every import its files need,
//   - split main is less than half of the unsplit module.
// It prints what each page costs to download (raw and gzip).
import assert from "node:assert/strict";
import { readFile, readdir } from "node:fs/promises";
import { gzipSync } from "node:zlib";

const here = (path) => new URL(path, import.meta.url);
const load = async (path) => new Uint8Array(await readFile(here(path)));
const compile = async (path) => {
  const bytes = await load(path);
  assert.ok(WebAssembly.validate(bytes), `${path} validates`);
  return { bytes, module: await WebAssembly.compile(bytes) };
};

for (const dist of ["dist", "dist-nosplit"]) {
  for (const file of (await readdir(here(dist))).filter((f) => f.endsWith(".wasm"))) await compile(`${dist}/${file}`);
}
assert.deepEqual((await readdir(here("dist-nosplit"))).filter((f) => f.endsWith(".wasm")), ["App.wasm"]);

const { default: manifest } = await import("./dist/wasm-split-manifest.js");
const filesOf = (name) => manifest.modules[name].map((index) => manifest.units[index].file);
const main = await compile("dist/App.wasm");
const PREFIX = manifest.exportPrefix;
const exported = (module) =>
  WebAssembly.Module.exports(module).filter((e) => e.name.startsWith(PREFIX)).map((e) => e.name.slice(PREFIX.length));

const pages = [];
for (const name of Object.keys(manifest.modules)) {
  const files = filesOf(name);
  // Instantiation order: everything a unit imports from "__ws" must come from main or an earlier unit.
  const provided = new Set(exported(main.module));
  let raw = 0, gzip = 0;
  for (const file of files) {
    const unit = await compile(`dist/${file}`);
    for (const { module, name: item } of WebAssembly.Module.imports(unit.module)) {
      assert.equal(module, manifest.importModule, `${file} imports only from main and chunks`);
      assert.ok(provided.has(item), `${file} needs ${item}, which nothing before it in ${name}'s load order exports`);
    }
    for (const item of exported(unit.module)) provided.add(item);
    raw += unit.bytes.length;
    gzip += gzipSync(unit.bytes).length;
  }
  pages.push({ name, files: files.length, raw, gzip });
}
assert.deepEqual(pages.map((p) => p.name).sort(), ["AnalyticsPage", "BoardPage", "GuidePage", "HomePage", "SpreadsheetPage"]);

const unsplit = await load("dist-nosplit/App.wasm");
const kb = (bytes) => `${(bytes / 1024).toFixed(0)} KB`.padStart(8);
const row = (label, raw, gzip, note = "") => console.log(`  ${label.padEnd(22)}${kb(raw)}${kb(gzip)}  ${note}`);
console.log(`${"".padEnd(24)}     raw    gzip`);
row("unsplit App.wasm", unsplit.length, gzipSync(unsplit).length, "everything at startup");
row("split App.wasm", main.bytes.length, gzipSync(main.bytes).length, "at startup");
for (const page of pages) {
  const when = page.name === "HomePage" ? "at startup on /" : "on first visit";
  row(`+ ${page.name}`, page.raw, page.gzip, `${when} (${page.files} file${page.files === 1 ? "" : "s"})`);
}

assert.ok(main.bytes.length < unsplit.length / 2, "split main is less than half of the unsplit module");
console.log(`ok: main ${unsplit.length} -> ${main.bytes.length} bytes (${Math.round(100 - (100 * main.bytes.length) / unsplit.length)}% smaller)`);
