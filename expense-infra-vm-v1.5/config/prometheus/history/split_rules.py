#!/usr/bin/env python3
"""Split recording rules into dependency passes for backfilling.

    python3 split_rules.py slo-recording.yml <out-dir>

`promtool tsdb create-blocks-from rules` evaluates rules against the data that
is already in Prometheus, so a rule cannot read another rule's output from the
same run. This script gives every rule a pass:

    pass = 1 + the highest pass of any recorded name it references
    (no recorded name referenced -> pass 1)

and writes one file per (pass, group): <out-dir>/pass<N>-<group>.yml. Each file
keeps the rule's original group name but DROPS the group's `interval:`:
promtool uses a group's own interval over --eval-interval, and the live 30s/1m
would mean 40,320 evaluations per rule over 14 days (20,160 fifteen-day scans
for the 15d group) instead of the 4,032 / 336 that --eval-interval 5m / 1h
gives.
promtool can't pick one group out of a file, and each group needs its own
--eval-interval, hence one group per file.

Prints the assignment, then a manifest on stdout, one line per file:
    MANIFEST <pass> <group> <file>
Needs PyYAML (python3-pyyaml on RHEL).
"""

import os
import re
import sys

import yaml


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: split_rules.py <rules.yml> <out-dir>")
    src, out_dir = sys.argv[1], sys.argv[2]
    with open(src, encoding="utf-8") as f:
        doc = yaml.safe_load(f)

    rules = []  # (group, index, rule)
    for g in doc["groups"]:
        for i, r in enumerate(g["rules"]):
            if "record" not in r:
                sys.exit("%s: only recording rules can be backfilled (found alert %s)" % (src, r.get("alert")))
            rules.append((g, i, r))

    recorded = {r["record"] for _, _, r in rules}
    token = re.compile(r"[a-zA-Z_:][a-zA-Z0-9_:]*")
    deps = {r["record"]: sorted(set(token.findall(str(r["expr"]))) & recorded - {r["record"]}) for _, _, r in rules}

    passes = {}

    def pass_of(name, seen=()):
        if name in passes:
            return passes[name]
        if name in seen:
            sys.exit("dependency cycle at %s" % name)
        p = 1 + max([pass_of(d, seen + (name,)) for d in deps[name]], default=0)
        passes[name] = p
        return p

    for _, _, r in rules:
        pass_of(r["record"])

    os.makedirs(out_dir, exist_ok=True)
    files = {}  # (pass, group name) -> group dict
    for g, _, r in rules:
        key = (passes[r["record"]], g["name"])
        if key not in files:
            files[key] = {k: v for k, v in g.items() if k not in ("rules", "interval")}
            files[key]["rules"] = []
        files[key]["rules"].append(r)

    width = max(len(n) for n in passes)
    for _, _, r in rules:
        name = r["record"]
        print("pass %d  %-*s  <- %s" % (passes[name], width, name, ", ".join(deps[name]) or "raw series only"))

    for (p, group), body in sorted(files.items()):
        path = os.path.join(out_dir, "pass%d-%s.yml" % (p, group))
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            yaml.safe_dump({"groups": [body]}, f, sort_keys=False, width=1000)
        print("MANIFEST %d %s %s" % (p, group, path))
    print("%d rules in %d passes, %d files" % (len(rules), max(passes.values()), len(files)))


if __name__ == "__main__":
    main()
