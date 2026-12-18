import { init } from "virtual:swift-wasm?js";

// Lists every .wasm download, newest first, to show what each page costs. Fed by the browser's resource timing
// entries, so it sees every fetch, whoever makes it.
const log = document.querySelector("#downloads");
const kb = (bytes) => `${(bytes / 1024).toFixed(1)} KB`;
new PerformanceObserver((entries) => {
  for (const entry of entries.getEntries()) {
    const file = new URL(entry.name).pathname.split("/").pop();
    if (!file.endsWith(".wasm")) continue;
    // The size over the wire: compressed, if the server compresses.
    const text = `${file}  ${kb(entry.encodedBodySize)}  ${entry.duration.toFixed(0)} ms`;
    log.prepend(Object.assign(document.createElement("li"), { textContent: text }));
  }
}).observe({ type: "resource", buffered: true });

await init();
