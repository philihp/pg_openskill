-- API behavior tests: defaults, types, ties, errors, and the batch recipe.
\set QUIET on

DO $$
DECLARE
  r openskill.rating;
  res jsonb;
  players openskill.rating[];
BEGIN
  -- rating() defaults
  r := openskill.rating();
  IF r.mu <> 25.0 OR encode(float8send(r.sigma), 'hex') <> encode(float8send(25.0::float8 / 3.0), 'hex') THEN
    RAISE EXCEPTION 'rating() defaults wrong: %', r;
  END IF;
  r := openskill.rating(30.0);
  IF r.mu <> 30.0 THEN RAISE EXCEPTION 'rating(mu) override wrong'; END IF;
  r := openskill.rating(sigma => 2.5);
  IF r.mu <> 25.0 OR r.sigma <> 2.5 THEN RAISE EXCEPTION 'rating(sigma=>) override wrong'; END IF;

  -- ordinal
  IF openskill.ordinal(24.0, 6.0) <> 6.0 THEN RAISE EXCEPTION 'ordinal wrong'; END IF;
  IF openskill.ordinal(openskill.rating(24.0, 6.0)) <> 6.0 THEN RAISE EXCEPTION 'ordinal(rating) wrong'; END IF;

  -- rate: winner's mu goes up, loser's down; sigmas shrink toward certainty
  res := openskill.rate('[[{"mu":25,"sigma":8.333333333333334}],[{"mu":25,"sigma":8.333333333333334}]]'::jsonb);
  IF NOT ((res -> 0 -> 0 ->> 'mu')::float8 > 25.0 AND (res -> 1 -> 0 ->> 'mu')::float8 < 25.0) THEN
    RAISE EXCEPTION 'rate() direction wrong: %', res;
  END IF;

  -- ties leave equal fresh players symmetric
  res := openskill.rate(
    '[[{"mu":25,"sigma":8.333333333333334}],[{"mu":25,"sigma":8.333333333333334}]]'::jsonb,
    ARRAY[1, 1]);
  IF (res -> 0 -> 0 ->> 'mu') <> (res -> 1 -> 0 ->> 'mu') THEN
    RAISE EXCEPTION 'tied fresh players should stay equal: %', res;
  END IF;

  -- rate_1v1 round-trips the composite type
  players := openskill.rate_1v1(ARRAY[openskill.rating(), openskill.rating()], ARRAY[2, 1]);
  IF NOT ((players[2]).mu > (players[1]).mu) THEN
    RAISE EXCEPTION 'rate_1v1 rank not honored: %', players;
  END IF;

  -- errors
  BEGIN
    PERFORM openskill.rate('[[{"mu":25,"sigma":8}]]'::jsonb, ARRAY[1, 2]);
    RAISE EXCEPTION 'expected rank-length error';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%rank length%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM openskill.rate('{"nope": true}'::jsonb);
    RAISE EXCEPTION 'expected shape error';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE '%jsonb array%' THEN RAISE; END IF;
  END;

  RAISE NOTICE 'api: ok';
END
$$;

-- The README batch recipe, end to end: walk a matches table chronologically,
-- upsert ratings, produce an ordinal leaderboard.
CREATE TEMP TABLE match (
  id serial PRIMARY KEY,
  played_at timestamptz NOT NULL,
  team_a int[] NOT NULL, -- player ids
  team_b int[] NOT NULL,
  winner int NOT NULL CHECK (winner IN (1, 2))
);
CREATE TEMP TABLE player_rating (
  player_id int PRIMARY KEY,
  mu float8 NOT NULL,
  sigma float8 NOT NULL
);

INSERT INTO match (played_at, team_a, team_b, winner) VALUES
  (now() - interval '5 days', '{1,2}', '{3,4}', 1),
  (now() - interval '4 days', '{1,3}', '{2,4}', 1),
  (now() - interval '3 days', '{1,4}', '{2,3}', 1),
  (now() - interval '2 days', '{1,2}', '{3,4}', 1),
  (now() - interval '1 day',  '{2,3}', '{1,4}', 2);

DO $$
DECLARE
  m record;
  team_a jsonb;
  team_b jsonb;
  result jsonb;
  pid int;
  i int;
BEGIN
  FOR m IN SELECT * FROM match ORDER BY played_at, id LOOP
    -- seed unseen players with the default rating
    INSERT INTO player_rating (player_id, mu, sigma)
    SELECT p, (openskill.rating()).mu, (openskill.rating()).sigma
    FROM unnest(m.team_a || m.team_b) AS p
    ON CONFLICT (player_id) DO NOTHING;

    SELECT jsonb_agg(jsonb_build_object('mu', to_jsonb(mu), 'sigma', to_jsonb(sigma)) ORDER BY ord)
      INTO team_a
      FROM unnest(m.team_a) WITH ORDINALITY AS t(p, ord)
      JOIN player_rating pr ON pr.player_id = t.p;
    SELECT jsonb_agg(jsonb_build_object('mu', to_jsonb(mu), 'sigma', to_jsonb(sigma)) ORDER BY ord)
      INTO team_b
      FROM unnest(m.team_b) WITH ORDINALITY AS t(p, ord)
      JOIN player_rating pr ON pr.player_id = t.p;

    result := openskill.rate(
      jsonb_build_array(team_a, team_b),
      CASE WHEN m.winner = 1 THEN ARRAY[1, 2] ELSE ARRAY[2, 1] END);

    FOR i IN 1..coalesce(array_length(m.team_a, 1), 0) LOOP
      pid := m.team_a[i];
      UPDATE player_rating SET
        mu = (result -> 0 -> (i - 1) ->> 'mu')::float8,
        sigma = (result -> 0 -> (i - 1) ->> 'sigma')::float8
      WHERE player_id = pid;
    END LOOP;
    FOR i IN 1..coalesce(array_length(m.team_b, 1), 0) LOOP
      pid := m.team_b[i];
      UPDATE player_rating SET
        mu = (result -> 1 -> (i - 1) ->> 'mu')::float8,
        sigma = (result -> 1 -> (i - 1) ->> 'sigma')::float8
      WHERE player_id = pid;
    END LOOP;
  END LOOP;
END
$$;

-- The README leaderboard query: one recursive query over the match table.
CREATE TEMP TABLE leaderboard AS
WITH RECURSIVE ordered_match AS (
  SELECT match.*, row_number() OVER (ORDER BY played_at, id) AS seq
  FROM match
),
step AS (
  SELECT 0::bigint AS seq, '{}'::jsonb AS ratings
  UNION ALL
  SELECT om.seq, s.ratings || upd.changed
  FROM step s
  JOIN ordered_match om ON om.seq = s.seq + 1
  CROSS JOIN LATERAL (
    SELECT openskill.rate(
      jsonb_build_array(
        (SELECT jsonb_agg(coalesce(s.ratings -> p::text, to_jsonb(openskill.rating())) ORDER BY ord)
         FROM unnest(om.team_a) WITH ORDINALITY AS a(p, ord)),
        (SELECT jsonb_agg(coalesce(s.ratings -> p::text, to_jsonb(openskill.rating())) ORDER BY ord)
         FROM unnest(om.team_b) WITH ORDINALITY AS b(p, ord))),
      CASE WHEN om.winner = 1 THEN ARRAY[1, 2] ELSE ARRAY[2, 1] END) AS res
  ) rated
  CROSS JOIN LATERAL (
    SELECT jsonb_object_agg(p::text, rated.res -> tm -> (ord - 1)::int) AS changed
    FROM (
      SELECT p, ord, 0 AS tm FROM unnest(om.team_a) WITH ORDINALITY AS a(p, ord)
      UNION ALL
      SELECT p, ord, 1 FROM unnest(om.team_b) WITH ORDINALITY AS b(p, ord)
    ) players
  ) upd
)
SELECT key::int AS player_id,
       (value ->> 'mu')::float8 AS mu,
       (value ->> 'sigma')::float8 AS sigma,
       openskill.ordinal((value ->> 'mu')::float8, (value ->> 'sigma')::float8) AS skill
FROM (SELECT ratings FROM step ORDER BY seq DESC LIMIT 1) AS final,
     jsonb_each(final.ratings)
ORDER BY skill DESC;

-- It must agree with the loop recipe above, bit for bit.
DO $$
DECLARE bad int;
BEGIN
  SELECT count(*) INTO bad
  FROM leaderboard l
  FULL JOIN player_rating pr ON pr.player_id = l.player_id
  WHERE pr.player_id IS NULL OR l.player_id IS NULL
     OR float8send(l.mu) <> float8send(pr.mu)
     OR float8send(l.sigma) <> float8send(pr.sigma);
  IF bad > 0 THEN
    RAISE EXCEPTION 'leaderboard query disagrees with the loop recipe';
  END IF;
  RAISE NOTICE 'leaderboard query: ok';
END
$$;

-- Player 1 won every match they played; they must top the ordinal leaderboard.
DO $$
DECLARE top int;
BEGIN
  SELECT player_id INTO top
  FROM player_rating
  ORDER BY openskill.ordinal(mu, sigma) DESC
  LIMIT 1;
  IF top <> 1 THEN
    RAISE EXCEPTION 'expected player 1 on top of leaderboard, got %', top;
  END IF;
  RAISE NOTICE 'batch recipe: ok';
END
$$;
