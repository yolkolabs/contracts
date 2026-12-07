"""Compile each pinned Sourcify input with the exact solc it names.

Library addresses are REMOVED from the settings so the output carries link
placeholders; deploy links them to OUR library address. Library addresses live
only in the metadata blob and at link sites, so codegen is unchanged.

Usage: python3 -I tools/build.py   (run from contracts/l0) -> out/<name>.json
"""
import hashlib, json, os, subprocess, sys

SVM = os.path.expanduser("~/Library/Application Support/svm")

def solc_path(version):  # "0.8.17+commit.8df45f5f"
    v = version.split("+")[0]
    p = os.path.join(SVM, v, f"solc-{v}")
    if not os.path.exists(p):
        sys.exit(f"solc {v} not installed (run: forge build once with that version, or svm install {v})")
    return p

def verify_lock():
    want = dict(line.split()[::-1] for line in open("inputs/LOCK"))
    for fn, h in want.items():
        got = hashlib.sha256(open(f"inputs/{fn}", "rb").read()).hexdigest()
        if got != h:
            sys.exit(f"inputs/{fn} does not match inputs/LOCK; refusing to build")

def main():
    verify_lock()
    m = json.load(open("manifest.json"))
    for name in m["contracts"]:
        doc = json.load(open(f"inputs/{name}.json"))
        meta, inp = doc["_meta"], doc["input"]
        inp["settings"].pop("libraries", None)
        r = subprocess.run([solc_path(meta["compilerVersion"]), "--standard-json"],
                           input=json.dumps(inp), capture_output=True, text=True, check=True)
        o = json.loads(r.stdout)
        errs = [e for e in o.get("errors", []) if e["severity"] == "error"]
        if errs:
            sys.exit(f"{name}: " + errs[0]["formattedMessage"])
        path, cname = meta["target"].rsplit(":", 1)
        c = o["contracts"][path][cname]
        out = {"name": name, "target": meta["target"], "compilerVersion": meta["compilerVersion"],
               "reference": meta["reference"], "abi": c["abi"],
               "bytecode": c["evm"]["bytecode"]["object"],
               "linkReferences": c["evm"]["bytecode"]["linkReferences"],
               "deployedBytecode": c["evm"]["deployedBytecode"]["object"],
               "deployedLinkReferences": c["evm"]["deployedBytecode"]["linkReferences"],
               "immutableReferences": c["evm"]["deployedBytecode"].get("immutableReferences", {})}
        # For forge scripts: 0x-prefixed creation code with link placeholders
        # zeroed, plus the byte offsets where the (single) library address goes.
        creation = out["bytecode"]
        offsets = []
        for f in out["linkReferences"].values():
            for refs in f.values():
                for r in refs:
                    offsets.append(r["start"])
                    s0 = r["start"] * 2
                    creation = creation[:s0] + "0" * 40 + creation[s0 + 40:]
        libs = [l for f in out["linkReferences"].values() for l in f]
        if len(set(libs)) > 1:
            sys.exit(f"{name}: more than one library; extend the linker")
        out["creationCode"] = "0x" + creation
        out["creationLinkOffsets"] = sorted(offsets)
        json.dump(out, open(f"out/{name}.json", "w"), indent=1)
        links = sum(len(v) for f in out["deployedLinkReferences"].values() for v in f.values())
        print(f"{name:24s} runtime={len(out['deployedBytecode'])//2:6d}B immutables={len(out['immutableReferences'])} links={links}")

if __name__ == "__main__":
    main()
