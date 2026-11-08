-- Demonstrations for the review of
-- "Account for NULLs in neqsel() and neqjoinsel() estimates"
--
-- Run each section on a patched build and on unpatched master and compare.
-- The expected numbers in the comments are worked out by hand, not taken
-- from a real run.

------------------------------------------------------------------------
-- Setup
------------------------------------------------------------------------
-- t1.a: 20000 rows, 95% NULL; the 1000 non-NULL values are 1..1000, unique.
-- t2.b: 1000 rows, values 1..1000, no NULLs.
-- The value sets are equal, so eqjoinsel's containment assumption holds
-- and any estimation error below comes only from the NULL handling.
DROP TABLE IF EXISTS t1, t2;
CREATE TABLE t1 AS
  SELECT CASE WHEN i % 20 = 0 THEN i / 20 END AS a
  FROM generate_series(1, 20000) i;
CREATE TABLE t2 AS
  SELECT i AS b FROM generate_series(1, 1000) i;
ANALYZE t1, t2;

------------------------------------------------------------------------
-- 1. Double-counting NULLs with an IS NOT NULL filter
------------------------------------------------------------------------

-- 1a. Without a filter, the patch fixes the <> estimate.
--     Actual:    1000 * 1000 - 1000 = 999000
--     Patched:   2e7 * (0.05 - 0.05/1000) = ~999000
--     Unpatched: 2e7 * (1 - 0.05/1000) = ~19999000 (20x too high)
EXPLAIN SELECT * FROM t1 JOIN t2 ON a <> b;
SELECT count(*) FROM t1 JOIN t2 ON a <> b;

-- 1b. With the filter, the scan of t1 is already estimated at 1000 rows,
--     and the join selectivity multiplies by (1 - nullfrac) a second time.
--     Actual:    999000
--     Patched:   1000 * 1000 * 0.04995 = ~49950 (20x too LOW)
--     Unpatched: 1000 * 1000 * 0.99995 = ~999950 (about right)
EXPLAIN SELECT * FROM t1 JOIN t2 ON a <> b WHERE a IS NOT NULL;
SELECT count(*) FROM t1 JOIN t2 ON a <> b WHERE a IS NOT NULL;

-- 1c. The same limitation already exists for = on both builds, which is
--     why the patch is consistent with = but newly exposed to it.
--     Actual:   1000
--     Estimate: 1000 * 1000 * (0.05 / 1000) = ~50 (20x too low)
EXPLAIN SELECT * FROM t1 JOIN t2 ON a = b WHERE a IS NOT NULL;
SELECT count(*) FROM t1 JOIN t2 ON a = b WHERE a IS NOT NULL;

-- 1d. Without the filter, = is estimated correctly (~1000), so 1c is
--     specifically about filtered NULLs being discounted twice.
EXPLAIN SELECT * FROM t1 JOIN t2 ON a = b;

------------------------------------------------------------------------
-- 2. NULL constant in the no-negator fallback
------------------------------------------------------------------------
-- The patch's operator without a negator:
CREATE OPERATOR <!> (LEFTARG = int, RIGHTARG = int, FUNCTION = int4ne,
                     RESTRICT = neqsel, JOIN = neqjoinsel);

-- "<!> NULL" can never be true (int4ne is strict), so the actual count is 0.
-- Patched fallback: 20000 * 0.995 * 0.05 = ~995 rows
SET enable_seqscan = on;
EXPLAIN SELECT * FROM t1 WHERE a <!> NULL::int;

-- Built-in <> with a negator goes through var_eq_const(), which returns 0
-- for a NULL constant: estimate rows=1 (the clamped minimum).
-- Note: the built-in operator may be constant-folded to false first,
-- giving a One-Time Filter; the <!> case above isn't, because neqsel
-- is reached through the operator's RESTRICT function.
EXPLAIN SELECT * FROM t1 WHERE a <> NULL::int;

DROP OPERATOR <!> (int, int);

------------------------------------------------------------------------
-- 3. The Storage line in the regression test output
------------------------------------------------------------------------
-- This shows that EXPLAIN ANALYZE prints the Materialize memory size, which
-- the new expected output hard-codes as "20kB".  Check whether
-- explain_mask_costs() masks it with:
--   grep -n "regexp_replace" src/test/regress/sql/planner_est.sql
-- SQL can't show the 32-bit difference itself; that needs a 32-bit build
-- (e.g. CFLAGS=-m32) or waiting for the buildfarm.
CREATE TEMP TABLE neq_nulls AS
  SELECT CASE WHEN i % 20 = 0 THEN i END AS a, i AS b
  FROM generate_series(1, 1000) i;
CREATE TEMP TABLE neq_nonulls AS
  SELECT i AS c FROM generate_series(1, 100) i;
ANALYZE neq_nulls, neq_nonulls;
SET enable_hashjoin = off; SET enable_mergejoin = off;
EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF, SUMMARY OFF, BUFFERS OFF)
SELECT * FROM neq_nulls JOIN neq_nonulls ON a <> c;
RESET enable_hashjoin; RESET enable_mergejoin;

------------------------------------------------------------------------
-- Cleanup
------------------------------------------------------------------------
DROP TABLE t1, t2;
