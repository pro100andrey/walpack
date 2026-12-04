import { readFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

const mjsPath = process.argv[2];
if (!mjsPath) {
  console.error('Usage: node tool/run_wasm.mjs <path-to-dart2wasm.mjs>');
  process.exit(1);
}

const wasmPath = mjsPath.replace(/\.mjs$/, '.wasm');
const dart2wasm = await import(pathToFileURL(mjsPath).href);
const wasmBytes = await readFile(wasmPath);

if (typeof dart2wasm.compile === 'function') {
  const compiled = await dart2wasm.compile(wasmBytes);
  const app = await compiled.instantiate({});
  app.invokeMain();
} else {
  const module = await WebAssembly.compile(wasmBytes);
  const instance = await dart2wasm.instantiate(module, {});
  dart2wasm.invoke(instance);
}
