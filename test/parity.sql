-- Bit-for-bit parity against openskill.js fixtures (test/fixtures.json,
-- read here via \set so the file never hits the OS argv limit).
-- Any mismatch raises. Run from the repo root.
\set QUIET on
\set fixtures `cat test/fixtures.json`

CREATE TEMP TABLE fx AS
SELECT jsonb_array_elements((:'fixtures')::jsonb -> 'fixtures') AS f;

DO $$
DECLARE
  fx record;
  actual jsonb;
  exp_r jsonb;
  act_r jsonb;
  act_mu float8;
  act_sigma float8;
  i int; k int;
  n_cases int := 0;
  n_floats int := 0;
BEGIN
  FOR fx IN SELECT f FROM fx WHERE f ? 'teams' LOOP
    actual := openskill.rate(
      fx.f -> 'teams',
      CASE WHEN jsonb_typeof(fx.f -> 'rank') = 'array'
           THEN ARRAY(SELECT jsonb_array_elements_text(fx.f -> 'rank'))::int[]
           ELSE NULL END
    );
    FOR i IN 0..(jsonb_array_length(fx.f -> 'expected') - 1) LOOP
      FOR k IN 0..(jsonb_array_length(fx.f -> 'expected' -> i) - 1) LOOP
        exp_r := fx.f -> 'expected' -> i -> k;
        act_r := actual -> i -> k;
        act_mu := (act_r ->> 'mu')::float8;
        act_sigma := (act_r ->> 'sigma')::float8;
        IF encode(float8send(act_mu), 'hex') <> (exp_r ->> 'mu_hex') THEN
          RAISE EXCEPTION 'fixture "%" team % player % mu mismatch: got % (%), want % (%)',
            fx.f ->> 'name', i, k, act_mu, encode(float8send(act_mu), 'hex'),
            exp_r ->> 'mu', exp_r ->> 'mu_hex';
        END IF;
        IF encode(float8send(act_sigma), 'hex') <> (exp_r ->> 'sigma_hex') THEN
          RAISE EXCEPTION 'fixture "%" team % player % sigma mismatch: got % (%), want % (%)',
            fx.f ->> 'name', i, k, act_sigma, encode(float8send(act_sigma), 'hex'),
            exp_r ->> 'sigma', exp_r ->> 'sigma_hex';
        END IF;
        -- ordinal() of the updated rating, also bit-exact
        IF encode(float8send(openskill.ordinal(act_mu, act_sigma)), 'hex') <> (exp_r ->> 'ordinal_hex') THEN
          RAISE EXCEPTION 'fixture "%" team % player % ordinal mismatch', fx.f ->> 'name', i, k;
        END IF;
        n_floats := n_floats + 3;
      END LOOP;
    END LOOP;
    n_cases := n_cases + 1;
  END LOOP;
  RAISE NOTICE 'parity: % rate() fixtures, % floats bit-identical', n_cases, n_floats;
END
$$;

-- exp corpus: _exp must match V8 Math.exp bit-for-bit on every fdlibm branch.
-- Inputs arrive as hex bit patterns so non-round-trippable edge values survive.
CREATE FUNCTION pg_temp.float8_from_hex(h text) RETURNS float8
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
DECLARE
  bits bigint := ('x' || h)::bit(64)::bigint;
  sign int := ((bits >> 63) & 1)::int;
  expf int := ((bits >> 52) & 2047)::int;
  frac bigint := bits & 4503599627370495; -- 2^52 - 1
  val float8;
BEGIN
  -- finite normal doubles only (the corpus has no NaN/inf/subnormal inputs);
  -- mantissa is exact in float8, and scaling by 2^e is exact via _pow2
  IF expf = 0 THEN
    IF frac = 0 THEN RETURN 0.0::float8; END IF; -- ±0
    RAISE EXCEPTION 'subnormal input not supported: %', h;
  END IF;
  val := (frac + 4503599627370496)::float8 * openskill._pow2(expf - 1075);
  RETURN CASE WHEN sign = 1 THEN -val ELSE val END;
END
$$;

DO $$
DECLARE
  pair jsonb;
  x float8;
  n int := 0;
BEGIN
  FOR pair IN
    SELECT jsonb_array_elements(f -> 'exp') FROM fx WHERE f ? 'exp'
  LOOP
    x := pg_temp.float8_from_hex(pair ->> 'x_hex');
    IF encode(float8send(openskill._exp(x)), 'hex') <> (pair ->> 'y_hex') THEN
      RAISE EXCEPTION '_exp(%) mismatch: got %, want %',
        x, encode(float8send(openskill._exp(x)), 'hex'), pair ->> 'y_hex';
    END IF;
    n := n + 1;
  END LOOP;
  RAISE NOTICE 'parity: _exp corpus, % values bit-identical', n;
END
$$;

-- Sequential tournament fixture: replay the chain, compare final ratings.
DO $$
DECLARE
  fx jsonb;
  m jsonb;
  players jsonb := '[]'::jsonb;
  idx int[];
  result jsonb;
  exp_r jsonb;
  act_mu float8;
  act_sigma float8;
  i int;
BEGIN
  SELECT f INTO fx FROM fx WHERE f ? 'tournament';
  IF fx IS NULL THEN
    RAISE EXCEPTION 'tournament fixture missing';
  END IF;

  FOR i IN 1..8 LOOP
    players := players || jsonb_build_object(
      'mu', to_jsonb(25.0::float8),
      'sigma', to_jsonb(25.0::float8 / 3.0::float8));
  END LOOP;

  FOR m IN SELECT jsonb_array_elements(fx -> 'tournament') LOOP
    idx := ARRAY(SELECT jsonb_array_elements_text(m -> 'teams'))::int[]; -- 0-based player ids
    result := openskill.rate(
      jsonb_build_array(
        jsonb_build_array(players -> idx[1], players -> idx[2]),
        jsonb_build_array(players -> idx[3], players -> idx[4])),
      ARRAY(SELECT jsonb_array_elements_text(m -> 'rank'))::int[]);
    players := jsonb_set(players, ARRAY[idx[1]::text], result -> 0 -> 0);
    players := jsonb_set(players, ARRAY[idx[2]::text], result -> 0 -> 1);
    players := jsonb_set(players, ARRAY[idx[3]::text], result -> 1 -> 0);
    players := jsonb_set(players, ARRAY[idx[4]::text], result -> 1 -> 1);
  END LOOP;

  FOR i IN 0..7 LOOP
    exp_r := fx -> 'expected_players' -> i;
    act_mu := (players -> i ->> 'mu')::float8;
    act_sigma := (players -> i ->> 'sigma')::float8;
    IF encode(float8send(act_mu), 'hex') <> (exp_r ->> 'mu_hex')
       OR encode(float8send(act_sigma), 'hex') <> (exp_r ->> 'sigma_hex') THEN
      RAISE EXCEPTION 'tournament player % mismatch: got (%, %), want (%, %)',
        i, act_mu, act_sigma, exp_r ->> 'mu', exp_r ->> 'sigma';
    END IF;
  END LOOP;
  RAISE NOTICE 'parity: 16-match tournament chain bit-identical for 8 players';
END
$$;
