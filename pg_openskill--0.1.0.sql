-- pg_openskill 0.1.0
--
-- OpenSkill (Weng-Lin) skill ratings for Postgres. Plackett-Luce model with
-- default hyperparameters, ported line-by-line from openskill.js 5.0.1 to be
-- numerically byte-identical. Each block is commented with the corresponding
-- JS expression; do not "simplify" arithmetic — operation order is load-bearing
-- for bit-for-bit parity (float addition is not associative).
--
-- Defaults (constants.ts):
--   mu = 25, sigma = 25/3, beta = 25/6, betasq = beta*beta, kappa = 0.0001,
--   tau = 25/300, z = 3, alpha = 1, target = 0, limitSigma = false, balance = false

-- { mu, sigma }
CREATE TYPE @extschema@.rating AS (mu float8, sigma float8);

-- rating.ts: rating(init?) => { mu: 25, sigma: 25/3 } with overrides
CREATE FUNCTION @extschema@.rating(mu float8 DEFAULT NULL, sigma float8 DEFAULT NULL)
RETURNS @extschema@.rating
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$
  SELECT ROW(coalesce(mu, 25.0::float8), coalesce(sigma, 25.0::float8 / 3.0::float8))::@extschema@.rating
$$;

-- ordinal.ts: TARGET + ALPHA * (mu - Z * sigma), defaults target=0, alpha=1, z=3
CREATE FUNCTION @extschema@.ordinal(mu float8, sigma float8)
RETURNS float8
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $$
  SELECT 0.0::float8 + 1.0::float8 * (mu - 3.0::float8 * sigma)
$$;

CREATE FUNCTION @extschema@.ordinal(r @extschema@.rating)
RETURNS float8
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $$
  SELECT @extschema@.ordinal(r.mu, r.sigma)
$$;

-- Exact 2^k for float8 scaling (ldexp without libm). Each doubling/halving is
-- exact while the value stays in the normal range, which the callers guarantee.
CREATE FUNCTION @extschema@._pow2(k int)
RETURNS float8
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
  scale float8 := 1.0;
  i int;
BEGIN
  IF k > 0 THEN
    FOR i IN 1..k LOOP scale := scale * 2.0::float8; END LOOP;
  ELSIF k < 0 THEN
    FOR i IN 1..(-k) LOOP scale := scale * 0.5::float8; END LOOP;
  END IF;
  RETURN scale;
END
$$;

-- Portable exp(), ported from V8's Math.exp (src/base/ieee754.cc, fdlibm
-- e_exp.c lineage, including V8's exp(1)=E special case and its 0x3FF0A2B2
-- reduction threshold). Postgres's exp() delegates to the platform libm, which
-- differs from V8 in the last ulp for ~10% of inputs; this port makes exp
-- bit-identical to openskill.js on every platform.
--
-- Reference semantics: V8's ieee754 exp as specified in its source, i.e. with
-- no FP contraction. Node builds on x64 (including openskill.js's CI) produce
-- exactly this; some arm64 Node builds compile V8 with FMA contraction and
-- differ from their own spec source in the last ulp for ~0.1% of inputs.
CREATE FUNCTION @extschema@._exp(x float8)
RETURNS float8
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
  one float8 := 1.0;
  huge float8 := 1.0e+300;
  twom1000 float8 := 9.33263618503218878990e-302;
  o_threshold float8 := 7.09782712893383973096e+02;
  u_threshold float8 := -7.45133219101941108420e+02;
  ln2hi float8 := 6.93147180369123816490e-01;
  ln2lo float8 := 1.90821492927058770002e-10;
  invln2 float8 := 1.44269504088896338700e+00;
  p1 float8 := 1.66666666666666019037e-01;
  p2 float8 := -2.77777777770155933842e-03;
  p3 float8 := 6.61375632143793436117e-05;
  p4 float8 := -1.65339022054652515390e-06;
  p5 float8 := 4.13813679705723846039e-08;
  b bytea;
  hx bigint;
  lx bigint;
  xsb int;
  k int := 0;
  hi float8 := 0.0;
  lo float8 := 0.0;
  t float8;
  c float8;
  y float8;
BEGIN
  b := float8send(x);
  hx := (get_byte(b, 0)::bigint << 24) | (get_byte(b, 1)::bigint << 16)
      | (get_byte(b, 2)::bigint << 8) | get_byte(b, 3)::bigint;
  xsb := ((hx >> 31) & 1)::int;
  hx := hx & 2147483647; -- 0x7fffffff

  IF hx >= 1082535490 THEN -- 0x40862E42: |x| >= 709.78...
    IF hx >= 2146435072 THEN -- 0x7ff00000: inf or NaN
      lx := (get_byte(b, 4)::bigint << 24) | (get_byte(b, 5)::bigint << 16)
          | (get_byte(b, 6)::bigint << 8) | get_byte(b, 7)::bigint;
      IF ((hx & 1048575) | lx) <> 0 THEN
        RETURN x + x; -- NaN
      END IF;
      RETURN CASE WHEN xsb = 0 THEN x ELSE 0.0::float8 END; -- exp(±inf)
    END IF;
    -- fdlibm returns huge*huge / twom1000*twom1000 here; Postgres raises on
    -- float8 overflow/underflow instead of following IEEE, so return the IEEE
    -- results (Infinity, 0) directly
    IF x > o_threshold THEN RETURN 'infinity'::float8; END IF;
    IF x < u_threshold THEN RETURN 0.0::float8; END IF;
  END IF;

  -- argument reduction
  IF hx > 1071001154 THEN -- 0x3FD62E42: |x| > 0.5 ln2
    IF hx < 1072734898 THEN -- 0x3FF0A2B2 (V8's threshold, not msun's 0x3FF0A2E4)
      IF x = 1.0 THEN
        RETURN 2.718281828459045; -- V8 special-cases exp(1) to return E exactly
      END IF;
      IF xsb = 0 THEN hi := x - ln2hi; lo := ln2lo; k := 1;
      ELSE hi := x + ln2hi; lo := -ln2lo; k := -1;
      END IF;
    ELSE
      k := trunc(invln2 * x + CASE WHEN xsb = 0 THEN 0.5::float8 ELSE -0.5::float8 END)::int;
      t := k;
      hi := x - t * ln2hi;
      lo := t * ln2lo;
    END IF;
    x := hi - lo;
  ELSIF hx < 1043333120 THEN -- 0x3e300000: |x| < 2^-28
    RETURN one + x;
  ELSE
    k := 0;
  END IF;

  -- x now in primary range
  t := x * x;
  c := x - t * (p1 + t * (p2 + t * (p3 + t * (p4 + t * p5))));
  IF k = 0 THEN
    RETURN one - ((x * c) / (c - 2.0::float8) - x);
  END IF;
  y := one - ((lo - (x * c) / (2.0::float8 - c)) - hi);
  -- scale by 2^k: exact for the guaranteed-normal range (fdlibm sets the
  -- exponent field directly; multiplying by an exact power of two is identical)
  IF k >= -1021 THEN
    IF k > 1000 THEN
      -- 2^k alone can exceed float8 range (k up to 1024) even though y*2^k is
      -- finite (y < 1 there, guarded by o_threshold); scale in two exact steps
      RETURN y * @extschema@._pow2(1000) * @extschema@._pow2(k - 1000);
    END IF;
    RETURN y * @extschema@._pow2(k);
  END IF;
  RETURN y * @extschema@._pow2(k + 1000) * twom1000;
END
$$;

-- sort-unwind: unwind(rank, src) sorts src by rank (stable) and returns the
-- permutation. Here: derank[j] = original index of the team at sorted slot j.
-- Stability (ties keep original order) matches V8's stable Array#sort.
CREATE FUNCTION @extschema@._unwind(rank int[])
RETURNS int[]
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE
AS $$
  SELECT array_agg(i ORDER BY rank[i], i)
  FROM generate_subscripts(rank, 1) AS i
$$;

-- util.ts rankings(): dense 0-based tie ranks over an already-sorted rank array.
--   s = 0; for j: if (j > 0 && ts[j-1] < ts[j]) s = j; out[j] = s
CREATE FUNCTION @extschema@._rankings(rank int[])
RETURNS int[]
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
  n int := coalesce(array_length(rank, 1), 0);
  s int := 0;
  out int[] := '{}';
  j int;
BEGIN
  FOR j IN 1..n LOOP
    IF j > 1 AND rank[j - 1] < rank[j] THEN
      s := j - 1; -- 0-based
    END IF;
    out := out || s;
  END LOOP;
  RETURN out;
END
$$;

-- Core model on flat arrays (teams may be ragged, so players are flattened):
--   p_mu/p_sigma: player values in team order; t_off[i]/t_len[i]: team i's
--   slice (1-based offset into the flat arrays); rank: per-team rank.
-- Implements rate.ts (tau step, unwind, re-unwind) + models/plackett-luce.ts.
-- Returns flat arrays of updated {mu, sigma} in the original player order.
CREATE FUNCTION @extschema@._rate_flat(
  p_mu float8[],
  p_sigma float8[],
  t_off int[],
  t_len int[],
  in_rank int[],
  OUT out_mu float8[],
  OUT out_sigma float8[]
)
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE
AS $$
DECLARE
  n int := coalesce(array_length(t_off, 1), 0);
  -- constants.ts (defaults)
  beta float8 := 25.0::float8 / 6.0::float8;
  betasq float8 := (25.0::float8 / 6.0::float8) * (25.0::float8 / 6.0::float8); -- beta ** 2
  kappa float8 := 0.0001::float8;
  tau float8 := 25.0::float8 / 300.0::float8;
  tau_squared float8;
  -- rate.ts working state
  proc_sigma float8[]; -- sigma after tau step, original player order
  rank int[];
  derank int[];       -- unwind permutation: sorted slot -> original team index
  sorted_rank int[];
  dense int[];        -- rankings() of sorted_rank, 0-based
  -- teamRating (per sorted team)
  team_mu float8[] := '{}';
  team_sigsq float8[] := '{}';
  mu_sum float8;
  sigsq float8;
  -- model
  c float8;
  sumq float8[] := '{}';
  a int[] := '{}';
  acc float8;
  cnt int;
  i int; j int; q int; k int;
  oi int; -- original team index for sorted slot
  i_mu_over_ce float8;
  quotient float8;
  omega_sum float8;
  delta_sum float8;
  i_gamma float8;
  i_omega float8;
  i_delta float8;
  pmu float8;
  psigma float8;
BEGIN
  IF n = 0 THEN
    out_mu := '{}'; out_sigma := '{}';
    RETURN;
  END IF;

  -- rate.ts: sigma := sqrt(sigma * sigma + tauSquared) for every player
  tau_squared := tau * tau;
  proc_sigma := p_sigma;
  FOR k IN 1..coalesce(array_length(p_sigma, 1), 0) LOOP
    proc_sigma[k] := sqrt(p_sigma[k] * p_sigma[k] + tau_squared);
  END LOOP;

  -- rate.ts: rank = options.rank ?? range(1, teams.length + 1)
  rank := in_rank;
  IF rank IS NULL OR array_length(rank, 1) IS NULL THEN
    rank := ARRAY(SELECT g FROM generate_series(1, n) g);
  END IF;
  IF array_length(rank, 1) <> n THEN
    RAISE EXCEPTION 'rank length % does not match team count %', array_length(rank, 1), n;
  END IF;

  -- rate.ts: [orderedTeams, tenet] = unwind(rank, processedTeams)
  derank := @extschema@._unwind(rank);
  sorted_rank := ARRAY(SELECT rank[derank[g]] FROM generate_series(1, n) g); -- sortBy(identity, rank)

  -- util.ts rankings() over the sorted rank
  dense := @extschema@._rankings(sorted_rank);

  -- util.ts teamRating (BALANCE=false): fused Σmu / Σsigma² per team, player order
  FOR i IN 1..n LOOP
    oi := derank[i];
    mu_sum := 0.0::float8;
    sigsq := 0.0::float8;
    FOR k IN t_off[oi]..(t_off[oi] + t_len[oi] - 1) LOOP
      mu_sum := mu_sum + p_mu[k];               -- a.mu += mu
      sigsq := sigsq + proc_sigma[k] * proc_sigma[k]; -- a.sigSq += sigma * sigma
    END LOOP;
    team_mu := team_mu || mu_sum;
    team_sigsq := team_sigsq || sigsq;
  END LOOP;

  -- util.ts utilC: sqrt( Σ_q (σ²_q + β²) ), team order
  acc := 0.0::float8;
  FOR i IN 1..n LOOP
    acc := acc + (team_sigsq[i] + betasq);
  END LOOP;
  c := sqrt(acc);

  -- util.ts utilSumQ: sumQ[q] = Σ exp(iMu / c) over teams i with iRank >= qRank,
  -- accumulated in team order (JS filter/map/reduce preserves order)
  FOR q IN 1..n LOOP
    acc := 0.0::float8;
    FOR i IN 1..n LOOP
      IF dense[i] >= dense[q] THEN
        acc := acc + @extschema@._exp(team_mu[i] / c);
      END IF;
    END LOOP;
    sumq := sumq || acc;
  END LOOP;

  -- util.ts utilA: a[i] = |{ q : qRank = iRank }|
  FOR i IN 1..n LOOP
    cnt := 0;
    FOR q IN 1..n LOOP
      IF dense[i] = dense[q] THEN
        cnt := cnt + 1;
      END IF;
    END LOOP;
    a := a || cnt;
  END LOOP;

  out_mu := p_mu;       -- sized copies; every slot overwritten below
  out_sigma := p_sigma;

  -- models/plackett-luce.ts: per sorted team i
  FOR i IN 1..n LOOP
    i_mu_over_ce := @extschema@._exp(team_mu[i] / c); -- Math.exp(iMu / c)
    omega_sum := 0.0::float8;
    delta_sum := 0.0::float8;
    FOR q IN 1..n LOOP
      IF dense[q] > dense[i] THEN
        CONTINUE; -- if (qRank > iRank) return acc
      END IF;
      quotient := i_mu_over_ce / sumq[q];
      IF i = q THEN
        omega_sum := omega_sum + (1.0::float8 - quotient) / a[q]::float8;
      ELSE
        omega_sum := omega_sum + (-quotient) / a[q]::float8;
      END IF;
      delta_sum := delta_sum + (quotient * (1.0::float8 - quotient)) / a[q]::float8;
    END LOOP;

    i_gamma := sqrt(team_sigsq[i]) / c;                          -- defaultGamma
    i_omega := omega_sum * (team_sigsq[i] / c);                  -- omegaSum * (iSigmaSq / c)
    i_delta := delta_sum * (team_sigsq[i] / (c * c)) * i_gamma;  -- deltaSum * (iSigmaSq / c**2) * iGamma

    -- per player: mu + (sigma**2 / iSigmaSq) * iOmega,
    --             sigma * sqrt(max(1 - (sigma**2 / iSigmaSq) * iDelta, KAPPA))
    -- (fdlibm pow(x, 2) = x*x, so ** 2 is written as multiplication)
    oi := derank[i];
    FOR k IN t_off[oi]..(t_off[oi] + t_len[oi] - 1) LOOP
      pmu := p_mu[k];
      psigma := proc_sigma[k];
      -- re-unwind is implicit: we write results back to the original slot k
      out_mu[k] := pmu + (psigma * psigma / team_sigsq[i]) * i_omega;
      out_sigma[k] := psigma * sqrt(greatest(1.0::float8 - (psigma * psigma / team_sigsq[i]) * i_delta, kappa));
    END LOOP;
  END LOOP;

  -- rate.ts margin path: skipped (no score/margin in v0.1)
  -- rate.ts limitSigma path: skipped (LIMIT_SIGMA=false by default)
END
$$;

-- rate.ts entry point. teams: [[{"mu":..,"sigma":..},..],..]; rank: lower is
-- better, ties allowed; NULL rank means finish order = array order.
CREATE FUNCTION @extschema@.rate(teams jsonb, rank int[] DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
AS $$
DECLARE
  n int;
  p_mu float8[] := '{}';
  p_sigma float8[] := '{}';
  t_off int[] := '{}';
  t_len int[] := '{}';
  team jsonb;
  player jsonb;
  sz int;
  off int := 1;
  r record;
  out_teams jsonb := '[]'::jsonb;
  out_team jsonb;
  i int; k int;
BEGIN
  IF teams IS NULL OR jsonb_typeof(teams) <> 'array' THEN
    RAISE EXCEPTION 'teams must be a jsonb array of arrays of {mu, sigma}';
  END IF;
  n := jsonb_array_length(teams);

  FOR i IN 0..(n - 1) LOOP
    team := teams -> i;
    IF jsonb_typeof(team) <> 'array' OR jsonb_array_length(team) = 0 THEN
      RAISE EXCEPTION 'team % must be a non-empty jsonb array of {mu, sigma}', i;
    END IF;
    sz := jsonb_array_length(team);
    t_off := t_off || off;
    t_len := t_len || sz;
    FOR k IN 0..(sz - 1) LOOP
      player := team -> k;
      IF player ->> 'mu' IS NULL OR player ->> 'sigma' IS NULL THEN
        RAISE EXCEPTION 'player %.% must have numeric mu and sigma', i, k;
      END IF;
      p_mu := p_mu || (player ->> 'mu')::float8;
      p_sigma := p_sigma || (player ->> 'sigma')::float8;
    END LOOP;
    off := off + sz;
  END LOOP;

  SELECT * INTO r FROM @extschema@._rate_flat(p_mu, p_sigma, t_off, t_len, rank);

  FOR i IN 1..n LOOP
    out_team := '[]'::jsonb;
    FOR k IN t_off[i]..(t_off[i] + t_len[i] - 1) LOOP
      out_team := out_team || jsonb_build_object('mu', to_jsonb(r.out_mu[k]), 'sigma', to_jsonb(r.out_sigma[k]));
    END LOOP;
    out_teams := out_teams || jsonb_build_array(out_team);
  END LOOP;
  RETURN out_teams;
END
$$;

-- convenience for 1-player-per-team games (1v1 / free-for-all)
CREATE FUNCTION @extschema@.rate_1v1(players @extschema@.rating[], rank int[] DEFAULT NULL)
RETURNS @extschema@.rating[]
LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE
AS $$
DECLARE
  n int := coalesce(array_length(players, 1), 0);
  r record;
  o int[];
  i int;
  outp @extschema@.rating[] := '{}';
BEGIN
  IF n = 0 THEN
    RETURN outp;
  END IF;
  o := ARRAY(SELECT g FROM generate_series(1, n) g);
  SELECT * INTO r FROM @extschema@._rate_flat(
    ARRAY(SELECT (players[g]).mu FROM generate_series(1, n) g),
    ARRAY(SELECT (players[g]).sigma FROM generate_series(1, n) g),
    o,
    array_fill(1, ARRAY[n]),
    rank
  );
  FOR i IN 1..n LOOP
    outp := outp || ROW(r.out_mu[i], r.out_sigma[i])::@extschema@.rating;
  END LOOP;
  RETURN outp;
END
$$;
