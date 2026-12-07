// Deployed-bytecode check (D107, S78): is the code at an address the code `forge build` produces now?
//
//   node --import tsx scripts/verify-deployed-bytecode.mts --rpc <url> [--out out] Name=0xAddr ...
//
// For each Name=0xAddr: reads the runtime code with eth_getCode, loads `<out>/<Name>.sol/<Name>.json`,
// zeroes the immutable slots (`immutableReferences`) on both sides, drops the CBOR metadata tail on
// both sides, and compares the rest. Equal = same compiler output apart from constructor immutables
// and the metadata hash (source paths). Exit 1 on any mismatch, unreadable artifact or empty code.
//
// A clone is not an implementation: pass the YolkoDrop IMPLEMENTATION address, not a drop clone.
// Calibrate before trusting a `match`: run it once against an artifact dir built with the OTHER
// compiler setting (e.g. FOUNDRY_VIA_IR=false) and expect `body_equal=false`. S78 did this for
// the Sepolia v2 stack (legacy artifacts mismatch, via-IR artifacts match).
//
// The RPC URL carries a key: only its host is printed.
import { readFileSync } from "node:fs";
import { join } from "node:path";

const args = process.argv.slice(2);
let rpc = "";
let out = join(import.meta.dirname, "..", "out");
const targets: Array<[string, string]> = [];
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a === "--rpc") rpc = args[++i] ?? "";
  else if (a === "--out") out = args[++i] ?? "";
  else if (/^[A-Za-z0-9_]+=0x[0-9a-fA-F]{40}$/.test(a)) targets.push([a.split("=")[0], a.split("=")[1]]);
  else {
    console.error(`bytecode_check_usage unknown_arg=${a.replace(/=.*/, "=…")}`);
    process.exit(2);
  }
}
if (!rpc || targets.length === 0) {
  console.error("usage: verify-deployed-bytecode.mts --rpc <url> [--out <forge out dir>] Name=0xAddr ...");
  process.exit(2);
}
const host = new URL(rpc).host;

async function getCode(addr: string): Promise<string> {
  const res = await fetch(rpc, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_getCode", params: [addr, "latest"] }),
  });
  const j = (await res.json()) as { result?: string; error?: { message: string } };
  if (!j.result) throw new Error(`eth_getCode failed host=${host} ${j.error?.message ?? "no result"}`);
  return j.result.slice(2).toLowerCase();
}

function maskImmutables(hex: string, refs: Array<{ start: number; length: number }>): string {
  const chars = hex.split("");
  for (const { start, length } of refs) {
    for (let i = start * 2; i < Math.min((start + length) * 2, chars.length); i++) chars[i] = "0";
  }
  return chars.join("");
}

// Solidity appends CBOR metadata; its byte length sits in the last two bytes.
function stripMetadata(hex: string): string {
  const cborBytes = parseInt(hex.slice(-4), 16);
  return hex.slice(0, hex.length - (cborBytes + 2) * 2);
}

let bad = 0;
for (const [name, addr] of targets) {
  try {
    const art = JSON.parse(readFileSync(join(out, `${name}.sol`, `${name}.json`), "utf8"));
    const local = (art.deployedBytecode.object as string).slice(2).toLowerCase();
    const refs: Array<{ start: number; length: number }> = Object.values(
      (art.deployedBytecode.immutableReferences ?? {}) as Record<string, Array<{ start: number; length: number }>>,
    ).flat();
    const chain = await getCode(addr);
    if (chain.length === 0) throw new Error("no code at address");
    const equal =
      stripMetadata(maskImmutables(local, refs)) === stripMetadata(maskImmutables(chain, refs));
    if (!equal) bad++;
    console.log(
      `bytecode_check name=${name} addr=${addr} host=${host} local_bytes=${local.length / 2} chain_bytes=${chain.length / 2} immutable_slots=${refs.length} body_equal=${equal}`,
    );
  } catch (e) {
    bad++;
    console.log(`bytecode_check name=${name} addr=${addr} host=${host} error=${(e as Error).message}`);
  }
}
process.exit(bad === 0 ? 0 : 1);
