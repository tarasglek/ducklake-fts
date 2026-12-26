-- Full-text search for DuckLake. Run once per lake, after USE. Run it again to update the functions.
-- The caller has a table doc: id BIGINT, len INTEGER, and any columns of its own. See README.md.
CREATE TABLE IF NOT EXISTS word(word VARCHAR, id BIGINT, pos INTEGER[]);
ALTER TABLE word SET SORTED BY (word ASC, id ASC);

-- The words of a text, in order: no case, no accents, English endings cut off. Rebuild the index if this changes.
CREATE OR REPLACE MACRO words(t) AS list_transform(regexp_extract_all(lower(strip_accents(t)), '[\p{L}\p{N}\p{Co}]+'),
  lambda w: CASE WHEN strlen(w) BETWEEN 3 AND 64 THEN stem(w, 'porter') ELSE w END);

-- First id of a batch of up to 16 million texts. Random, so writers need not agree.
CREATE OR REPLACE MACRO first_id() AS (hash(uuid()) >> 25)::BIGINT << 24;

-- A query, as in SQLite FTS5: words and "phrases", a * after one is a prefix; AND, OR, NOT. What SQLite reads in another way is an error.
-- A space binds first, then NOT, AND, OR. So a query is parts between ORs, and a part is groups: one that must match (veto 0), and one for each NOT.
-- One row per word. `piece` is a word or phrase, `needs` how many of them its group has, `open` is the word before a *.
CREATE OR REPLACE MACRO query_words(q) AS TABLE
  WITH cut AS (SELECT regexp_extract_all(CASE WHEN len(regexp_extract_all(q, '"')) % 2 = 1 THEN error('A quote is not closed: ' || q) ELSE q END,
      '"(?:[^"]|"")*"\*?|[^\s"]+') AS ss),
  token AS (SELECT ss, piece, ss[piece] AS s, s IN ('AND', 'OR', 'NOT') AS op, s[1] <> '"' AS bare, regexp_matches(s, '[\p{L}\p{M}\p{N}\p{Co}"]\*$') AS open
    FROM (SELECT ss, unnest(range(1, len(ss) + 1)) AS piece FROM cut)),
  checked AS (SELECT piece, s, op, open, words(CASE
      WHEN op AND (piece = 1 OR piece = len(ss) OR ss[piece + 1] IN ('AND', 'OR', 'NOT')) THEN error(s || ' needs a word before and after it. To find the word itself, write "' || s || '"')
      WHEN bare AND regexp_matches(s, '^NEAR(\(|$)') THEN error('NEAR is not supported. To find words side by side, write "one two"')
      WHEN bare AND contains(s, '^') THEN error('^ (start of text) is not supported')
      WHEN bare AND contains(s, '|') THEN error('For one or the other, write OR, not |')
      WHEN bare AND regexp_matches(s, '[()]') THEN error('( ) are not supported. Write a b OR a c for a (b OR c), and put names like "f()" in quotes')
      WHEN bare AND contains(CASE WHEN open THEN s[:-2] ELSE s END, '*') THEN error('* is only for the end of a word. Put other text in quotes: "' || s || '"')
      WHEN bare AND regexp_matches(s, '(^|[^:]):($|[^:/])|^\+|[^+]\+$') THEN error('Put text with : or + in quotes: "' || s || '"')
      WHEN NOT op AND len(ss) > 1 AND len(words(s)) = 0 THEN error('No word in ' || s)
      ELSE s END) AS ws FROM token),
  placed AS (SELECT *, max(CASE WHEN s = 'OR' THEN piece ELSE 0 END) OVER before AS part,
      coalesce(last_value(CASE WHEN s = 'NOT' THEN piece WHEN op THEN 0 END IGNORE NULLS) OVER before, 0) AS veto
    FROM checked WINDOW before AS (ORDER BY piece))
  SELECT piece, part, veto, needs, slot::INTEGER AS slot, ws[slot] AS w, len(ws) AS size, slot = len(ws) AND open AS open
  FROM (SELECT *, count(*) OVER (PARTITION BY part, veto) AS needs, unnest(range(1, len(ws) + 1)) AS slot FROM placed WHERE NOT op);

-- Texts that match, with BM25 as SQLite FTS5 counts it; higher is better. Only texts that are in doc.
CREATE OR REPLACE MACRO find(q) AS TABLE
  WITH want AS MATERIALIZED (FROM query_words(q)),
  hit AS (
    SELECT piece, size, slot, id, unnest(pos) - slot AS start FROM word JOIN want ON word = w WHERE NOT open
    UNION ALL
    SELECT piece, size, slot, id, unnest(pos) - slot FROM word JOIN want ON word >= w AND word < w || chr(1114111) WHERE open),
  found AS (SELECT piece, id, count(*) AS tf FROM
    (SELECT piece, id, start FROM hit GROUP BY piece, id, start HAVING count(DISTINCT slot) = max(size)) GROUP BY piece, id),
  live AS (SELECT piece, id, tf, len, count(*) OVER (PARTITION BY piece) AS df FROM found JOIN doc USING (id)),
  total AS (SELECT count(*) AS docs, avg(len) AS mean FROM doc),
  scored AS (SELECT id, piece, (CASE WHEN docs - df <= df THEN 1e-6 ELSE ln((docs - df + 0.5) / (df + 0.5)) END)
    * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * len / mean)) AS points FROM live CROSS JOIN total),
  matched AS (SELECT id, part, veto, sum(points) AS points FROM scored JOIN (FROM want WHERE slot = 1) USING (piece)
    GROUP BY id, part, veto HAVING count(*) = max(needs)),
  good AS (SELECT id, sum(points) AS points FROM matched GROUP BY id, part HAVING max(veto) = 0)
  SELECT id, sum(points) AS score FROM good GROUP BY id;

-- About 24 words of a text around its [best] match.
CREATE OR REPLACE MACRO snippet(t, q) AS (
  WITH token AS (SELECT unnest(ts) AS s, generate_subscripts(ts, 1) AS i
    FROM (SELECT regexp_extract_all(t, '[\p{L}\p{M}\p{N}\p{Co}]+|[^\p{L}\p{M}\p{N}\p{Co}]+') AS ts)),
  hit AS (SELECT DISTINCT i, w FROM (SELECT i, words(s)[1] AS got FROM token) JOIN (FROM query_words(q) WHERE veto = 0) ON got = w OR (open AND starts_with(got, w))),
  best AS (SELECT a.i FROM hit a JOIN hit b ON b.i BETWEEN a.i AND a.i + 38 GROUP BY a.i ORDER BY count(DISTINCT b.w) DESC, a.i LIMIT 1),
  shown AS (SELECT i, CASE WHEN i IN (SELECT i FROM hit) THEN '[' || s || ']' ELSE s END AS s FROM token
    WHERE i BETWEEN coalesce((SELECT i FROM best), 1) - 9 AND coalesce((SELECT i FROM best), 1) + 38)
  SELECT CASE WHEN min(i) > 1 THEN '…' ELSE '' END || regexp_replace(string_agg(s, '' ORDER BY i), '\]([^\[\]\p{L}\p{N}]{1,2})\[', '\1', 'g')
    || CASE WHEN max(i) < (SELECT max(i) FROM token) THEN '…' ELSE '' END FROM shown);
