-- Index the texts of the temporary table new_doc(id BIGINT, words VARCHAR[]). In the transaction that adds them to doc.
INSERT INTO word SELECT w, id, list(p) FROM (SELECT id, unnest(words) AS w, generate_subscripts(words, 1)::INTEGER AS p FROM new_doc)
  GROUP BY w, id ORDER BY w, id;
