/**
 * Generates test/fixtures.json by running openskill.js (pinned 5.0.1) over a
 * fixture set. Each float is emitted both as its shortest-round-trip decimal
 * (via JSON) and as its 16-hex-digit IEEE-754 bit pattern, so SQL tests can
 * assert bit-for-bit parity with encode(float8send(x), 'hex').
 */
import { writeFileSync, mkdirSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { rate, rating, ordinal } from 'openskill'

const __dirname = dirname(fileURLToPath(import.meta.url))

const hex = (x) => {
  const dv = new DataView(new ArrayBuffer(8))
  dv.setFloat64(0, x)
  return dv.getBigUint64(0).toString(16).padStart(16, '0')
}

const hexRating = ({ mu, sigma }) => ({
  mu,
  sigma,
  mu_hex: hex(mu),
  sigma_hex: hex(sigma),
  ordinal: ordinal({ mu, sigma }),
  ordinal_hex: hex(ordinal({ mu, sigma })),
})

// Deterministic PRNG (mulberry32) so fixtures are reproducible.
const mulberry32 = (seed) => () => {
  let t = (seed += 0x6d2b79f5)
  t = Math.imul(t ^ (t >>> 15), t | 1)
  t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296
}

const fixtures = []

const addCase = (name, teams, rank) => {
  const options = rank === undefined ? {} : { rank }
  const result = rate(teams, options)
  fixtures.push({
    name,
    teams,
    rank: rank ?? null,
    expected: result.map((team) => team.map(hexRating)),
  })
}

// --- hand-picked scenarios, mirroring openskill.js parity tests ---

// single doubles match at default hyperparameters (parity-plackett-luce.test.ts)
addCase(
  'doubles match, default hyperparameters',
  [
    [
      { mu: 29.182, sigma: 4.782 },
      { mu: 27.174, sigma: 4.922 },
    ],
    [
      { mu: 16.672, sigma: 6.217 },
      { mu: 25.0, sigma: 25 / 3 },
    ],
  ],
  [1, 2]
)

// four-way free-for-all, implicit rank (parity-plackett-luce.test.ts)
addCase('4-way FFA, implicit rank', [
  [{ mu: 29.182, sigma: 4.782 }],
  [{ mu: 27.174, sigma: 4.922 }],
  [{ mu: 16.672, sigma: 6.217 }],
  [{ mu: 25.0, sigma: 25 / 3 }],
])

// fresh 1v1
addCase('fresh 1v1', [[rating()], [rating()]])

// 1v1 upset via explicit rank (out of order — exercises unwind)
addCase('1v1 out-of-order rank', [[{ mu: 20, sigma: 5 }], [{ mu: 30, sigma: 5 }]], [2, 1])

// ragged 2v1
addCase(
  'ragged 2v1',
  [
    [
      { mu: 24.1, sigma: 6.2 },
      { mu: 26.9, sigma: 5.1 },
    ],
    [{ mu: 33.3, sigma: 4.4 }],
  ],
  [1, 2]
)

// five-team FFA with ties
addCase(
  '5 teams with ties',
  [
    [{ mu: 25, sigma: 25 / 3 }],
    [{ mu: 28.5, sigma: 6.1 }],
    [{ mu: 21.2, sigma: 7.7 }],
    [{ mu: 25, sigma: 25 / 3 }],
    [{ mu: 30.1, sigma: 4.9 }],
  ],
  [1, 2, 2, 4, 4]
)

// all tied
addCase('3 teams all tied', [[{ mu: 25, sigma: 25 / 3 }], [{ mu: 27, sigma: 6 }], [{ mu: 23, sigma: 7 }]], [1, 1, 1])

// extreme values
addCase('extreme values', [[{ mu: 0.001, sigma: 20 }], [{ mu: 55.5, sigma: 0.5 }]], [1, 2])

// sequential 16-match doubles tournament: chained ratings catch drift
{
  const rand = mulberry32(0x05eed)
  const players = Array.from({ length: 8 }, () => rating())
  const chain = []
  for (let m = 0; m < 16; m += 1) {
    const idx = [...players.keys()].sort(() => rand() - 0.5).slice(0, 4)
    const teams = [
      [players[idx[0]], players[idx[1]]],
      [players[idx[2]], players[idx[3]]],
    ]
    const rank = rand() < 0.5 ? [1, 2] : [2, 1]
    const result = rate(teams, { rank })
    ;[players[idx[0]], players[idx[1]]] = result[0]
    ;[players[idx[2]], players[idx[3]]] = result[1]
    chain.push({ teams: idx, rank })
  }
  fixtures.push({
    name: 'sequential 16-match doubles tournament (final ratings)',
    tournament: chain,
    expected_players: players.map(hexRating),
  })
}

// randomized sweep: mixed team counts and sizes
{
  const rand = mulberry32(0xca11ab1e)
  for (let n = 0; n < 200; n += 1) {
    const numTeams = 2 + Math.floor(rand() * 4) // 2..5
    const teams = Array.from({ length: numTeams }, () =>
      Array.from({ length: 1 + Math.floor(rand() * 3) }, () => ({
        mu: 10 + rand() * 30,
        sigma: 1 + rand() * 9,
      }))
    )
    // ranks 1..numTeams with occasional ties, shuffled
    const rank = Array.from({ length: numTeams }, () => 1 + Math.floor(rand() * numTeams))
    addCase(`random #${n}`, teams, rank)
  }
}

// Reference exp: a pure-JS port of V8's Math.exp (fdlibm e_exp.c + V8 quirks).
// Plain JS arithmetic may not be FMA-contracted per the ES spec, so this is
// deterministic on every platform — unlike native Math.exp, which on some
// arm64 Node builds is compiled with contraction and differs in the last ulp
// for ~0.1% of inputs. The SQL _exp targets THIS (= x64 Node / openskill.js CI).
const jsExp = (() => {
  const dv = new DataView(new ArrayBuffer(8))
  const HI = (x) => {
    dv.setFloat64(0, x)
    return dv.getUint32(0)
  }
  const LO = (x) => {
    dv.setFloat64(0, x)
    return dv.getUint32(4)
  }
  const fromWords = (hi, lo) => {
    dv.setUint32(0, hi)
    dv.setUint32(4, lo)
    return dv.getFloat64(0)
  }
  const one = 1.0
  const halF = [0.5, -0.5]
  const oThreshold = 7.09782712893383973096e2
  const uThreshold = -7.4513321910194110842e2
  const ln2HI = [6.9314718036912381649e-1, -6.9314718036912381649e-1]
  const ln2LO = [1.90821492927058770002e-10, -1.90821492927058770002e-10]
  const invln2 = 1.442695040888963387
  const P1 = 1.66666666666666019037e-1
  const P2 = -2.77777777770155933842e-3
  const P3 = 6.61375632143793436117e-5
  const P4 = -1.6533902205465251539e-6
  const P5 = 4.13813679705723846039e-8
  const E = 2.718281828459045
  const twom1000 = 9.3326361850321887899e-302
  const two1023 = 8.988465674311579539e307

  return (x) => {
    let y
    let hi = 0
    let lo = 0
    let k
    let t
    let hx = HI(x)
    const xsb = (hx >>> 31) & 1
    hx &= 0x7fffffff
    if (hx >= 0x40862e42) {
      if (hx >= 0x7ff00000) {
        if (((hx & 0xfffff) | LO(x)) !== 0) return x + x // NaN
        return xsb === 0 ? x : 0.0
      }
      if (x > oThreshold) return Infinity
      if (x < uThreshold) return 0.0
    }
    if (hx > 0x3fd62e42) {
      if (hx < 0x3ff0a2b2) {
        if (x === 1.0) return E
        hi = x - ln2HI[xsb]
        lo = ln2LO[xsb]
        k = 1 - xsb - xsb
      } else {
        k = Math.trunc(invln2 * x + halF[xsb])
        t = k
        hi = x - t * ln2HI[0]
        lo = t * ln2LO[0]
      }
      x = hi - lo
    } else if (hx < 0x3e300000) {
      return one + x
    } else {
      k = 0
    }
    t = x * x
    const c = x - t * (P1 + t * (P2 + t * (P3 + t * (P4 + t * P5))))
    if (k === 0) return one - ((x * c) / (c - 2.0) - x)
    y = one - (lo - (x * c) / (2.0 - c) - hi)
    if (k >= -1021) {
      if (k === 1024) return y * 2.0 * two1023
      return y * fromWords(0x3ff00000 + ((k << 20) >>> 0), 0)
    }
    return y * fromWords((0x3ff00000 + ((k + 1000) << 20)) >>> 0, 0) * twom1000
  }
})()

// exp corpus: openskill._exp must match the reference exp bit-for-bit on every
// branch (tiny, |x| < 0.5ln2, < 1.5ln2, general, over/underflow, exp(1)=E).
{
  const rand = mulberry32(0xe4b)
  const xs = [
    0,
    1e-30,
    -1e-30,
    3e-9,
    -3e-9, // |x| < 2^-28
    0.1,
    -0.1,
    0.3465,
    -0.3465, // below 0.5 ln2
    0.5,
    -0.5,
    0.9,
    1.0,
    -1.0, // between 0.5 and 1.5 ln2, incl. exp(1)=E
    2,
    -2,
    10,
    -10,
    100,
    -100,
    700,
    -700, // general k path
    709.7827128933839,
    709.7827128933841, // overflow boundary
    -745.1332191019411,
    -745.1332191019413, // underflow boundary
    -1000,
    1000,
  ]
  for (let i = 0; i < 2000; i += 1) xs.push((rand() - 0.5) * 40) // rating domain
  for (let i = 0; i < 500; i += 1) xs.push((rand() - 0.5) * 1400) // full domain
  let contracted = 0
  for (const x of xs) if (!Object.is(Math.exp(x), jsExp(x))) contracted += 1
  if (contracted > 0) {
    console.warn(
      `note: native Math.exp differs from the reference exp on ${contracted}/${xs.length} corpus values ` +
        `(this Node build compiles V8 with FP contraction); fixtures use the reference.`
    )
  }
  fixtures.push({
    name: 'exp corpus',
    exp: xs.map((x) => ({ x_hex: hex(x), y_hex: hex(jsExp(x)) })),
  })
}

const out = join(__dirname, '..', 'test', 'fixtures.json')
mkdirSync(dirname(out), { recursive: true })
writeFileSync(out, JSON.stringify({ generator: 'openskill@5.0.1', fixtures }, null, 1))
console.log(`wrote ${fixtures.length} fixtures to ${out}`)
