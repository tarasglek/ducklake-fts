#!/usr/bin/env python3
"""Same hits and scores as SQLite FTS5: python3 tests/test.py [SEED]. Needs duckdb 2.0 on PATH."""
import json, pathlib, random, re, sqlite3, subprocess, sys, tempfile

here = pathlib.Path(__file__).resolve().parent
top = here.parent
seed = int(sys.argv[1]) if len(sys.argv) > 1 else 1
rnd = random.Random(seed)
tmp = tempfile.TemporaryDirectory()
SETUP = f"""LOAD ducklake; LOAD fts; ATTACH 'ducklake:{tmp.name}/cat.duckdb' AS lake (DATA_PATH '{tmp.name}/data/'); USE lake;\n"""


def duck(sql, bail=("-bail",)):
    r = subprocess.run(["duckdb", "-no-init", "-no-agent", *bail, "-jsonlines"], input=sql, capture_output=True, text=True, cwd=top)
    return r.returncode, [json.loads(x) for x in r.stdout.splitlines() if x.startswith("{")], r.stderr


def run(sql):
    code, rows, err = duck(SETUP + sql)
    assert code == 0, err
    return rows


def quote(s):
    return "'" + s.replace("'", "''") + "'"


run(".read fts.sql\nCREATE TABLE doc(id BIGINT, len INTEGER, n INTEGER);")
run(".read fts.sql")  # again: only updates

# Endings: DuckDB and SQLite have slightly different Porter stemmers. These differ, and only these.
pairs = [x.rstrip("\n").split("\t") for x in open(here / "porter.tsv", encoding="utf-8")]
got = run(f"SELECT column0 AS a, column1 AS b, words(column0) AS w FROM read_csv('{here}/porter.tsv', delim='\t', header=false, all_varchar=true, quote='')")
odd = [x["a"] for x in got if x["w"] != [x["b"]]]
assert len(got) == len(pairs) and len(odd) < 30 and all(x.endswith(("bly", "blies", "logy", "logies")) or x in ("ies", "eed") for x in odd), odd

# Every kind of character, against the words SQLite finds.
lite = sqlite3.connect(":memory:")
lite.execute("CREATE VIRTUAL TABLE d USING fts5(text, tokenize='porter unicode61')")
lite.execute("CREATE VIRTUAL TABLE v USING fts5vocab(d, instance)")
odd = set(odd)
vocab = [a for a, _ in pairs if a not in odd]
common = rnd.sample(vocab, 12)
special = ["café", "ÅNGSTRÖM", "naïve", "sshd_config.d", "C++", "100%", "日本語", "мир", "is", "as", "x86_64", "été", "!!!", "don't", "\t", "a.b.c"]


def text():
    n = rnd.choice([0, 1, 3, 20, 200])
    return " ".join(rnd.choice(rnd.choice([common, common, vocab, special])) for _ in range(n))


texts, live, n = {}, set(), 0


def add(count):
    global n
    new = [(n + i + 1, text()) for i in range(count)]
    n += count
    run(f"""CREATE TEMP TABLE new_doc AS SELECT first + n AS id, n, words(t) AS words FROM (VALUES {','.join(f'({i},{quote(t)})' for i, t in new)}) x(n, t), (SELECT first_id() AS first);
        BEGIN; INSERT INTO doc SELECT id, len(words), n FROM new_doc;\n.read add.sql\nCOMMIT;""")
    for i, t in new:
        lite.execute("INSERT INTO d(rowid, text) VALUES (?, ?)", (i, t))
        texts[i] = t
        live.add(i)


def query():
    """The same query for us and for SQLite, which needs quotes around names like sshd_config.d."""
    ours, fts = "", ""
    for i in range(rnd.choice([1, 1, 2, 3, 4, 7])):
        words = [x for x in texts[rnd.choice(sorted(live))].split() if any(c.isalnum() for c in x)] or ["absent"]
        at, size = rnd.randrange(len(words)), rnd.choice([1, 1, 2, 3])
        piece = " ".join(words[at:at + size]) if rnd.random() < 0.6 else rnd.choice(common + special[:12] + ["absent"])
        star = "*" if rnd.random() < 0.25 and piece[-1].isalnum() else ""
        op = rnd.choice([" ", " ", " AND ", " OR ", " OR ", " NOT "]) if i else ""
        ours += op + (f'"{piece}"' if " " in piece else piece) + star
        fts += op + f'"{piece}"' + star
    return ours, fts


def sqlite(q):
    """Hits of SQLite, or None if it does not take the query."""
    try:
        return {r: -s for r, s in lite.execute("SELECT rowid, bm25(d) FROM d WHERE d MATCH ?", (q,))}
    except sqlite3.OperationalError:
        return None


def compare(count):
    hits = 0
    qs = [query() for _ in range(count)]
    out = run("".join(f"SELECT {i} AS q, n, score FROM find({quote(q)}) JOIN doc USING (id);\n" for i, (q, _) in enumerate(qs)))
    mine = {}
    for r in out:
        assert r["n"] not in mine.setdefault(r["q"], {}), (seed, qs[r["q"]][0], "twice")
        mine[r["q"]][r["n"]] = r["score"]
    for i, (q, f) in enumerate(qs):
        want, have = sqlite(f), mine.get(i, {})
        assert want.keys() == have.keys(), (seed, q, f, sorted(want.keys() ^ have.keys())[:5])
        # A score is the sum over the parts between ORs. SQLite is asked for each: in a whole query, it sometimes
        # counts words of a part that does not match, in the first texts of the table.
        parts = [sqlite(x) for x in f.split(" OR ")]
        for k in have:
            score = sum(x.get(k, 0) for x in parts)
            assert abs(score - have[k]) < 1e-6 * max(1, abs(score)), (seed, q, k, score, have[k])
        hits += len(want)
    return count, hits


def junk(count):
    """Whatever SQLite takes gives the same hits here, or an error."""
    a, b, c = common[:3]
    bits = [a, b, c, a, b, c, "text", "AND", "OR", "NOT", "NEAR", "or", " ", " ", " ", " ", " ", '"', '"', *"()|+:*^-{},.'5", "\t", "\n"]
    qs = ["".join(rnd.choice(bits) for _ in range(rnd.randint(1, 9))) for _ in range(count)]
    qs += [re.sub(r"\b[ab]\b", lambda m: a if m[0] == "a" else b, x) for x in ("a +b", "a+ b", "a+b", "a + b", '"a"+b', '"a""b"', "a*b", "a *b", "a *", "a**", "a^b", "a ^ b",
        "text:a", "text :a", "text: a", "{text}:a", "{text} : a", "-text:a", 'text:"a"', '"a"b', '"a"*b', 'a AND"b"', '"a"OR b', "a\nOR\tb", "NEAR (a b)", "a NOT b a")]
    _, out, err = duck(SETUP + "".join(f"SELECT {i} AS q, (SELECT coalesce(list(n), []) FROM find({quote(q)}) JOIN doc USING (id)) AS ns;\n" for i, q in enumerate(qs)), ())
    mine = {r["q"]: set(r["ns"]) for r in out}
    assert err.count("Error:") == err.count("Invalid Input Error:") == len(qs) - len(mine), err[:500]
    same = 0
    for i, q in enumerate(qs):
        want = sqlite(q)
        if want is not None and i in mine:
            assert mine[i] == want.keys(), (seed, q, len(mine[i]), len(want))
            same += 1
    return same


total = [0, 0]
for step in range(6):
    add(rnd.choice([1, 30, 200]))
    gone = rnd.sample(sorted(live), len(live) // 10)
    if gone:
        which = f"doc WHERE n IN ({','.join(map(str, gone))})"
        # Both ways that the README gives.
        run((f"BEGIN; DELETE FROM word WHERE id IN (SELECT id FROM {which}); DELETE FROM {which}; COMMIT;") if step % 3 else f"DELETE FROM {which}")
        for i in gone:
            lite.execute("DELETE FROM d WHERE rowid = ?", (i,))
            live.discard(i)
    if step % 2:
        run("CALL ducklake_merge_adjacent_files('lake')")
    total = [a + b for a, b in zip(total, compare(40))]

same = junk(400)

for q, why in {"OR a": "OR needs", "a NOT": "NOT needs", "NOT a": "NOT needs", "a AND OR b": "AND needs", "NEAR(a b)": "NEAR is not", "^a": "^ (start",
        '"a': "not closed", "a|b": "write OR", "a | b": "write OR", "a (b OR c)": "a b OR a c", "f()": "quotes", "a*b": "* is only", "*.md": "* is only",
        "x:y": "quotes", "a +b": "quotes", "a - b": "No word in"}.items():
    code, _, err = duck(SETUP + f"FROM find({quote(q)});")
    assert code and why in err, (q, err)
assert run("SELECT count(*) AS n FROM find('!!!')") == [{"n": 0}]
run("FROM find('\"OR\"')")  # quoted, it is a word
show = lambda t, q: run(f"SELECT snippet({quote(t)}, {quote(q)}) AS s")[0]["s"]
assert show("see /etc/ssh/sshd_config.d now", "sshd_config.d") == "see /etc/ssh/[sshd_config.d] now"
assert show("The Cafés run", "café runs") == "The [Cafés run]"
assert show("a " * 50 + "walrus " + "b " * 50, "wal*") == "…" + " a" * 4 + " [walrus]" + " b" * 19 + "…"
assert show("one two three", "one OR three NOT two") == "[one] two [three]"
assert show("", "x") in ("", None)

# Writers do not wait for each other or fail. A file catalog has one writer, so this only checks that ids differ.
ids = {r["f"] for r in run("SELECT first_id() AS f FROM range(1000)")}
assert len(ids) == 1000 and min(ids) >= 0 and all(i % (1 << 24) == 0 for i in ids)
print(f"seed {seed}: {total[0]} queries, {total[1]} hits, all as in SQLite FTS5 {sqlite3.sqlite_version}; also {same} odd queries")
