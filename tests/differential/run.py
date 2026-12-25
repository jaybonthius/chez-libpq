"""Runs generated statements through the library, psql and pgx and compares
values, types, tags and every field of an error."""
import os
import random
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

SEED = int(os.environ.get("SEED", "20261225"))
COUNT = int(os.environ.get("COUNT", "4000"))
OUT = os.path.abspath("build/differential")
FOLDER, PORT = os.environ["PGTEST_FOLDER"], os.environ["PGTEST_PORT"]
PSQL = os.path.join(os.environ["PG_BIN"], "psql")
DATABASE = f"host={FOLDER}/socket port={PORT} user=tester password='pencil 7' dbname=postgres"

SETUP = """
drop schema if exists differential cascade;
create schema differential;
alter role tester set search_path = differential, public;
set search_path = differential;
create type mood as enum ('sad', 'ok', 'very happy');
create domain small as int constraint is_small check (value < 100);
create type pair as (a int, "B b" text);
create table u(id int primary key, a text unique, b numeric(8,3) not null, c int constraint positive check (c >= 0),
               m mood, "odd name 東" varchar(5));
insert into u select i, 'a' || i, i / 7.0, i, 'ok', null from generate_series(1, 20) i;
create table v(u int constraint of_u references u, s small);
create function fails(n int) returns int language plpgsql as
  $$ begin raise exception 'failed with %', n using errcode = 'P0' || n, detail = E'two\\nlines', hint = 'none'; end $$;
create function inner_error() returns int language plpgsql as $$ begin return (select nosuch from u); end $$;
"""

CHARACTERS = (list("abcXYZ019 _%'\"\\;,|{}()[]") + ["\t", "\n", "\r", "é", "ß", "日", "本", "\u0301", "\ufffd",
              "\ufeff", "\U0001F600", "\u2028", "\x7f", "\x01"])


def random_text(rng, longest=12):
    return "".join(rng.choice(CHARACTERS) for _ in range(rng.randint(0, longest)))


def quote(s):
    return "'" + s.replace("'", "''") + "'"


def literal(rng, depth=0):
    integer = str(rng.choice([0, 1, -1, 2**31 - 1, -2**31, rng.randint(-10**9, 10**9)]))
    kinds = [
        lambda: f"({integer})::int",
        lambda: f"({rng.choice([2**63 - 1, -2**63, rng.randint(-10**18, 10**18)])})::bigint",
        lambda: f"{quote(str(round(rng.uniform(-1e6, 1e6), rng.randint(0, 9))))}::numeric",
        lambda: f"{quote(str(round(rng.uniform(-1e4, 1e4), 5)))}::numeric(12,{rng.randint(0, 6)})",
        lambda: f"{quote(rng.choice(['NaN', 'Infinity', '-Infinity', '1e-300', '0.1', '-0', repr(rng.uniform(-1e9, 1e9))]))}::float8",
        lambda: f"{quote(repr(rng.uniform(-1e5, 1e5)))}::float4",
        lambda: f"{quote(random_text(rng))}::text",
        lambda: f"{quote(random_text(rng))}::varchar({rng.randint(1, 20)})",
        lambda: f"{quote(random_text(rng, 5))}::char(8)",
        lambda: f"'\\x{rng.randbytes(rng.randint(0, 12)).hex()}'::bytea",
        lambda: rng.choice(["true", "false", "null", "null::int", "''"]),
        lambda: f"(date '2000-01-01' + {rng.randint(-10**6, 10**6)})",
        lambda: f"(timestamp '2000-01-01' + {rng.randint(-10**6, 10**6)} * interval '1.234567 hours')",
        lambda: f"(timestamptz '2000-01-01 00:00+00' + {rng.randint(-10**6, 10**6)} * interval '1 minute')::timestamptz({rng.randint(0, 6)})",
        lambda: f"({rng.randint(-500, 500)} * interval '1 month 3 days 04:05:06.7')",
        lambda: f"to_jsonb({quote(random_text(rng))}::text)",
        lambda: f"int4range({rng.randint(0, 5)}, {rng.randint(5, 9)}, {quote(rng.choice(['[]', '()', '[)']))})",
        lambda: "'very happy'::mood",
        lambda: f"row({rng.randint(0, 9)}, {quote(random_text(rng))})::pair",
        lambda: "'192.168.0.1/24'::inet",
        lambda: f"{quote(bin(rng.randint(0, 255))[2:])}::varbit",
        lambda: f"md5({quote(random_text(rng))})::uuid",
        lambda: "'{\"b\": 1,  \"a\": [1.10, null]}'::" + rng.choice(["json", "jsonb"]),
    ]
    if depth == 0:
        kinds.append(lambda: "array[" + ", ".join(f"{quote(random_text(rng))}::text" for _ in range(rng.randint(1, 4))) + ", null]")
    return rng.choice(kinds)()


def statement(rng):
    kind = rng.randint(0, 19)
    if kind < 8:
        names = [rng.choice(["", ' as "x y"', " as n", ' as "東 é"', ' as ""' if rng.random() < 0.05 else ""]) for _ in range(rng.randint(1, 6))]
        source = rng.choice(["", "", f" from generate_series(1, {rng.randint(0, 450)})"])
        return "select " + ", ".join(literal(rng) + n for n in names) + source, []
    if kind == 8:
        return f"select *, id + {rng.randint(0, 9)} from u where id > {rng.randint(0, 25)} order by id", []
    if kind == 9:
        return f"insert into u(id, a, b, c) values ({rng.randint(15, 30)}, {quote('a' + str(rng.randint(15, 30)))}, {rng.choice(['1.5', 'null', '123456'])}, {rng.choice(['1', '-1'])}) returning *", []
    if kind == 10:
        return f"update u set c = c - {rng.randint(0, 12)} where id <= {rng.randint(0, 20)}", []
    if kind == 11:
        return rng.choice([f"delete from u where id > {rng.randint(0, 25)}", "create table w(a int)", "truncate v",
                           "create table u(a int)", "drop table nosuch", "drop table if exists nosuch", "set local work_mem = '4MB'", "set local work_mem = 'x'"]), []
    if kind == 12:
        return f"insert into v values ({rng.randint(1, 40)}, {rng.randint(50, 150)})", []
    if kind == 13:
        words = "select 1 , ( ) from u where a = 'é' nosuch group by 東 1.5 \"b".split()
        rng.shuffle(words)
        return " ".join(words[: rng.randint(3, 12)]), []
    if kind == 14:
        return rng.choice([f"select fails({rng.randint(100, 999)})", "select inner_error()", "select 1 / 0", f"select {quote(random_text(rng))}::int",
                           "select 1; select 2", "select 'x'::mood", "select '東', nosuch", "select a.b.c.d.e from u", "select 1 / (5 - i) from generate_series(1, 9) i"]), []
    # psql leaves U+10FFFF out of what it prints.
    values = [rng.choice([None, random_text(rng), random_text(rng) + "\U0010FFFF", str(rng.randint(-99, 99))]) for _ in range(rng.randint(1, 4))]
    casts = [rng.choice(["text", "text", "int", "numeric", "varchar(3)"]) for _ in values]
    return "select " + ", ".join(f"${i + 1}::{t}" for i, t in enumerate(casts)), values


def hexed(s):
    return "~" if s is None else s.encode().hex()


def unhexed(h):
    return None if h == "~" else bytes.fromhex(h).decode()


def run(name, command):
    path = os.path.join(OUT, name + ".out")
    subprocess.run(command + [os.path.join(OUT, "cases"), path, DATABASE], check=True, stdin=subprocess.DEVNULL)
    blocks = open(path, encoding="utf-8").read().split("end\n")
    assert blocks.pop() == ""
    return blocks


NULL, FIELD, RECORD = "\x02null\x02", "\x1f", "\x1e"
PLAIN = [PSQL, "-X", "-A", "-F", FIELD, "-R", RECORD, "-P", "footer=off", "-P", f"null={NULL}"]
LABELS = ["DETAIL", "HINT", "QUERY", "CONTEXT", "SCHEMA NAME", "TABLE NAME", "COLUMN NAME", "DATATYPE NAME",
          "CONSTRAINT NAME", "LOCATION"]


def run_psql(sql):
    r = subprocess.run(PLAIN + ["-v", "VERBOSITY=verbose", "-c", "begin", "-c", sql, "-c", "rollback", DATABASE],
                       capture_output=True)
    out, err = r.stdout.decode(), r.stderr.decode()
    assert out.startswith("BEGIN\n") and out.endswith("ROLLBACK\n"), out
    return out[len("BEGIN\n"):-len("ROLLBACK\n")], err


def describe_with_psql(statements):
    """Each statement's column names and types, as \\gdesc writes them."""
    mark = "\x02mark\x02"
    script = "".join(f"{sql} \\gdesc\n\\echo '{mark}'\n" for sql in statements)
    r = subprocess.run(PLAIN + ["-q", "-t", DATABASE], input=script.encode(), capture_output=True)
    assert not r.stderr, r.stderr.decode()[:500]
    blocks = r.stdout.decode().split(mark + "\n")
    assert len(blocks) == len(statements) + 1
    return [[tuple(line.split(FIELD)) for line in block.rstrip("\n").split(RECORD)] for block in blocks[:-1]]


def psql_error(text):
    """The parts of what psql prints of an error, by their labels."""
    first = re.search(r"^(ERROR|FATAL):  (\w{5}): ", text, re.M)
    if not first:
        return None
    parts, label = {"SEVERITY": first[1], "SQLSTATE": first[2]}, "MESSAGE"
    for i, line in enumerate(text[first.end():].rstrip("\n").split("\n")):
        found = next((name for name in LABELS if line.startswith(name + ":  ")), None)
        if re.match(r"LINE \d+: ", line):
            label = None
        elif found or i == 0:
            label = found or label
            parts[label] = line[len(found) + 3:] if found else line
        elif label:
            parts[label] += "\n" + line
    return parts


def our_error(fields):
    f = [unhexed(h) for h in fields]
    parts = {"SEVERITY": f[0], "SQLSTATE": f[1], "MESSAGE": f[2], "DETAIL": f[3], "HINT": f[4], "QUERY": f[7],
             "CONTEXT": f[8], "SCHEMA NAME": f[9], "TABLE NAME": f[10], "COLUMN NAME": f[11], "DATATYPE NAME": f[12],
             "CONSTRAINT NAME": f[13], "LOCATION": f"{f[16]}, {f[14]}:{f[15]}"}
    return {k: v for k, v in parts.items() if v is not None}


def main():
    os.makedirs(OUT, exist_ok=True)
    rng = random.Random(SEED)
    cases = [statement(rng) for _ in range(COUNT)]
    subprocess.run([PSQL, "-X", "-q", "-v", "ON_ERROR_STOP=1", DATABASE], input=SETUP.encode(), check=True)
    with open(os.path.join(OUT, "cases"), "w") as f:
        for sql, values in cases:
            f.write("\t".join(map(hexed, [sql] + values)) + "\n")

    ours = run("libpq", os.environ["DRIVER"].split())
    pgx = run("pgx", [os.environ["PGX"]])
    assert len(ours) == len(pgx) == len(cases)
    differences = 0

    def report(who, case, mine, theirs):
        nonlocal differences
        differences += 1
        if differences <= 20:
            print(f"{who} differs on {case!r}\n  library: {mine!r}\n  {who}: {theirs!r}", file=sys.stderr)

    errors = 0
    for case, mine, theirs in zip(cases, ours, pgx):
        errors += mine.startswith("error")
        if mine != theirs:
            report("pgx", case, mine, theirs)

    # psql sends what it is given whole, as a script, where the library
    # sends one statement, and sends no values.
    chosen = [(c, m) for c, m in zip(cases, ours) if not c[1] and ";" not in c[0]]
    with ThreadPoolExecutor(8) as pool:
        for (case, mine), (out, err) in zip(chosen, pool.map(run_psql, [c[0] for c, _ in chosen])):
            lines = [line.split("\t") for line in mine.rstrip("\n").split("\n")]
            if lines[0][0] == "error":
                if our_error(lines[0][1:]) != psql_error(err):
                    report("psql", case, our_error(lines[0][1:]), psql_error(err))
            else:
                tag = unhexed(lines[-1][1])
                names = [unhexed(f.split(":")[0]) for f in lines[0][1:]]
                rows = [[NULL if h == "~" else unhexed(h) for h in line[1:]] for line in lines[1:-1]]
                expected = "" if not names else RECORD.join(FIELD.join(r) for r in [names] + rows) + "\n"
                expected += "" if tag.startswith("SELECT") else tag + "\n"
                if out != expected:
                    report("psql", case, expected, out)

    selects = [(c, m) for c, m in chosen if c[0].startswith("select") and m.startswith("columns\t")]
    fields = [m.split("\n")[0].split("\t")[1:] for _, m in selects]
    types = sorted({tuple(f.split(":")[1:3]) for fs in fields for f in fs})
    query = "select " + ", ".join(f"format_type({oid}, {modifier})" for oid, modifier in types)
    texts = subprocess.run(PLAIN + ["-q", "-t", "-c", query, DATABASE], check=True, capture_output=True).stdout.decode()
    text_of = dict(zip(types, texts.rstrip("\n").split(FIELD)))
    for (case, _), mine, theirs in zip(selects, fields, describe_with_psql([c[0] for c, _ in selects])):
        described = [(unhexed(f.split(":")[0]), text_of[tuple(f.split(":")[1:3])]) for f in mine]
        if described != theirs:
            report("psql", case, described, theirs)

    print(f"differential: {len(cases)} statements with pgx, {len(chosen)} with psql, {errors} of them errors, "
          f"{len(types)} types, {differences} differences")
    return 1 if differences else 0


sys.exit(main())
