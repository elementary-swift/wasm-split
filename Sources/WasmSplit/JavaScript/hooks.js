// wasm-split loader: JavaScriptKit's PackageToJS calls `addToCoreImports` when it instantiates the app (see
// `instantiateHooks` in ../bridge-js.config.json). The files to load are in ./manifest.js.
import modules from "./manifest.js";

async function compile(url) {
  if (url.protocol === "file:") {
    const fs = "node:fs/promises"; // a variable, so bundlers for the browser leave it alone
    const { readFile } = await import(/* @vite-ignore */ fs);
    return WebAssembly.compile(await readFile(url));
  }
  const response = await fetch(url);
  if (!response.ok) throw new Error(`wasm-split: failed to fetch ${url}: ${response.status}`);
  return response.headers.get("Content-Type")?.startsWith("application/wasm")
    ? WebAssembly.compileStreaming(response)
    : WebAssembly.compile(await response.arrayBuffer());
}

/** Caches `create(key)`'s promise per key. A rejected one is dropped, so the next call retries. */
function once(create) {
  const cache = new Map();
  return (key) => {
    if (!cache.has(key)) {
      const promise = create(key);
      cache.set(key, promise);
      promise.catch(() => cache.delete(key));
    }
    return cache.get(key);
  };
}

/** Adds the `__wasm_split` imports: `load` and `prefetch` for the Swift runtime, and every split point. */
export function addToCoreImports(imports, { getInstance }) {
  /** The exports of main and of every file loaded so far: split points, and what split files import (`__ws_*`). */
  const linked = {};

  /** Main's exports. It isn't instantiated yet, so only call this from an import. */
  const main = () => getInstance().exports;

  const compiled = once(compile);
  const instantiated = once(async (url) => {
    const instance = await WebAssembly.instantiate(await compiled(url), { __ws: linked });
    Object.assign(linked, instance.exports);
  });

  /** Modules whose prefetch failed: not prefetched again until a load, so e.g. hovering offline doesn't refetch. */
  const failedPrefetches = new Set();

  /** Downloads and compiles a module's files, in parallel. An unsplit build has none. */
  async function download(name) {
    const files = Object.hasOwn(modules, name) ? modules[name] : []; // a module may be named `toString`
    await Promise.all(files.map(compiled));
    return files;
  }

  async function load(name) {
    failedPrefetches.delete(name);
    const files = await download(name);
    Object.assign(linked, main());
    for (const url of files) await instantiated(url); // in order: later files import from earlier ones
  }

  const decoder = new TextDecoder();
  const readString = (pointer, length) => decoder.decode(new Uint8Array(main().memory.buffer, pointer, length));

  const runtime = {
    load(namePointer, nameLength, context) {
      load(readString(namePointer, nameLength)).then(
        () => main().__wasm_split_resume(context, 1),
        (error) => {
          console.error(error);
          main().__wasm_split_resume(context, 0);
        },
      );
    },
    prefetch(namePointer, nameLength) {
      const name = readString(namePointer, nameLength);
      if (!failedPrefetches.has(name)) download(name).catch(() => failedPrefetches.add(name)); // load() reports errors
    },
  };

  /** A split point: main's import calls the export of the same name, which `load` has linked. */
  const splitPoint = (importName) => {
    const exportName = importName.replace(/_import_(?=[^_]+$)/, "_export_");
    return (...args) => linked[exportName](...args);
  };

  imports.__wasm_split = new Proxy(runtime, { get: (_, name) => runtime[name] ?? splitPoint(name) });
}
