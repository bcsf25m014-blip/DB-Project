\o
\echo
\echo '---- FAILURES ----'
SELECT grp, name, detail FROM t WHERE NOT ok ORDER BY n;
\echo '---- SUMMARY ----'
SELECT grp, COUNT(*) AS tests, COUNT(*) FILTER (WHERE ok) AS passed, COUNT(*) FILTER (WHERE NOT ok) AS failed
FROM t GROUP BY grp ORDER BY MIN(n);
SELECT 'TOTAL: ' || COUNT(*) FILTER (WHERE ok) || ' passed, ' || COUNT(*) FILTER (WHERE NOT ok) || ' failed' AS result FROM t;
