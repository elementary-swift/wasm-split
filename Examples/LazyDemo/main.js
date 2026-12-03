// Starts the app with the package's usual init(): `swift package wasm-split` wrapped its instantiate.js, so split
// modules load on demand. Open with ?nosplit to run the unsplit build.
const dist = new URLSearchParams(location.search).has("nosplit") ? "/dist-nosplit/" : "/dist/";

// Lists every .wasm download, newest first, to show what each page costs. Fed by the browser's resource timing
// entries, so it sees every fetch, whoever makes it.
const log = document.querySelector("#downloads");
const kb = (bytes) => `${(bytes / 1024).toFixed(1)} KB`;
new PerformanceObserver((entries) => {
  for (const entry of entries.getEntries()) {
    if (!entry.name.endsWith(".wasm")) continue;
    const file = entry.name.slice(entry.name.lastIndexOf("/") + 1);
    const text = `${file}  ${kb(entry.decodedBodySize)}  ${entry.duration.toFixed(0)} ms`;
    log.prepend(Object.assign(document.createElement("li"), { textContent: text }));
  }
}).observe({ type: "resource", buffered: true });

const { init } = await import(`${dist}index.js`);
await init();
