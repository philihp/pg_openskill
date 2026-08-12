# pg_openskill — Implementation Plan

A pg_tle (Trusted Language Extension) package for **database.dev**, implementing the
OpenSkill rating system as PostgreSQL functions, **numerically byte-identical** to
[openskill.js](https://github.com/philihp/openskill.js) v5.0.1 (which is itself
bit-for-bit parity-tested against openskill.py 6.2.0 — see
`src/__tests__/parity-plackett-luce.test.ts`).

Scope for v0.1.0: **Plackett-Luce only, all defaults**. The code is structured so
constants become tunable later without breaking the API.

Reference source (local checkout): `/Users/philihp/work/openskill.js/src/`
— specifically `constants.ts`, `rating.ts`, `ordinal.ts`, `util.ts`, `rate.ts`,
`models/plackett-luce.ts`, and `sort-unwind` (trivial: stable sort by rank key,
returning the permutation to undo it).

---

## 1. What "byte-identical" requires

Postgres `float8` is the same IEEE-754 binary64 as a JS `number`. `+ - * /` and
`sqrt` are correctly rounded by IEEE, so those match automatically **if and only
if we perform the operations in the same order** as the JS source. The risks:

1. **Summation order.** FP addition is not associative. Every reduce/sum in the
   JS source must be replicated in the same iteration order:
   - `teamRating`: per-team fused accumulation — `a.mu += mu; a.sigSq += sigma*sigma`
     in player order (note: `sigma*sigma`, not `pow`).
   - `utilC`: `Σ (sigSq_q + BETASQ)` in team order, then `sqrt`.
   - `utilSumQ[q]`: `Σ exp(iMu/c)` over teams with `iRank >= qRank`, **in original
     team-array order** (the JS `.filter().map().reduce` preserves array order).
   - Plackett-Luce omega/delta reduce: accumulate over `q = 0..n-1` in order,
     skipping `qRank > iRank`.
   Implementation rule: use **plpgsql `FOR` loops with explicit accumulators**,
   never `sum()` aggregates or `unnest`-based aggregation (aggregate order is
   not guaranteed, and parallel plans could reorder).
2. **`exp`.** V8 uses its own fdlibm-derived `Math.exp`; glibc/macOS `exp` may
   differ in the last ulp for some inputs. This is the one genuine parity risk.
   Mitigation: the parity suite (§6) compares exact bit patterns via
   `float8send`; if any fixture mismatches, ship a portable `exp` in plpgsql/SQL
   replicating fdlibm's algorithm (constant + rational approximation — doable,
   ~40 lines, deterministic). **Decide empirically: test first, only port
   fdlibm if needed.** Same consideration applies to nothing else — the PL
   default path uses only `exp`, `sqrt`, `min`, `max`, `+ - * /` and `**2`
   (write `x*x` / `power()`-free).
3. **Exact expression shapes.** e.g. `sigma * Math.sqrt(Math.max(1 - (sigma**2 / iSigmaSq) * iDelta, KAPPA))`,
   `iDelta = deltaSum * (iSigmaSq / c**2) * iGamma` — keep parenthesization
   identical (`c**2` = `c*c`; `(iSigmaSq / (c*c))` grouped the same way).
4. **Default TAU is not zero.** `rate()` always maps input sigmas through
   `sqrt(sigma² + (25/300)²)` before rating. Compute `25.0/300` in float8 the
   same way (`25.0/300.0` literal division, not a rounded decimal constant).
   Likewise `SIGMA = 25.0/3`, `BETA = 25.0/6`, `BETASQ = BETA*BETA` (as
   `beta ** 2` — same as `beta*beta`), `TWOBETASQ = 2*BETASQ`, `KAPPA = 0.0001`.

## 2. Public API (schema `openskill` via `@extschema@`)

Ragged teams (2v1 etc.) rule out `rating[][]` (Postgres arrays are rectangular),
so the core API is **jsonb-shaped**, mirroring the JS call shape 1:1, plus a
composite type for ergonomic scalar use:

```sql
-- composite type, mirrors { mu, sigma }
CREATE TYPE @extschema@.rating AS (mu float8, sigma float8);

-- rating() — defaults mu=25, sigma=25/3
CREATE FUNCTION @extschema@.rating(mu float8 DEFAULT NULL, sigma float8 DEFAULT NULL)
  RETURNS @extschema@.rating;  -- NULL → default, matching JS optional args

-- ordinal() — TARGET + ALPHA * (mu - Z*sigma) with defaults z=3, alpha=1, target=0
CREATE FUNCTION @extschema@.ordinal(r @extschema@.rating) RETURNS float8;
CREATE FUNCTION @extschema@.ordinal(mu float8, sigma float8) RETURNS float8;

-- rate() — core entry point. teams jsonb: [[{"mu":..,"sigma":..},..],..]
-- rank: lower = better, ties allowed; NULL → [1..n] (finish order = array order)
CREATE FUNCTION @extschema@.rate(teams jsonb, rank int[] DEFAULT NULL)
  RETURNS jsonb;

-- convenience for the common 1-player-per-team (FFA / 1v1) case:
CREATE FUNCTION @extschema@.rate_1v1(players @extschema@.rating[], rank int[] DEFAULT NULL)
  RETURNS @extschema@.rating[];
```

Internal (still in the extension, prefixed `_`, not documented as stable):
`_constants()` (returns a composite of the §1.4 defaults — the future hook for
tunable options: v0.2 adds `rate(teams, rank, options jsonb)` overload that
merges user options over defaults, exactly like `constants.ts`'s builder),
`_rankings(rank int[])`, `_unwind(rank int[])` (returns the derank permutation
— stable sort: order by rank, then original index, matching JS stable sort),
`_plackett_luce(...)`.

All functions: `LANGUAGE plpgsql` (or `sql` where trivial), `IMMUTABLE`,
`PARALLEL SAFE`, `STRICT` where appropriate (`rate` is not STRICT — rank may be
NULL).

**Numbers in/out of jsonb:** jsonb stores numerics as `numeric`, which would
destroy bit-identity if we round-tripped doubles through decimal text. Rule:
extract with `(elem->>'mu')::float8` (shortest-round-trip decimal from JS
serialization survives, but our own outputs must be built with
`to_jsonb(float8_value)` — Postgres emits shortest-round-trip for float8 → OK)…
**Verify this in the parity suite**: assert
`((to_jsonb(x))::text)::float8 = x` bitwise for all fixture outputs. If jsonb
numeric round-trip is lossy on any fixture (it shouldn't be — PG ≥ 12 uses
Ryu shortest representation for float8 output, and `::float8` parsing is
correctly rounded), fall back to returning `SETOF` composite rows instead of
jsonb for the primary API.

### 2.1 The batch use-case (the actual point)

README + tests must include the "walk a matches table, produce ratings" recipe:

```sql
-- matches(id, played_at, team_a int[], team_b int[], winner int)  -- player ids
DO $$
DECLARE m record; result jsonb;
BEGIN
  FOR m IN SELECT * FROM matches ORDER BY played_at, id LOOP
    result := openskill.rate( <teams built from current ratings, default rating() for unseen players>,
                              <rank from m.winner> );
    -- upsert result back into ratings(player_id, mu, sigma)
  END LOOP;
END $$;

-- leaderboard
SELECT player_id, openskill.ordinal(mu, sigma) AS skill
FROM ratings ORDER BY skill DESC;
```

Consider shipping this as a documented helper
`openskill.rate_and_apply(...)`? **No — keep v0.1 minimal**; ship the recipe in
README only. Table shapes vary too much to abstract well.

## 3. Algorithm port map (file → SQL)

| JS source | SQL target | Notes |
|---|---|---|
| `constants.ts` builder | `_constants()` composite / inlined CTE | defaults only in v0.1; keep the builder shape for v0.2 options |
| `rating.ts` | `rating(mu, sigma)` | trivial |
| `ordinal.ts` | `ordinal(...)` | `0 + 1*(mu - 3*sigma)` — keep the full formula with constants for later tuning |
| `sort-unwind` | `_unwind(rank)` | `array_agg(i ORDER BY rank[i], i)` gives the derank permutation; second unwind by tenet restores order |
| `util.ts` `rankings` | `_rankings(rank)` | the `s = j` dense-tie pass; simple loop |
| `util.ts` `teamRating` | inline in `_plackett_luce` | BALANCE=false path only (default); fused loop, player order |
| `util.ts` `utilC`, `utilSumQ`, `utilA` | inline loops | ordering rules from §1.1 |
| `util.ts` `defaultGamma` | inline | `sqrt(iSigmaSq)/c` |
| `rate.ts` | `rate(teams, rank)` | tau pre-step (default TAU=25/300!), default rank `[1..n]`, unwind → model with sorted rank → re-unwind. Skip in v0.1: `score`/`margin`/`weight` paths, `limitSigma` (false by default), model selection. Structure the function so these bolt on later. |
| `models/plackett-luce.ts` | `_plackett_luce(teams, rank)` | the ω/Δ accumulation loop, exact expression shapes per §1.3 |

Order-of-operations discipline: for each function, port line-by-line with the JS
source open; comment each SQL block with the corresponding JS expression.

## 4. Package layout (dbdev / pg_tle)

```
pg_openskill/
├── pg_openskill.control        # default_version='0.1.0', comment, relocatable=false
├── pg_openskill--0.1.0.sql     # the whole extension (concatenated build artifact OR single hand-written file)
├── README.md                   # install (dbdev add), usage, batch recipe, parity statement
├── LICENSE                     # MIT, same as openskill.js
├── test/
│   ├── parity.sql              # fixture-driven bitwise parity assertions (§6)
│   ├── fixtures.json           # generated from openskill.js (checked in)
│   └── api.sql                 # defaults, NULL handling, ties, ragged teams, errors
├── scripts/
│   ├── generate-fixtures.mjs   # runs openskill.js, emits fixtures.json w/ hex bit patterns
│   └── test.sh                 # spins up Postgres+pg_tle, installs, runs tests
├── .github/workflows/ci.yml
└── package.json                # devDeps only: openskill@5.0.1 (fixture generation)
```

Control file:
```
default_version = '0.1.0'
comment = 'OpenSkill (Plackett-Luce) skill ratings, byte-identical to openskill.js'
relocatable = false
```
`relocatable=false` + `@extschema@` because functions reference the composite
type and each other. (pg_tle installs objects via `pgtle.install_extension`;
schema fixed at `openskill` — set `schema = 'openskill'` in the control file if
pg_tle honors it, else document `CREATE EXTENSION pg_openskill` placement; verify
against current pg_tle behavior during implementation.)

Future versions ship `pg_openskill--0.1.0--0.2.0.sql` upgrade scripts via
`pgtle.install_update_path`.

## 5. Local dev & test environment

- `supabase init && supabase start` in the repo (Supabase local ships pg_tle),
  or plain Docker `postgres:15` + pg_tle build if we want CI without the
  Supabase stack. **Recommendation: Supabase CLI locally (already installed),
  and in CI use the `supabase/postgres` Docker image** so pg_tle is preinstalled.
- Install under test exactly the way dbdev does:
  `SELECT pgtle.install_extension('pg_openskill', '0.1.0', comment, <sql>);
   CREATE EXTENSION pg_openskill;`
  via `scripts/test.sh` (reads the `--0.1.0.sql` file, feeds it through psql).
- Tests are plain SQL with `DO` blocks that `RAISE EXCEPTION` on mismatch (no
  pgTAP dependency — keeps the harness trivial; add pgTAP later if test count
  grows).

## 6. Parity test strategy (the heart of "byte-identical")

1. `scripts/generate-fixtures.mjs`:
   - imports `openskill` 5.0.1 from npm (pinned exact),
   - runs a fixture set: **port every scenario from
     `openskill.js/src/__tests__/parity-plackett-luce.test.ts` and
     `models/__tests__/plackett-luce*.test.ts`**, plus generated cases:
     1v1, 2v2, ragged 2v1, 4-team FFA, 5-team with ties (`rank [1,2,2,4,4]`),
     explicit out-of-order ranks (exercises unwind), non-default mu/sigma
     inputs, a 16-match sequential tournament (chained ratings — catches
     drift), extreme values (mu near 0, large sigma), and a randomized set
     (~200 cases, seeded PRNG) of mixed team counts/sizes,
   - emits `fixtures.json`: inputs + expected outputs, each float as **both**
     shortest-round-trip decimal and 16-hex-digit IEEE bit pattern
     (`DataView.getBigUint64`).
2. `test/parity.sql`: loads fixtures (psql `\set` + jsonb, or a temp table via
   `\copy`), runs `openskill.rate`, and asserts per-float:
   `encode(float8send(actual), 'hex') = expected_hex`. Also asserts the
   `ordinal()` values and the jsonb round-trip check from §2.
3. **Gate:** if any `exp`-dependent fixture fails only in the last ulp →
   implement portable fdlibm `exp` (§1.2) and re-run. Document the outcome in
   README either way ("bit-identical, verified against N fixtures on
   linux/glibc + macos").
4. CI runs fixture generation fresh (catches upstream openskill.js drift) and
   diffs against the checked-in `fixtures.json` before running SQL parity.

## 7. Implementation order

1. Repo scaffolding: control file, package.json (prettier/eslint for the .mjs
   script per house style), test.sh, supabase/CI harness with a hello-world
   extension body — get the install/test loop green first.
2. Fixture generator + checked-in fixtures.
3. `rating`, `ordinal` + their tests (trivial, proves the harness).
4. `_rankings`, `_unwind` + unit tests against JS behavior (ties, stability).
5. `_plackett_luce` (single ordered match, no unwind) → parity green on
   already-ordered fixtures.
6. `rate` wrapper (tau step, default rank, unwind/re-unwind) → full parity
   green, including tie and out-of-order-rank fixtures.
7. `rate_1v1` convenience + README batch recipe (tested in `api.sql` against a
   real temp `matches` table, asserting final leaderboard order by `ordinal`).
8. README polish (install via `dbdev add philihp@pg_openskill` … actual
   package handle TBD at publish), parity statement, limitations (v0.1: PL
   only, defaults only; roadmap: options jsonb, other models, margin/weights).
9. Publish: create database.dev account token → `dbdev login` →
   `dbdev publish` (install dbdev CLI: not currently on this machine).

## 8. Explicit non-goals for v0.1

- Other models (BT-full/part, TM-full/part), `predictWin/Draw/Rank`, `margin`,
  `score`, `weight`, `balance`, `limitSigma`, options overrides — all deferred,
  but the constants builder and `rate`'s structure leave the seams in place.
- No C extension / no plv8 — pure trusted SQL/plpgsql, or it can't be a TLE.

## Open questions (non-blocking; defaults chosen)

- Package name: `pg_openskill` (folder name; `openskill` alone may collide/read
  worse as an extension name). Namespace on database.dev: `philihp`.
- Primary API returns jsonb (chosen for ragged-team fidelity). If jsonb numeric
  round-trip ever proves lossy, switch to SETOF composite (§2).
