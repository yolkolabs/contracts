"""Fetch the exact standard-JSON compiler input for each L0 reference address
from Sourcify and pin it under inputs/<name>.json (+ sha256 in inputs/LOCK).

Usage: python3 -I tools/fetch_sourcify.py   (run from contracts/l0)
"""
import hashlib, json, sys, urllib.request

API = "https://sourcify.dev/server/v2/contract/{chain}/{addr}?fields=compilation,sources"

def main():
    m = json.load(open("manifest.json"))
    lock = {}
    for name, c in m["contracts"].items():
        url = API.format(chain=m["chainId"], addr=c["reference"])
        with urllib.request.urlopen(url, timeout=60) as r:
            d = json.load(r)
        comp, srcs = d["compilation"], d["sources"]
        settings = dict(comp["compilerSettings"])
        target = comp["fullyQualifiedName"]
        settings.pop("compilationTarget", None)
        settings["outputSelection"] = {"*": {"*": ["abi", "evm.bytecode", "evm.deployedBytecode"]}}
        inp = {"language": comp.get("language", "Solidity"),
               "sources": {k: {"content": v["content"]} for k, v in srcs.items()},
               "settings": settings}
        meta = {"name": name, "reference": c["reference"], "match": d.get("match") or d.get("runtimeMatch"),
                "compilerVersion": comp["compilerVersion"], "target": target}
        body = json.dumps({"_meta": meta, "input": inp}, indent=1, sort_keys=True)
        open(f"inputs/{name}.json", "w").write(body)
        lock[name] = hashlib.sha256(body.encode()).hexdigest()
        print(f"{name:24s} {meta['compilerVersion']:28s} match={meta['match']} files={len(srcs)} {target}")
    open("inputs/LOCK", "w").write("".join(f"{v}  {k}.json\n" for k, v in sorted(lock.items())))

if __name__ == "__main__":
    sys.exit(main())
