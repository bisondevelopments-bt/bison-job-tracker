#!/usr/bin/env python3
"""Put the company's own name, email, people, colors and web address into the app, from company.json.

The code is written with Bison's information in it. This runs at the start of every deploy, on GitHub's
temporary copy only, and swaps in whatever company.json says. For Bison nothing changes. To set the app up
for another company: fill in company.json, replace the three static/icon-*.png files, and deploy.

  python3 scripts/company.py           swap in the information (and hand the names to the deploy steps)
  python3 scripts/company.py --check   only check company.json and list what still needs a person

New code can keep saying "Bison Developments"; it is picked up here without any extra work.
"""
import json, os, re, sys
from zoneinfo import ZoneInfo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BISON = {
    "company_name": "Bison Developments", "legal_name": "Bison Developments, LLC", "short_name": "Bison", "letter": "B",
    "email": "bisondevelopments@gmail.com", "site": "https://bisondevelopments-bt.github.io", "state": "Tennessee",
    "time_zone": "America/Chicago", "main_color": "#F5B700", "dark_color": "#1D2733",
    "owner": "Allen Dixon", "access_manager": "James Monroe",
}
# These need a person when the company changes; no simple swap is right.
BY_HAND = [
    ("app/tracker.html", "const SCHEDULE=", "Build steps and inspections"),
    ("app/tracker.html", "const OPTIONS=", "Setup questions for each home"),
    ("app/tracker.html", "const PERMIT_LINKS=", "Permit websites"),
    ("static/icon-512.png", None, "App icons (icon-180, icon-192 and icon-512)"),
]
BY_HAND_STATE = [
    ("app/tracker.html", "const STATES=", "States, and the ZIP code table above it (Tennessee and Kentucky only)"),
    ("app/tracker.html", "Tennessee 811 locate request", "811 wording, notice days and ticket life"),
    ("app/tracker.html", "State Fire Marshal", "Who handles permits and septic (Claude's instructions for finding utilities)"),
    ("app/tracker.html", "Tennessee has no required form", "Lien waiver wording: have an attorney check it"),
]


def load():
    c = json.load(open(os.path.join(ROOT, "company.json"), encoding="utf-8"))
    problems = []
    for k in BISON:
        v = c.get(k)
        if not isinstance(v, str) or not v.strip():
            problems.append(f"{k} is empty")
        elif re.search(r"""['"`\\<>${}\r\n]""", v):
            problems.append(f"{k} can't have quotes, apostrophes or any of ` \\ < > $ {{ }} in it")
    if not problems:
        c = {k: c[k].strip() for k in BISON}
        c["site"] = c["site"].rstrip("/")
        if not re.fullmatch(r"https://[a-z0-9.-]+", c["site"]):
            problems.append("site should look like https://yourcompany.github.io (lowercase, nothing after it)")
        if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", c["email"]):
            problems.append("email isn't an email address")
        for k in ("main_color", "dark_color"):
            if not re.fullmatch(r"#[0-9A-Fa-f]{6}", c[k]):
                problems.append(f"{k} should look like #F5B700")
        try:
            ZoneInfo(c["time_zone"])
        except Exception:
            problems.append("time_zone should look like America/New_York")
        if len(c["letter"]) != 1:
            problems.append("letter should be one letter")
    if problems:
        sys.exit("company.json needs fixing:\n  - " + "\n  - ".join(problems))
    return c


def swaps(c):
    """(what to look for, what to put). Longer matches come first, and the text is read once, so a new name is never swapped again."""
    first = lambda k: c[k].split()[0]
    host = lambda s: s.split("//", 1)[1]
    return [
        (r"Bison Developments, LLC", c["legal_name"]),
        (r"Bison Developments", c["company_name"]),
        (re.escape(BISON["email"]), c["email"]),
        (re.escape(host(BISON["site"])), host(c["site"])),
        (r"James Monroe", c["access_manager"]), (r"'james monroe'", f"'{c['access_manager'].lower()}'"),
        (r"Allen Dixon", c["owner"]), (r"'allen dixon'", f"'{c['owner'].lower()}'"),
        (r"\b([Oo])nly James\b", lambda m: f"{m.group(1)}nly {first('access_manager')}"),
        (r"\bAllen('{1,2})s master access is permanent; his sign-in", lambda m: f"{first('owner')}{m.group(1)}s master access is permanent; this sign-in"),
        (r"\bAllen('{1,2})s master access", lambda m: f"{first('owner')}{m.group(1)}s master access"),
        (r"\['Jacob Guffey', 'James Webb'\]", "['Sam Smith', 'Pat Jones']"),
        (r"What's left on 185 Northside\?", "Which homes are running late?"),
        (r"\bin Tennessee\b(?=[.,)\s])", f"in {c['state']}"),
        (re.escape(BISON["time_zone"]), c["time_zone"]),
        (r"(?i:#F5B700)", c["main_color"]), (r"(?i:#1D2733)", c["dark_color"]),
        (r'(?<=<div class="bxsw-m">)B(?=</div>)', c["letter"]),
        (r'(?<=o\.mark \|\| ")B(?=")', c["letter"]),
        (r"\bBison\b", c["short_name"]),   # the word on its own; code names such as BisonHub and bison-hub.js stay
    ]


def files():
    out = ["bison-hub.js", "jt-adapter.js", "sw.js", "scripts/build.py"]
    for top in ("app", "supabase"):
        for d, _, names in os.walk(os.path.join(ROOT, top)):
            out += [os.path.relpath(os.path.join(d, n), ROOT) for n in names if n.endswith((".html", ".js", ".ts", ".sql"))]
    return sorted(out)


def stamp(text, rules):
    pat = re.compile("|".join(f"(?P<r{i}>{p})" for i, (p, _) in enumerate(rules)))
    def put(m):
        i = int(m.lastgroup[1:])
        want = rules[i][1]
        return want(re.match(rules[i][0], m.string[m.start():])) if callable(want) else want
    return pat.sub(put, text)


def by_hand(c):
    todo = BY_HAND + (BY_HAND_STATE if c["state"] != BISON["state"] else [])
    print("Still needs a person:")
    for f, mark, what in todo:
        line = ""
        if mark:
            src = open(os.path.join(ROOT, f), encoding="utf-8").read()
            at = src.find(mark)
            line = f", line {src.count(chr(10), 0, at) + 1}" if at >= 0 else ""
        print(f"  - {what}: {f}{line}")


def main():
    c = load()
    same = c == BISON
    if "--check" in sys.argv:
        print(f"company.json is fine: {c['company_name']}")
        if not same:
            by_hand(c)
        return
    rules, changed = swaps(c), 0
    if not same:
        for f in files():
            p = os.path.join(ROOT, f)
            with open(p, encoding="utf-8", newline="") as fh:
                old = fh.read()
            new = stamp(old, rules)
            if new != old:
                with open(p, "w", encoding="utf-8", newline="") as fh:
                    fh.write(new)
                changed += 1
    env = os.environ.get("GITHUB_ENV")
    if env:
        with open(env, "a", encoding="utf-8") as fh:
            for k in ("company_name", "site", "main_color", "dark_color"):
                fh.write(f"CO_{k.upper()}={c[k]}\n")
    print(f"{c['company_name']}: " + ("the code already says this, nothing to swap." if same else f"swapped in {changed} files."))
    if not same:
        by_hand(c)


if __name__ == "__main__":
    main()
