#!/usr/bin/env bun
/**
 * Zero-network embedded benchmark for the zig-search Bun FFI binding (`ts/index.ts`).
 * Measures in-process indexing, uncached search latency (exact, prefix, common word,
 * typo, filtered, sorted, faceted, geo), live single-doc commits, and hard-link snapshots.
 *
 * Prerequisites:
 *   zig build lib -Doptimize=fast
 *
 * Usage:
 *   bun run bench/embedded.ts --docs 50000 --iters 100 --markdown
 */

import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { EmbeddedCollection } from '../ts/index.ts'

function parseArgs(argv: string[]) {
  const get = (flag: string, fallback: string): string => {
    const idx = argv.indexOf(flag)
    return idx >= 0 && argv[idx + 1] ? argv[idx + 1]! : fallback
  }
  return {
    docs: Math.max(1000, Number(get('--docs', '50000')) || 50000),
    iters: Math.max(10, Number(get('--iters', '100')) || 100),
    markdown: argv.includes('--markdown'),
  }
}

function percentile(sorted: number[], p: number): number {
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))
  return Number(sorted[idx]!.toFixed(3))
}

const PREFIXES = ['Rue de', 'Avenue', 'Boulevard', 'High', 'Station', 'Victoria', 'King', 'Park', 'Oak', 'Bredgade']
const STEMS = ['Rivoli', 'Republique', 'Liberte', 'Pasteur', 'Linden', 'Birken', 'Oxford', 'Harbour', 'Kongens', 'Friedrich', 'Nyhavn', 'Kensington']
const ENDS = ['', 'berg', 'lund', 'holm', 'wood', 'field', 'ridge', 'vale', 'ford', 'ville']
const SUFFIXES = ['Close', 'Street', 'Road', 'Lane', 'Way', 'Drive', 'Place', 'Square']
const CITIES = [
  { city: 'Paris', country: 'FR', lat: 48.8566, lng: 2.3522 },
  { city: 'London', country: 'GB', lat: 51.5074, lng: -0.1278 },
  { city: 'Copenhagen', country: 'DK', lat: 55.6761, lng: 12.5683 },
  { city: 'Berlin', country: 'DE', lat: 52.5200, lng: 13.4050 },
]

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const dir = mkdtempSync(join(tmpdir(), 'bench-embedded-'))
  const snapDir = join(dir, 'snap')

  try {
    const col = EmbeddedCollection.open(join(dir, 'streets'), {
      fields: ['name', 'city'],
      columns: [
        { name: 'country', type: 'keyword' },
        { name: 'importance', type: 'int' },
        { name: 'location', type: 'geo' },
      ],
      sync: false,
    })

    const docs: Array<Record<string, unknown>> = [
      { id: '1', name: 'Hopeman Close', city: 'Elgin', country: 'GB', importance: 980, location: [57.6494, -3.3189] },
      { id: '2', name: 'Hopeman Crescent', city: 'Elgin', country: 'GB', importance: 820, location: [57.6512, -3.3145] },
      { id: '3', name: 'Rue de Rivoli', city: 'Paris', country: 'FR', importance: 990, location: [48.8566, 2.3522] },
    ]
    let seed = 0x12345678
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
      return seed
    }
    for (let i = 3; i < args.docs; i++) {
      const r1 = next()
      const r2 = next()
      const r3 = next()
      const loc = CITIES[r3 % CITIES.length]!
      docs.push({
        id: String(i + 1),
        name: `${i % 8 === 0 ? 'Rue de' : PREFIXES[r1 % PREFIXES.length]} ${STEMS[r2 % STEMS.length]}${ENDS[(r2 >>> 8) % ENDS.length]} ${SUFFIXES[(r2 >>> 16) % SUFFIXES.length]}`,
        city: loc.city,
        country: loc.country,
        importance: (r3 % 1000) + 1,
        location: [loc.lat + (((r1 >>> 16) % 400) - 200) / 1000, loc.lng + (((r3 >>> 16) % 400) - 200) / 1000],
      })
    }

    const tImp = performance.now()
    for (let i = 0; i < docs.length; i += 5000) {
      col.put(docs.slice(i, i + 5000))
    }
    col.commit()
    const importMs = performance.now() - tImp

    const cases = [
      { label: 'Exact phrase ("hopeman close")', q: { q: 'hopeman close', limit: 10 } },
      { label: 'Prefix ("hopeman")', q: { q: 'hopeman', limit: 10 } },
      { label: 'Trailing letter ("hopeman c")', q: { q: 'hopeman c', limit: 10 } },
      { label: 'Common word ("rue")', q: { q: 'rue', limit: 10, count: true } },
      { label: 'Typo tolerance ("hopman clse")', q: { q: 'hopman clse', limit: 10 } },
      { label: 'Filtered ("rue", country = FR)', q: { q: 'rue', filter: 'country = FR', limit: 10, count: true } },
      { label: 'Sorted ("rue", importance desc)', q: { q: 'rue', sort: ['-importance'], limit: 10, count: true } },
      { label: 'Faceted ("rue", country)', q: { q: 'rue', facets: ['country'], limit: 10, count: true } },
      { label: 'Geo radius (15 km Paris)', q: { q: '', filter: 'geo_radius(location, 48.8566, 2.3522, 15000)', limit: 10 } },
    ]

    const rows: Array<{ label: string, p50Ms: number, p95Ms: number, qps: number }> = []
    for (const c of cases) {
      for (let w = 0; w < 5; w++) col.search(c.q)
      const samples: number[] = []
      const wall0 = performance.now()
      for (let i = 0; i < args.iters; i++) {
        const t0 = performance.now()
        col.search(c.q)
        samples.push(performance.now() - t0)
      }
      const wall = performance.now() - wall0
      samples.sort((a, b) => a - b)
      rows.push({
        label: c.label,
        p50Ms: percentile(samples, 50),
        p95Ms: percentile(samples, 95),
        qps: Math.round((args.iters / wall) * 1000),
      })
    }

    const tSnap = performance.now()
    col.snapshot(snapDir)
    const snapMs = Number((performance.now() - tSnap).toFixed(2))
    col.close()

    if (args.markdown) {
      console.log(`### Embedded Bun FFI Benchmark (${args.docs.toLocaleString()} docs, zero HTTP)`)
      console.log(`- Bulk index + commit: **${(importMs / 1000).toFixed(2)} s** (**${Math.round((args.docs / importMs) * 1000).toLocaleString()} docs/s**)`)
      console.log(`- Hard-link point-in-time snapshot: **${snapMs} ms**`)
      console.log('')
      console.log('| Query | p50 | p95 | Single-thread QPS |')
      console.log('|---|---:|---:|---:|')
      for (const r of rows) {
        console.log(`| ${r.label} | ${r.p50Ms} ms | ${r.p95Ms} ms | ${r.qps.toLocaleString()} QPS |`)
      }
    }
    else {
      console.log(JSON.stringify({ docs: args.docs, importMs, snapMs, rows }, null, 2))
    }
  }
  finally {
    rmSync(dir, { recursive: true, force: true })
  }
}

await main()
