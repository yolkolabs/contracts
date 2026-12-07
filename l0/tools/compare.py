"""Compare out/<name>.json runtime bytecode with on-chain code at an address.

Masked (allowed to differ): immutable slots, library link sites, CBOR metadata
blobs. Anything else that differs is a code difference and fails the check.
Also prints each immutable's on-chain value (first reference, 32 bytes).

Usage: python3 -I tools/compare.py [--rpc URL] [--target name=0xaddr ...] [names...]
Defaults: every manifest contract against its `reference` via BASE_RPC_URL (default https://mainnet.base.org).
Exit 1 if any contract has a code difference outside the masks.
"""
import json, os, sys, urllib.request

RPC = os.environ.get("BASE_RPC_URL", "https://mainnet.base.org")
MARKER = bytes.fromhex("a264697066735822")  # a2 64 'ipfs' 58 22

def rpc(url, method, params):
    req = urllib.request.Request(url, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
                                 {"content-type": "application/json"})
    r = json.load(urllib.request.urlopen(req, timeout=60))
    if "error" in r: raise RuntimeError(r["error"])
    return r["result"]

def metadata_mask(code):
    mask, i = set(), code.find(MARKER)
    while i != -1:
        mask.update(range(i, i + 53)); i = code.find(MARKER, i + 1)
    return mask

def compare(art, chain):
    local = bytes.fromhex(art["deployedBytecode"].replace("__$", "00").replace("$__", "00")) if "__$" in art["deployedBytecode"] else None
    hexs = art["deployedBytecode"]
    # replace link placeholders (40 hex chars each) with zeros before decoding
    for f in art["deployedLinkReferences"].values():
        for refs in f.values():
            for r in refs:
                s = r["start"] * 2; hexs = hexs[:s] + "0" * (r["length"] * 2) + hexs[s + r["length"] * 2:]
    local = bytes.fromhex(hexs)
    imm = {i for refs in art["immutableReferences"].values() for r in refs for i in range(r["start"], r["start"] + r["length"])}
    link = {i for f in art["deployedLinkReferences"].values() for refs in f.values() for r in refs for i in range(r["start"], r["start"] + r["length"])}
    meta = metadata_mask(chain)
    if len(local) != len(chain):
        return {"ok": False, "why": f"length {len(local)} vs {len(chain)}"}
    diff = [i for i in range(len(local)) if local[i] != chain[i]]
    code_diff = [i for i in diff if i not in imm and i not in link and i not in meta]
    return {"ok": not code_diff, "len": len(local), "diff": len(diff), "code_diff": len(code_diff),
            "in_meta": len([i for i in diff if i in meta]), "first": code_diff[0] if code_diff else None}

def immutables(art, chain):
    out = {}
    for ast_id, refs in art["immutableReferences"].items():
        r = refs[0]; out[ast_id] = "0x" + chain[r["start"]:r["start"] + r["length"]].hex()
    return out

def main(argv):
    url, targets, names = RPC, {}, []
    it = iter(argv)
    for a in it:
        if a == "--rpc": url = next(it)
        elif a == "--target": n, addr = next(it).split("="); targets[n] = addr
        else: names.append(a)
    m = json.load(open("manifest.json"))
    names = names or list(targets) or [n for n, c in m["contracts"].items() if c.get("reference")]
    bad = 0
    for n in names:
        art = json.load(open(f"out/{n}.json"))
        addr = targets.get(n, m["contracts"][n]["reference"])
        chain = bytes.fromhex(rpc(url, "eth_getCode", [addr, "latest"])[2:])
        res = compare(art, chain)
        bad += 0 if res["ok"] else 1
        print(f"{n:24s} {addr} {'OK ' if res['ok'] else 'DIFF'} {json.dumps({k: v for k, v in res.items() if k != 'ok'})}")
        if res.get("len"):
            for k, v in immutables(art, chain).items(): print(f"    immutable[{k}] = {v}")
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
