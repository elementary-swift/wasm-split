// wasm-split loader. Copied verbatim by wasm-split; the per-build data is in ./wasm-split-manifest.js.
//
// The loader plugs into instantiation through two hooks, which match JavaScriptKit PackageToJS's `instantiate()`
// options of the same names:
// - `addToCoreImports(importObject)` adds the `__wasm_split` imports: one forwarder per split point, plus `load` and
//   `prefetch`, which the Swift runtime calls.
// - `instrumentInstance(instance)` records the main instance.
// `wasm-split package` wraps PackageToJS's instantiate.js so both hooks are passed to `split`, the shared loader below.
import manifest from "./wasm-split-manifest.js";

const { importModule, exportPrefix, units, modules, forwards } = manifest;

/** Fetches `fetch(url)`, or reads the file in Node.js for `file:` URLs. */
async function defaultFetchModule(url) {
  if (url.protocol === "file:") {
    const fs = "node:fs/promises"; // a variable, so bundlers for the browser leave it alone
    const { readFile } = await import(/* @vite-ignore */ fs);
    return readFile(url);
  }
  return fetch(url);
}

/** Calls `create()` once per key and caches the promise; a rejected one is dropped, so the next call retries. */
function once(cache, key, create) {
  if (cache[key] === undefined) {
    const promise = create();
    cache[key] = promise;
    promise.catch(() => {
      if (cache[key] === promise) cache[key] = undefined;
    });
  }
  return cache[key];
}

/** A split point's import (main calls it) or export (its unit defines it). */
const splitPointName = (module, kind, hash) => `__wasm_split_00${module}00_${kind}_${hash}`;

/** A separate loader with its own state, e.g. for tests; `split` below is the one `instantiate()` uses. */
export function createSplitLoader() {
  let fetchModule = defaultFetchModule;
  /** Everything split units may import: main's and loaded chunks' `__ws_*` exports. */
  const provided = Object.create(null);
  const instances = [];
  const instantiated = [];
  const compiled = [];
  const decoder = new TextDecoder();
  let main = null;

  function register(exports) {
    for (const name in exports) {
      if (name.startsWith(exportPrefix)) provided[name.slice(exportPrefix.length)] = exports[name];
    }
  }

  async function compile(source) {
    source = await source;
    if (typeof Response === "function" && source instanceof Response) {
      if (!source.ok) throw new Error(`wasm-split: failed to fetch ${source.url}: ${source.status}`);
      if (typeof WebAssembly.compileStreaming === "function" &&
          source.headers.get("Content-Type")?.startsWith("application/wasm")) {
        return await WebAssembly.compileStreaming(source);
      }
      source = await source.arrayBuffer();
    }
    return source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
  }

  /** Downloads and compiles a unit (once). Needs no imports, so a module's units all download in parallel. */
  function compileUnit(index) {
    const unit = units[index];
    return once(compiled, index, () => compile(Promise.resolve().then(() => fetchModule(unit.url(), unit.file))));
  }

  /** Instantiates a unit (once). Its dependencies come before it in every load order. */
  function instantiateUnit(index) {
    return once(instantiated, index, async () => {
      if (!main) throw new Error("wasm-split: the main instance is not set; pass instrumentInstance to instantiate()");
      const instance = await WebAssembly.instantiate(await compileUnit(index), { [importModule]: provided });
      register(instance.exports);
      instances[index] = instance;
    });
  }

  function unitsOf(name) {
    const order = modules[name];
    if (order === undefined) throw new Error(`wasm-split: unknown module "${name}"`);
    return order;
  }

  /** Loads a split module and the chunks it needs. Its files download and compile in parallel. */
  async function load(name) {
    failedPrefetches.delete(name);
    const order = unitsOf(name);
    for (const index of order) compileUnit(index);
    for (const index of order) await instantiateUnit(index);
  }

  /** Modules whose prefetch failed: not prefetched again until a load, so e.g. hovering offline doesn't refetch. */
  const failedPrefetches = new Set();

  /** Downloads and compiles a split module's files without running anything. */
  async function prefetch(name) {
    if (failedPrefetches.has(name)) return;
    try {
      await Promise.all(unitsOf(name).map(compileUnit));
    } catch (error) {
      failedPrefetches.add(name);
      throw error;
    }
  }

  /** The files `name` loads, in order. */
  function files(name) {
    return unitsOf(name).map((index) => units[index].file);
  }

  function isLoaded(name) {
    const order = modules[name];
    return order !== undefined && order.every((index) => instances[index] !== undefined);
  }

  function forwarder(unit, importName, exportName) {
    if (unit === 0) return (...args) => main.exports[exportName](...args);
    return (...args) => {
      const instance = instances[unit];
      if (!instance) throw new Error(`wasm-split: ${importName} called before its module was loaded`);
      return instance.exports[exportName](...args);
    };
  }

  function addToCoreImports(importObject) {
    const runtime = (importObject.__wasm_split ??= {});
    for (const [module, hash, unit] of forwards) {
      const importName = splitPointName(module, "import", hash);
      runtime[importName] = forwarder(unit, importName, splitPointName(module, "export", hash));
    }
    const readName = (pointer, length) => {
      const memory = main.exports[exportPrefix + "memory"] ?? main.exports.memory;
      return decoder.decode(new Uint8Array(memory.buffer, pointer, length));
    };
    runtime.prefetch = (namePointer, nameLength) => {
      prefetch(readName(namePointer, nameLength)).catch(() => {}); // load() retries and reports
    };
    runtime.load = (namePointer, nameLength, context) => {
      const name = readName(namePointer, nameLength);
      load(name).then(
        () => main.exports.__wasm_split_resume(context, 1),
        (error) => {
          console.error(error);
          main.exports.__wasm_split_resume(context, 0);
        },
      );
    };
  }

  function instrumentInstance(instance) {
    main = instance;
    register(instance.exports);
    return instance;
  }

  /** Replaces how unit files are fetched, e.g. to log downloads or in tests. Call before the first load. */
  function configure({ fetchModule: fetch } = {}) {
    if (fetch) fetchModule = fetch;
  }

  return { addToCoreImports, instrumentInstance, load, prefetch, isLoaded, files, configure };
}

/** The loader that `wasm-split package` plugs into PackageToJS's instantiate(). */
export const split = createSplitLoader();
