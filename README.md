# ducklake-fts

Full-text search for [DuckLake](https://ducklake.select), in plain SQL. No extension of its own, no server, no index file on your machine: the index is one more table in the lake, and the search functions are stored there too. Whoever can open the lake can search it.

```sql
SELECT snippet(text, 'running penguin'), score
FROM find('running penguin') JOIN doc USING (id) ORDER BY score DESC LIMIT 10;
```

Hits and BM25 scores are those of SQLite FTS5 (`porter unicode61`); the tests compare the two.

## Set up

DuckDB 2.0 with its own `ducklake` and `fts` extensions (only the word stemmer of `fts` is used).

```sql
ATTACH 'ducklake:catalog.duckdb' AS lake (DATA_PATH 'data/');
USE lake;                                                   -- the functions look for doc and word here
CREATE TABLE doc(id BIGINT, len INTEGER, text VARCHAR);     -- id and len, then any columns you like
.read fts.sql
```

`USE` is needed in every session, whatever name you attach the lake under.

## Add texts

```sql
CREATE TEMP TABLE new_doc AS
  SELECT first + row_number() OVER () AS id, text, words(text) AS words
  FROM my_texts, (SELECT first_id() AS first);
BEGIN;
INSERT INTO doc SELECT id, len(words), text FROM new_doc;
.read add.sql
COMMIT;
```

- Only the new texts are indexed. They and their index appear together or not at all.
- Many writers can add at the same time. Each batch gets a random range of ids, so there is no counter to fight over. Up to 16 million texts in a batch.
- Two batches in the same range: 1 chance in 10,000 after 10,000 batches. `SELECT count(*) = count(DISTINCT id) FROM doc` tells; rebuilding helps.

**Remove** texts, in one transaction: `DELETE FROM word WHERE id IN (SELECT id FROM doc WHERE ...)`, then `DELETE FROM doc WHERE ...`. The second alone is enough for them not to be found or counted, and is faster; their words then stay until a rebuild. **Change** a text: remove it and add the new one.

**Rebuild**: delete everything from `word` and `doc`, then add all texts again. Nothing in the index is worth saving.

**Merge** small files now and then: `CALL ducklake_merge_adjacent_files('lake')`. DuckLake keeps the old files until you expire snapshots and clean up.

## Queries

| Write | Finds texts with |
|---|---|
| `running penguin` | both words, in any form: run, runs, Penguins |
| `"to the café"` | these words side by side |
| `sshd_config.d` | the same: `sshd`, `config`, `d` side by side |
| `pengu*` | words that begin so |
| `"to the pengu"*` | the same for the last word of a phrase |
| `penguin OR walrus` | one of them, or both |
| `penguin NOT walrus` | the first and not the second |
| `run penguin OR run walrus` | `run`, and one of the others |

A space binds first, then `NOT`, `AND`, `OR`, as in FTS5: `a NOT b c` leaves out texts with both `b` and `c`. Operators are in capitals; `or` and `"OR"` are words.

The rule: a query that FTS5 takes finds the same here, or gives an error that says what to write. Errors: `( )`, `NEAR`, `^`, `|`, a `*` inside a word, and `:` or `+` next to a word. Put such text in quotes: `"localhost:8080"`.

## Functions

| | |
|---|---|
| `find(query)` | table of `id, score` |
| `snippet(text, query)` | about 24 words around the best match, `[marked]` |
| `words(text)` | the words of a text, as indexed |
| `first_id()` | first id for a batch |

`word(word, id, pos)` is the index: one row per word and text, sorted by word, with all positions. That is why a search reads little, also from S3.

## Speed

740,000 texts, 830 MB, 12 cores, local disk, encrypted lake: index built in 45 to 70 s, 256 MB. A search takes 0.2 to 0.5 s in a new process.

From S3 the first search of a word has to fetch its part of the index. [`cache_httpfs`](https://duckdb.org/community_extensions/extensions/cache_httpfs) keeps it on disk.

## Differences from SQLite FTS5

- The stemmers differ for words in `-bly` and `-logy`: SQLite finds `possible` when you search `possibly`, this does not.
- No `( )`, `NEAR`, `^` or column filters.
- Names like `sshd_config.d` need no quotes. `C++` and `std::vector` too.
- `snippet` may mark a word from a part of an `OR` that does not match.
- Other languages: only case and accents are handled. Text without spaces, like Japanese, is one long word.

## Use from Rust

The crate has no code, only the two files as strings: `ducklake_fts::SETUP` and `ducklake_fts::ADD`.

## Test

`python3 tests/test.py [SEED]`, with `duckdb` on the PATH: random texts, queries, deletes and merges, compared with SQLite FTS5; also strings of random words and signs, where an error is fine and other hits are not. `tests/porter.tsv` comes from the tests of SQLite 3.50.4 (public domain).

Before 0.3 this was `fts5-ducklake`, a Rust library that used SQLite to split words. It is in the git history.

MIT
