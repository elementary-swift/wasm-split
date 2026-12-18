// Node check of the built demo (run `npm run build` first): `node test.mjs`
// The app needs a DOM, so this checks the build instead of running it:
//   - every split file is in dist/assets (hashed) and validates,
//   - each page's load order (from the manifest) provides every import its files need,
//   - split main is less than half of the unsplit module (`swift package wasm-split --no-split` of the same build).
// It prints what each page costs to download (raw and gzip).
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFile, readdir } from "node:fs/promises";
import { gzipSync } from "node:zlib";

// Where vite-plugin-swift-wasm puts PackageToJS's output, and vite-plugin-wasm-split.js its split copy.
const packageToJS = ".build/plugins/PackageToJS/outputs/vite-plugin-swift-wasm/App/release";
const splitPackage = ".build/plugins/WasmSplitPlugin/outputs/vite-plugin-swift-wasm/App/release";
const unsplitPackage = ".build/plugins/WasmSplitPlugin/outputs/test-nosplit";

const here = (path) => new URL(path, import.meta.url);
const load = async (path) => new Uint8Array(await readFile(here(path)));
const compile = async (path) => {
  const bytes = await load(path);
  assert.ok(WebAssembly.validate(bytes), `${path} validates`);
  return { bytes, module: await WebAssembly.compile(bytes) };
};

const { default: manifest } = await import(`./${splitPackage}/wasm-split-manifest.js`);
const assets = await readdir(here("dist/assets"));
for (const unit of manifest.units) {
  const file = unit?.file ?? "App.wasm";
  const [name] = file.split(/\.wasm$/);
  const asset = assets.find((a) => a.startsWith(`${name}-`) && a.endsWith(".wasm"));
  assert.ok(asset, `${file} is in dist/assets`);
  assert.deepEqual(await load(`dist/assets/${asset}`), await load(`${splitPackage}/${file}`), `${asset} is ${file}`);
  await compile(`dist/assets/${asset}`);
}

const filesOf = (name) => manifest.modules[name].map((index) => manifest.units[index].file);
const main = await compile(`${splitPackage}/App.wasm`);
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
    const unit = await compile(`${splitPackage}/${file}`);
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

execFileSync("swift", ["package", "wasm-split", "--no-split", "--input", packageToJS, "--output", unsplitPackage], {
  cwd: here("."),
  stdio: "ignore",
});
const unsplit = (await compile(`${unsplitPackage}/App.wasm`)).bytes;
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
