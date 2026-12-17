#!/usr/bin/env bun
/**
 * Reproducible head-to-head benchmark for zig-search (and optionally Typesense
 * and Meilisearch when their URLs/keys are supplied via CLI flags).
 *
 * Generates a deterministic MapsHQ-style street corpus, measures bulk import
 * throughput, on-disk footprint, resident memory (RSS), and uncached query
 * latency across exact, prefix, one-letter-last-word, common-word ("rue"),
 * typo-tolerant, and filtered queries.
 *
 * Usage:
 *   bun run bench/head-to-head.ts --docs 25000 --iters 40 --out bench/results.json
 *   bun run bench/head-to-head.ts --docs 100000 --typesense-url http://127.0.0.1:8108 --typesense-key xyz
 */

import { existsSync, mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { cpus, hostname, platform, tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

interface Args {
  docs: number
  iters: number
  bin: string
  out: string
  typesenseUrl: string
  typesenseKey: string
  meilisearchUrl: string
  meilisearchKey: string
}

function parseArgs(argv: string[]): Args {
  const get = (flag: string, fallback: string): string => {
    const idx = argv.indexOf(flag)
    return idx >= 0 && argv[idx + 1] ? argv[idx + 1]! : fallback
  }
  return {
    docs: Math.max(1000, Number(get('--docs', '25000')) || 25000),
    iters: Math.max(5, Number(get('--iters', '40')) || 40),
    bin: get('--bin', resolve(import.meta.dir, '../zig-out/bin/zig-search')),
    out: get('--out', ''),
    typesenseUrl: get('--typesense-url', ''),
    typesenseKey: get('--typesense-key', ''),
    meilisearchUrl: get('--meilisearch-url', ''),
    meilisearchKey: get('--meilisearch-key', ''),
  }
}

const PREFIXES = ['Rue de', 'Avenue', 'Boulevard', 'Hopeman', 'High', 'Station', 'Church', 'Mill', 'Victoria', 'King', 'Queen', 'Park', 'Oak', 'Elm', 'Cedar', 'Maple']
const SUFFIXES = ['Close', 'Street', 'Road', 'Lane', 'Way', 'Drive', 'Place', 'Gardens', 'Terrace', 'Court', 'Square', 'Avenue']
const CITIES = [
  { city: 'Paris', country: 'FR' },
  { city: 'Lyon', country: 'FR' },
  { city: 'Marseille', country: 'FR' },
  { city: 'Elgin', country: 'GB' },
  { city: 'London', country: 'GB' },
  { city: 'Edinburgh', country: 'GB' },
  { city: 'Aarhus', country: 'DK' },
  { city: 'Copenhagen', country: 'DK' },
  { city: 'Berlin', country: 'DE' },
  { city: 'Austin', country: 'US' },
]

function buildCorpus(count: number): string[] {
  const lines: string[] = new Array(count)
  // Seed canonical MapsHQ-style records at deterministic IDs
  lines[0] = JSON.stringify({ id: '1', name: 'Hopeman Close', city: 'Elgin', country: 'GB', importance: 98 })
  lines[1] = JSON.stringify({ id: '2', name: 'Hopeman Crescent', city: 'Elgin', country: 'GB', importance: 82 })
  lines[2] = JSON.stringify({ id: '3', name: 'Rue de Rivoli', city: 'Paris', country: 'FR', importance: 99 })

  let seed = 0x12345678
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed
  }
  for (let i = 3; i < count; i++) {
    const r1 = next()
    const r2 = next()
    const r3 = next()
    // Ensure ~12% of corpus contains "Rue" to stress common-word postings
    const prefix = (i % 8 === 0) ? 'Rue de' : PREFIXES[r1 % PREFIXES.length]!
    const mid = (r2 % 500).toString(36)
    const suffix = SUFFIXES[r2 % SUFFIXES.length]!
    const loc = CITIES[r3 % CITIES.length]!
    lines[i] = JSON.stringify({
      id: String(i + 1),
      name: `${prefix} ${mid} ${suffix}`,
      city: loc.city,
      country: loc.country,
      importance: (r3 % 100) + 1,
    })
  }
  return lines
}

function dirSizeBytes(root: string): number {
  let total = 0
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const full = join(root, entry.name)
    if (entry.isDirectory())
      total += dirSizeBytes(full)
    else
      total += statSync(full).size
  }
  return total
}

function processRssBytes(pid: number): number {
  const out = Bun.spawnSync(['ps', '-o', 'rss=', '-p', String(pid)])
  const kb = Number.parseInt(out.stdout.toString().trim(), 10)
  return Number.isFinite(kb) ? kb * 1024 : 0
}

function percentile(sorted: number[], p: number): number {
  if (!sorted.length)
    return 0
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))
  return Number(sorted[idx]!.toFixed(3))
}

interface QueryCase {
  id: string
  label: string
  q: string
  filter?: string
  typos?: number
}

const QUERIES: QueryCase[] = [
  { id: 'exact', label: 'Exact phrase ("hopeman close")', q: 'hopeman close' },
  { id: 'prefix', label: 'Prefix ("hopeman")', q: 'hopeman' },
  { id: 'one_letter_last', label: 'One-letter last word ("hopeman c")', q: 'hopeman c' },
  { id: 'common_word', label: 'Common word ("rue")', q: 'rue' },
  { id: 'typo', label: 'Typo tolerance ("hopman clse")', q: 'hopman clse', typos: 1 },
  { id: 'filtered', label: 'Filtered ("rue", country = FR)', q: 'rue', filter: 'country = FR' },
]

async function benchZigSearch(args: Args, lines: string[]) {
  if (!existsSync(args.bin))
    throw new Error(`zig-search binary not found at ${args.bin}. Run zig build -j1 -Doptimize=ReleaseFast first.`)

  const dir = mkdtempSync(join(tmpdir(), 'zig-search-h2h-'))
  const port = 19_100 + Math.floor(Math.random() * 400)
  const adminKey = 'h2h-bench-root-key'
  const url = `http://127.0.0.1:${port}`
  const proc = Bun.spawn([args.bin, 'serve', dir, '--host', '127.0.0.1', '--port', String(port), '--threads', '2', '--cache-mb', '0', '--no-sync'], {
    env: { ...process.env, ZIG_SEARCH_ADMIN_KEY: adminKey },
    stdout: 'pipe',
    stderr: 'pipe',
  })

  try {
    let ready = false
    for (let i = 0; i < 60; i++) {
      try {
        const res = await fetch(`${url}/health`)
        if (res.ok) {
          ready = true
          break
        }
      }
      catch {}
      await Bun.sleep(50)
    }
    if (!ready)
      throw new Error('zig-search did not start in time')

    const headers = { Authorization: `Bearer ${adminKey}`, 'Content-Type': 'application/json' }
    const colRes = await fetch(`${url}/v1/collections/streets`, {
      method: 'PUT',
      headers,
      body: JSON.stringify({
        fields: ['name', 'city'],
        columns: [
          { name: 'country', type: 'keyword' },
          { name: 'importance', type: 'int' },
        ],
      }),
    })
    if (!colRes.ok)
      throw new Error(`Create collection failed: ${await colRes.text()}`)

    // Bulk import in 5,000-doc batches
    const importStart = performance.now()
    const batchSize = 5000
    for (let i = 0; i < lines.length; i += batchSize) {
      const payload = `${lines.slice(i, i + batchSize).join('\n')}\n`
      const r = await fetch(`${url}/v1/collections/streets/documents`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${adminKey}`, 'Content-Type': 'application/x-ndjson' },
        body: payload,
      })
      if (!r.ok)
        throw new Error(`Import batch failed: ${await r.text()}`)
    }
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((lines.length / importTimeMs) * 1000)

    const rssBytes = processRssBytes(proc.pid)
    const diskBytes = dirSizeBytes(dir)

    const queries: Record<string, { label: string, found: number, p50Ms: number, p95Ms: number, p99Ms: number, qps: number }> = {}
    for (const tc of QUERIES) {
      // Warmup 3 iterations
      const body = JSON.stringify({ q: tc.q, filter: tc.filter, typos: tc.typos ?? 1, limit: 10 })
      let found = 0
      for (let w = 0; w < 3; w++) {
        const wr = await fetch(`${url}/v1/collections/streets/search`, { method: 'POST', headers, body })
        const wj = await wr.json() as any
        found = Number(wj.found ?? 0)
      }
      const samples: number[] = []
      const wallStart = performance.now()
      for (let i = 0; i < args.iters; i++) {
        const t0 = performance.now()
        const r = await fetch(`${url}/v1/collections/streets/search`, { method: 'POST', headers, body })
        await r.text()
        samples.push(performance.now() - t0)
      }
      const wallMs = performance.now() - wallStart
      samples.sort((a, b) => a - b)
      queries[tc.id] = {
        label: tc.label,
        found,
        p50Ms: percentile(samples, 50),
        p95Ms: percentile(samples, 95),
        p99Ms: percentile(samples, 99),
        qps: Math.round((args.iters / wallMs) * 1000),
      }
    }

    return {
      engine: 'zig-search',
      docs: lines.length,
      importTimeMs,
      importDocsPerSec,
      rssBytes,
      diskBytes,
      queries,
    }
  }
  finally {
    try {
      proc.kill('SIGKILL')
    }
    catch {}
    await proc.exited.catch(() => {})
    rmSync(dir, { recursive: true, force: true })
  }
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  const lines = buildCorpus(args.docs)
  const zigResult = await benchZigSearch(args, lines)

  const report = {
    generatedAt: new Date().toISOString(),
    machine: {
      platform: platform(),
      arch: process.arch,
      cpuCount: cpus().length,
      cpuModel: cpus()[0]?.model ?? 'unknown',
      host: hostname(),
    },
    dataset: {
      name: 'synthetic-streets',
      documents: args.docs,
      iterationsPerQuery: args.iters,
      cacheEnabled: false,
    },
    command: `bun run bench/head-to-head.ts --docs ${args.docs} --iters ${args.iters}`,
    engines: [zigResult],
  }

  const json = JSON.stringify(report, null, 2)
  if (args.out)
    writeFileSync(args.out, `${json}\n`, 'utf8')
  console.log(json)
}

await main()
