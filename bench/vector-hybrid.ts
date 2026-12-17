#!/usr/bin/env bun
/**
 * Dedicated HTTP benchmark for zig-search vector (HNSW int8 & binary),
 * filtered vector kNN, and hybrid lexical + vector RRF search.
 *
 * Usage:
 *   bun run bench/vector-hybrid.ts --docs 10000 --dims 128 --iters 40 --markdown
 */

import { spawn, type ChildProcess } from 'node:child_process'
import { existsSync, mkdtempSync, readdirSync, rmSync, statSync } from 'node:fs'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'

interface Args {
  docs: number
  dims: number
  iters: number
  threads: number
  bin: string
  markdown: boolean
}

function parseArgs(argv: string[]): Args {
  const get = (flag: string, fallback: string): string => {
    const idx = argv.indexOf(flag)
    return idx >= 0 && argv[idx + 1] ? argv[idx + 1]! : fallback
  }
  return {
    docs: Math.max(500, Number(get('--docs', '10000')) || 10000),
    dims: Math.max(16, Number(get('--dims', '128')) || 128),
    iters: Math.max(10, Number(get('--iters', '40')) || 40),
    threads: Math.max(1, Number(get('--threads', '4')) || 4),
    bin: get('--bin', resolve(import.meta.dir, '../zig-out/bin/zig-search')),
    markdown: argv.includes('--markdown'),
  }
}

async function findFreePort(): Promise<number> {
  return new Promise((resolvePort, reject) => {
    const srv = createServer()
    srv.unref()
    srv.on('error', reject)
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address()
      const port = typeof addr === 'object' && addr ? addr.port : 0
      srv.close(() => resolvePort(port))
    })
  })
}

function dirSizeBytes(root: string): number {
  let total = 0
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const full = join(root, entry.name)
    if (entry.isDirectory()) total += dirSizeBytes(full)
    else total += statSync(full).size
  }
  return total
}

function processRssBytes(pid: number): number {
  const out = Bun.spawnSync(['ps', '-o', 'rss=', '-p', String(pid)])
  const kb = Number.parseInt(out.stdout.toString().trim(), 10)
  return Number.isFinite(kb) ? kb * 1024 : 0
}

function percentile(sorted: number[], p: number): number {
  if (!sorted.length) return 0
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))
  return Number(sorted[idx]!.toFixed(3))
}

function makeRng(seed0: number) {
  let s = seed0 >>> 0
  return () => {
    s = (Math.imul(s, 1664525) + 1013904223) >>> 0
    return (s / 0x100000000) * 2 - 1
  }
}

const TOPICS = ['systems', 'search', 'databases', 'compilers', 'networking']

async function benchQuant(args: Args, quantization: 'int8' | 'binary') {
  const dir = mkdtempSync(join(tmpdir(), `bench-vec-${quantization}-`))
  const port = await findFreePort()
  const key = 'vec-bench-key'
  const url = `http://127.0.0.1:${port}`

  const proc: ChildProcess = spawn(args.bin, ['serve', dir, '--host', '127.0.0.1', '--port', String(port), '--threads', String(args.threads), '--cache-mb', '0'], {
    detached: true,
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, ZIG_SEARCH_ADMIN_KEY: key },
  })

  try {
    const deadline = performance.now() + 20_000
    while (performance.now() < deadline) {
      try {
        if ((await fetch(`${url}/health`)).ok) break
      }
      catch {}
      await Bun.sleep(15)
    }

    const headers = { Authorization: `Bearer ${key}`, 'Content-Type': 'application/json' }
    const colRes = await fetch(`${url}/v1/collections/articles`, {
      method: 'PUT',
      headers,
      body: JSON.stringify({
        fields: ['title', 'body'],
        columns: [{ name: 'topic', type: 'keyword' }],
        vectors: [{ name: 'emb', dims: args.dims, metric: 'cosine', quantization, m: 16, ef_construction: 128 }],
      }),
    })
    if (!colRes.ok) throw new Error(`Create collection failed: ${await colRes.text()}`)

    const rng = makeRng(0xCAFEBABE)
    const clusters = 32
    const centers: number[][] = Array.from({ length: clusters }, () =>
      Array.from({ length: args.dims }, () => Number(rng().toFixed(4))),
    )

    const lines: string[] = new Array(args.docs)
    for (let i = 0; i < args.docs; i++) {
      const c = centers[i % clusters]!
      const emb = c.map(v => Number((v + rng() * 0.25).toFixed(4)))
      const topic = TOPICS[i % TOPICS.length]!
      lines[i] = JSON.stringify({
        id: String(i + 1),
        title: `Article ${i} about ${topic} vector engine`,
        body: `Disk first memory mapped ${topic} indexing with HNSW and RRF fusion`,
        topic,
        emb,
      })
    }

    const importStart = performance.now()
    const batchSize = 2000
    for (let i = 0; i < lines.length; i += batchSize) {
      const payload = `${lines.slice(i, i + batchSize).join('\n')}\n`
      const r = await fetch(`${url}/v1/collections/articles/documents`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${key}`, 'Content-Type': 'application/x-ndjson' },
        body: payload,
      })
      if (!r.ok) throw new Error(`Vector import failed: ${await r.text()}`)
      await r.text()
    }
    const importMs = performance.now() - importStart

    const rssMb = Number((processRssBytes(proc.pid!) / (1024 * 1024)).toFixed(1))
    const diskMb = Number((dirSizeBytes(dir) / (1024 * 1024)).toFixed(1))

    const queryVecs = centers.slice(0, 16).map(c => c.map(v => Number((v + rng() * 0.2).toFixed(4))))

    const timeQuery = async (makeBody: (vec: number[]) => Record<string, unknown>) => {
      for (let w = 0; w < 5; w++) {
        const r = await fetch(`${url}/v1/collections/articles/search`, {
          method: 'POST',
          headers,
          body: JSON.stringify(makeBody(queryVecs[w % queryVecs.length]!)),
        })
        if (!r.ok) throw new Error(`Vector query failed: ${await r.text()}`)
        const j = await r.json() as any
        if (!j.hits?.length) throw new Error('Vector query returned 0 hits')
      }
      const samples: number[] = []
      for (let i = 0; i < args.iters; i++) {
        const t0 = performance.now()
        const r = await fetch(`${url}/v1/collections/articles/search`, {
          method: 'POST',
          headers,
          body: JSON.stringify(makeBody(queryVecs[i % queryVecs.length]!)),
        })
        await r.text()
        samples.push(performance.now() - t0)
      }
      samples.sort((a, b) => a - b)
      return { p50Ms: percentile(samples, 50), p95Ms: percentile(samples, 95) }
    }

    const knn = await timeQuery(vec => ({ vector: { field: 'emb', values: vec, k: 10, ef: 96 }, limit: 10 }))
    const filteredKnn = await timeQuery(vec => ({ filter: 'topic = systems', vector: { field: 'emb', values: vec, k: 10, ef: 96 }, limit: 10 }))
    const hybrid = await timeQuery(vec => ({ q: 'systems vector engine', vector: { field: 'emb', values: vec, ef: 96 }, hybrid: { alpha: 0.5, rrf_k: 60, candidates: 64 }, limit: 10 }))

    return {
      quantization,
      docs: args.docs,
      dims: args.dims,
      importS: Number((importMs / 1000).toFixed(2)),
      importDocsPerSec: Math.round((args.docs / importMs) * 1000),
      rssMb,
      diskMb,
      knn,
      filteredKnn,
      hybrid,
    }
  }
  finally {
    if (proc.pid) {
      try { process.kill(-proc.pid, 'SIGKILL') } catch {}
      try { process.kill(proc.pid, 'SIGKILL') } catch {}
    }
    rmSync(dir, { recursive: true, force: true })
  }
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  if (!existsSync(args.bin)) throw new Error(`zig-search binary not found at ${args.bin}`)

  const int8 = await benchQuant(args, 'int8')
  const binary = await benchQuant(args, 'binary')
  const results = [int8, binary]

  if (args.markdown) {
    console.log(`### Vector & Hybrid HTTP Benchmark (${args.docs.toLocaleString()} docs × ${args.dims} dims, ef=96, uncached)`)
    console.log('')
    console.log('| Quantization | Bulk Index | RSS | Disk | Pure kNN (p50 / p95) | Filtered kNN 20% (p50 / p95) | Hybrid RRF (p50 / p95) |')
    console.log('|---|---:|---:|---:|---:|---:|---:|')
    for (const r of results) {
      console.log(`| \`${r.quantization}\` | ${r.importS} s (${r.importDocsPerSec.toLocaleString()} docs/s) | ${r.rssMb} MB | ${r.diskMb} MB | ${r.knn.p50Ms} / ${r.knn.p95Ms} ms | ${r.filteredKnn.p50Ms} / ${r.filteredKnn.p95Ms} ms | ${r.hybrid.p50Ms} / ${r.hybrid.p95Ms} ms |`)
    }
  }
  else {
    console.log(JSON.stringify(results, null, 2))
  }
}

await main()
