-- Full-text search for DuckLake. Run once per lake, after USE. Run it again to update the functions.
-- The caller has a table doc: id BIGINT, len INTEGER, and any columns of its own. See README.md.
CREATE TABLE IF NOT EXISTS word(word VARCHAR, id BIGINT, pos INTEGER[]);
ALTER TABLE word SET SORTED BY (word ASC, id ASC);

-- The words of a text, in order: no case, no accents, English endings cut off. Rebuild the index if this changes.
CREATE OR REPLACE MACRO words(t) AS list_transform(regexp_extract_all(lower(strip_accents(t)), '[\p{L}\p{N}\p{Co}]+'),
  lambda w: CASE WHEN strlen(w) BETWEEN 3 AND 64 THEN stem(w, 'porter') ELSE w END);

-- First id of a batch of up to 16 million texts. Random, so writers need not agree.
CREATE OR REPLACE MACRO first_id() AS (hash(uuid()) >> 25)::BIGINT << 24;

-- A query: words and "phrases", all needed; a * after one is a prefix. One row per word. `open` is the word before a *.
CREATE OR REPLACE MACRO query_words(q) AS TABLE
  WITH part AS (SELECT unnest(regexp_extract_all(CASE
      WHEN len(regexp_extract_all(q, '"')) % 2 = 1 THEN error('A quote is not closed: ' || q) ELSE q END, '"[^"]*"\*?|[^\s"]+')) AS s),
  checked AS (SELECT row_number() OVER () AS piece, s, words(CASE
      WHEN regexp_matches(s, '^(AND|OR|NOT)$') THEN error(s || ' is not supported: all words must match. To find the word itself, write "' || s || '"')
      WHEN regexp_matches(s, '^NEAR(\(|$)') THEN error('NEAR is not supported. To find words side by side, write "one two"')
      WHEN s[1] = '^' THEN error('^ (start of text) is not supported')
      ELSE s END) AS ws FROM part)
  SELECT piece, slot::INTEGER AS slot, ws[slot] AS w, len(ws) AS size, slot = len(ws) AND regexp_matches(s, '[\p{L}\p{M}\p{N}\p{Co}"]\*$') AS open
  FROM (SELECT *, unnest(range(1, len(ws) + 1)) AS slot FROM checked);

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
  total AS (SELECT count(*) AS docs, avg(len) AS mean FROM doc)
  SELECT id, sum((CASE WHEN docs - df <= df THEN 1e-6 ELSE ln((docs - df + 0.5) / (df + 0.5)) END)
    * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * len / mean))) AS score
  FROM live CROSS JOIN total GROUP BY id HAVING count(*) = (SELECT count(DISTINCT piece) FROM want);

-- About 24 words of a text around its [best] match.
CREATE OR REPLACE MACRO snippet(t, q) AS (
  WITH token AS (SELECT unnest(ts) AS s, generate_subscripts(ts, 1) AS i
    FROM (SELECT regexp_extract_all(t, '[\p{L}\p{M}\p{N}\p{Co}]+|[^\p{L}\p{M}\p{N}\p{Co}]+') AS ts)),
  hit AS (SELECT DISTINCT i, w FROM (SELECT i, words(s)[1] AS got FROM token) JOIN (FROM query_words(q)) ON got = w OR (open AND starts_with(got, w))),
  best AS (SELECT a.i FROM hit a JOIN hit b ON b.i BETWEEN a.i AND a.i + 38 GROUP BY a.i ORDER BY count(DISTINCT b.w) DESC, a.i LIMIT 1),
  shown AS (SELECT i, CASE WHEN i IN (SELECT i FROM hit) THEN '[' || s || ']' ELSE s END AS s FROM token
    WHERE i BETWEEN coalesce((SELECT i FROM best), 1) - 9 AND coalesce((SELECT i FROM best), 1) + 38)
  SELECT CASE WHEN min(i) > 1 THEN '…' ELSE '' END || regexp_replace(string_agg(s, '' ORDER BY i), '\]([^\[\]\p{L}\p{N}]{1,2})\[', '\1', 'g')
    || CASE WHEN max(i) < (SELECT max(i) FROM token) THEN '…' ELSE '' END FROM shown);
