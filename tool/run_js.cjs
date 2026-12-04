const path = require('node:path');
const scriptPath = process.argv[2];
if (!scriptPath) {
  console.error('Usage: node tool/run_js.cjs <path-to-dart2js.js>');
  process.exit(1);
}
globalThis.self = globalThis;
require(path.resolve(scriptPath));
