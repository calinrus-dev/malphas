// Runs the `main` of an SDK C test linked by scripts/build_wasm.py --test.
import { readFile } from "node:fs/promises";

let memory;

function cString(address) {
  const bytes = new Uint8Array(memory.buffer, address >>> 0);
  return new TextDecoder().decode(bytes.subarray(0, bytes.indexOf(0)));
}

// Variadic arguments are packed at their natural alignment.
function hostLog(format, args) {
  const view = new DataView(memory.buffer);
  const text = cString(format).replace(/%([sdug])/g, (_, kind) => {
    if (kind === "g") {
      args = (args + 7) & ~7;
      args += 8;
      return view.getFloat64(args - 8, true);
    }
    args += 4;
    if (kind === "s") return cString(view.getUint32(args - 4, true));
    return kind === "d" ? view.getInt32(args - 4, true) : view.getUint32(args - 4, true);
  });
  process.stdout.write(text);
}

const { instance } = await WebAssembly.instantiate(await readFile(process.argv[2]), { env: { host_log: hostLog } });
memory = instance.exports.memory;
process.exitCode = instance.exports.main();
