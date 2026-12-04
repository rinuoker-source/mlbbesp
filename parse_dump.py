#!/usr/bin/env python3
# parse_dump.py — pull MLBB ESP offsets out of mlbb_dump.json into paste-ready #defines.
# usage: python3 parse_dump.py [mlbb_dump.json]

import json, sys, re

PATH = sys.argv[1] if len(sys.argv) > 1 else "mlbb_dump.json"

FIELDS = {
    "OFF_F_GAMEOBJECT": ("Hero", ["gameobject", "m_gameobject", "m_cachedptr"]),
    "OFF_F_HP":         ("Hero", ["currenthp", "curhp", "m_hp", "hp", "health", "currenthealth"]),
    "OFF_F_TEAM":       ("Hero", ["teamid", "m_team", "team", "camp", "side"]),
    "OFF_GO_TRANSFORM": ("GameObject", ["m_transform", "transform"]),
}
METHODS = {
    "OFF_HERO_UPDATE_RVA":       ("Hero",      ["update"]),
    "OFF_CAMERA_LATEUPDATE_RVA": ("Camera",    ["lateupdate"]),
    "OFF_TRANSFORM_GET_POS_RVA": ("Transform", ["get_position"]),
    "OFF_CAMERA_GET_MAIN_RVA":   ("Camera",    ["get_main"]),
    "OFF_CAMERA_W2S_RVA":        ("Camera",    ["worldtoscreenpoint"]),
}

def load(path):
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        return json.load(f)

def get(d, *keys):
    for k in keys:
        if isinstance(d, dict) and k in d:
            return d[k]
    return None

def to_int(v):
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        m = re.search(r"0x[0-9a-fA-F]+|\d+", v)
        if m:
            return int(m.group(0), 0)
    return None

def iter_classes(data):
    if isinstance(data, dict):
        for key in ("classes", "Classes", "types", "Types", "ScriptMetadata"):
            if key in data and isinstance(data[key], list):
                yield from data[key]
                return
        for v in data.values():
            if isinstance(v, dict):
                yield v
    elif isinstance(data, list):
        yield from data

def cls_name(c):
    return (get(c, "Name", "name", "TypeName", "typeName") or "")

def members(c, *keys):
    for k in keys:
        m = get(c, k)
        if isinstance(m, list):
            return m
    return []

def member_name(m):
    return (get(m, "Name", "name") or "")

def member_off(m):
    return to_int(get(m, "Offset", "offset"))

def method_rva(m):
    for k in ("RVA", "rva", "Offset", "offset", "VA", "va", "Address", "address"):
        v = to_int(get(m, k))
        if v is not None:
            return k, v
    return None, None

def pick(members_list, name_getter, candidates):
    hits = []
    for m in members_list:
        nm = name_getter(m).lower()
        for c in candidates:
            if c in nm:
                hits.append((candidates.index(c), m))
                break
    hits.sort(key=lambda x: x[0])
    return [m for _, m in hits]

def main():
    try:
        data = load(PATH)
    except Exception as e:
        print(f"// failed to read {PATH}: {e}")
        sys.exit(1)

    classes = {}
    for c in iter_classes(data):
        n = cls_name(c)
        if n:
            classes[n] = c
            classes[n.split(".")[-1]] = c

    print(f"// generated from {PATH}\n")

    for macro, (cname, cands) in FIELDS.items():
        c = classes.get(cname)
        if not c:
            print(f"// {macro}: class {cname} not found")
            continue
        flds = members(c, "Fields", "fields")
        got = pick(flds, member_name, cands)
        got = [m for m in got if member_off(m) is not None]
        if not got:
            print(f"// {macro}: no field match in {cname} (looked for {cands})")
            continue
        best = got[0]
        print(f"#define {macro} 0x{member_off(best):X}   // {cname}.{member_name(best)}")
        for alt in got[1:3]:
            print(f"//   alt: 0x{member_off(alt):X}  {cname}.{member_name(alt)}")

    print()

    for macro, (cname, cands) in METHODS.items():
        c = classes.get(cname)
        if not c:
            print(f"// {macro}: class {cname} not found")
            continue
        mths = members(c, "Methods", "methods")
        got = pick(mths, member_name, cands)
        rows = []
        for m in got:
            k, v = method_rva(m)
            if v is not None:
                rows.append((k, v, member_name(m)))
        if not rows:
            print(f"// {macro}: no method match in {cname} (looked for {cands})")
            continue
        k, v, nm = rows[0]
        print(f"#define {macro} 0x{v:X}   // {cname}.{nm}  (from '{k}')")
        for ak, av, an in rows[1:3]:
            print(f"//   alt: 0x{av:X}  {cname}.{an}  (from '{ak}')")

    print("\n// NOTE: method RVAs must be relative to the image base. If your dump only gives VA,")
    print("//       subtract the module's preferred base. Verify one known offset before trusting all.")

if __name__ == "__main__":
    main()
