# pg_openskill

[OpenSkill](https://github.com/philihp/openskill.js) (Weng-Lin Bayesian approximation) skill ratings as PostgreSQL functions — a [pg_tle](https://github.com/aws/pg_tle) trusted language extension published on [database.dev](https://database.dev).

Ratings are **byte-identical** to [openskill.js](https://github.com/philihp/openskill.js) 5.0.1 (which is itself bit-for-bit parity-tested against openskill.py 6.x): every `float8` this extension produces has the same IEEE-754 bit pattern the JS library produces. The test suite asserts this over ~4,300 floats of rating fixtures and a 2,500-value `exp` corpus, via `float8send()` bit comparison. This includes a plpgsql port of V8's `Math.exp` (fdlibm), since platform libm `exp()` differs from V8 in the last ulp for ~10% of inputs.

Version 0.1.0 implements the **Plackett-Luce** model with default hyperparameters (`mu = 25`, `sigma = 25/3`, `beta = 25/6`, `tau = 25/300`, `kappa = 0.0001`). Tunable options and the other models are planned; the internals mirror openskill.js's constants builder so they can be added without breaking the API.

## Install

```sql
select dbdev.install('philihp@pg_openskill');
create extension "philihp@pg_openskill" version '0.1.0';
```

(Requires [dbdev](https://database.dev/installer) / pg_tle. Objects are created in the `openskill` schema.)

## Usage

```sql
-- a fresh rating: (25, 8.333...)
select openskill.rating();

-- rate a match: teams in finish order, or pass rank (lower = better, ties allowed)
select openskill.rate('[
  [{"mu": 25, "sigma": 8.333333333333334}],
  [{"mu": 25, "sigma": 8.333333333333334}]
]'::jsonb);
-- → [[{"mu": 27.63..., "sigma": 8.06...}], [{"mu": 22.36..., "sigma": 8.06...}]]

-- teams may be ragged (2v1, 4v4v2, ...); rank overrides array order
select openskill.rate(
  '[[{"mu":24.1,"sigma":6.2},{"mu":26.9,"sigma":5.1}], [{"mu":33.3,"sigma":4.4}]]'::jsonb,
  array[2, 1]  -- the solo player won
);

-- 1 player per team? use the composite-type convenience wrapper
select openskill.rate_1v1(array[openskill.rating(), openskill.rating()], array[2, 1]);

-- sort players by a conservative skill estimate (mu - 3*sigma)
select openskill.ordinal(24.0, 6.0);          -- → 6.0
select openskill.ordinal(openskill.rating()); -- → 0.0
```

## Rating a table of matches

Walk matches chronologically, upsert ratings, then sort by `ordinal()`:

```sql
-- given: match(id, played_at, team_a int[], team_b int[], winner int)
--        player_rating(player_id int primary key, mu float8, sigma float8)
do $$
declare
  m record;
  team_a jsonb;
  team_b jsonb;
  result jsonb;
  i int;
begin
  for m in select * from match order by played_at, id loop
    -- seed unseen players with the default rating
    insert into player_rating (player_id, mu, sigma)
    select p, (openskill.rating()).mu, (openskill.rating()).sigma
    from unnest(m.team_a || m.team_b) as p
    on conflict (player_id) do nothing;

    select jsonb_agg(jsonb_build_object('mu', to_jsonb(mu), 'sigma', to_jsonb(sigma)) order by ord)
      into team_a
      from unnest(m.team_a) with ordinality as t(p, ord)
      join player_rating pr on pr.player_id = t.p;
    select jsonb_agg(jsonb_build_object('mu', to_jsonb(mu), 'sigma', to_jsonb(sigma)) order by ord)
      into team_b
      from unnest(m.team_b) with ordinality as t(p, ord)
      join player_rating pr on pr.player_id = t.p;

    result := openskill.rate(
      jsonb_build_array(team_a, team_b),
      case when m.winner = 1 then array[1, 2] else array[2, 1] end);

    for i in 1..coalesce(array_length(m.team_a, 1), 0) loop
      update player_rating set
        mu = (result -> 0 -> (i - 1) ->> 'mu')::float8,
        sigma = (result -> 0 -> (i - 1) ->> 'sigma')::float8
      where player_id = m.team_a[i];
    end loop;
    for i in 1..coalesce(array_length(m.team_b, 1), 0) loop
      update player_rating set
        mu = (result -> 1 -> (i - 1) ->> 'mu')::float8,
        sigma = (result -> 1 -> (i - 1) ->> 'sigma')::float8
      where player_id = m.team_b[i];
    end loop;
  end loop;
end $$;

-- leaderboard
select player_id, openskill.ordinal(mu, sigma) as skill
from player_rating
order by skill desc;
```

This exact recipe runs in CI ([test/api.sql](test/api.sql)).

## API

| function | returns | notes |
|---|---|---|
| `openskill.rating(mu float8 = null, sigma float8 = null)` | `openskill.rating` | defaults `(25, 25/3)` |
| `openskill.ordinal(mu float8, sigma float8)` / `ordinal(rating)` | `float8` | `mu - 3*sigma` |
| `openskill.rate(teams jsonb, rank int[] = null)` | `jsonb` | teams as `[[{mu, sigma}, ...], ...]`; `rank` lower = better, ties allowed; null = finish order |
| `openskill.rate_1v1(players openskill.rating[], rank int[] = null)` | `openskill.rating[]` | one player per team |

All functions are `IMMUTABLE PARALLEL SAFE`.

## A note on "byte-identical"

The reference semantics is V8's `Math.exp` as written in its source (fdlibm), which is what x64 Node builds — including openskill.js's CI — execute. Some arm64 Node builds compile V8 with FMA contraction and drift from their own source by 1 ulp on ~0.1% of `exp` inputs; pg_openskill deliberately matches the uncontracted x64 behavior on every platform. Everything else in the pipeline (`+ - * /`, `sqrt`) is IEEE-exact given identical operation order, which the port preserves statement-for-statement.

## Development

```bash
npm install          # dev deps (openskill.js, for fixture generation)
npm run fixtures     # regenerate test/fixtures.json from openskill.js
npm test             # throwaway Postgres cluster + bitwise parity + API tests
```

## License

[MIT](LICENSE)
