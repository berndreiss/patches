CREATE TABLE users (
  id          int PRIMARY KEY,
  referrer_id int          -- 95% of users signed up without a referrer
);

INSERT INTO users
SELECT g, CASE WHEN g % 20 = 0 THEN (random() * 1000)::int END
FROM generate_series(1, 1000000) g;

ANALYZE users;   -- stats now say null_frac ≈ 0.95

DROP OPERATOR <!> (int, int);

CREATE OPERATOR <!> (
  LEFTARG = int, RIGHTARG = int,
  FUNCTION = int4ne,      -- internal C function, not inlinable
  RESTRICT = neqsel       -- still no NEGATOR
);

EXPLAIN SELECT * FROM users WHERE referrer_id <!> 42;

