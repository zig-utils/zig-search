#!/usr/bin/env bun
/**
 * Comprehensive, reproducible head-to-head HTTP benchmark comparing zig-search
 * (native API, Typesense-compat API, Meilisearch-compat API) against real
 * Typesense and Meilisearch servers on identical hardware, corpus, schema,
 * and uncached HTTP workloads.
 *
 * Workloads covered:
 *   - Binary size, cold startup to /health, bulk indexing (100k docs), RSS, disk
 *   - 18 targeted uncached query shapes: exact, prefix, 1-letter & 2-letter
 *     instant-search, trailing letter (rare & common), common word, two common
 *     words, 1-typo & 2-typo, equality filter, numeric range filter, negation
 *     filter, numeric sort, low- & high-cardinality facets, geo radius, geo
 *     distance sort, and deep pagination (offset=200)
 *   - 200 distinct mixed queries sampled from real corpus documents
 *   - 8-client concurrent uncached throughput (QPS & p95/p99)
 *   - Live single-document upsert latency (sync write + searchable)
 *
 * Each engine runs sequentially in its own detached process group with a clean
 * temporary data directory and is terminated cleanly before the next starts.
 *
 * Usage:
 *   bun run bench/head-to-head.ts --docs 100000 --iters 40 --markdown
 *   bun run bench/head-to-head.ts --docs 100000 --engines zig-search,zig-search-typesense,zig-search-meilisearch,typesense,meilisearch --markdown
 */

import { spawn, type ChildProcess } from 'node:child_process'
import { existsSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { cpus, hostname, platform, tmpdir, totalmem } from 'node:os'
import { dirname, join, resolve } from 'node:path'

/**
 * Every engine is asked for uncompressed replies. On Linux a compressed reply
 * over a kept connection can wait 40 ms for the client's delayed ACK, which
 * would count against the engine that compresses (Meilisearch does).
 */
function fetch(url: string, init: { method?: string, headers?: Record<string, string>, body?: string | Uint8Array } = {}): Promise<Response> {
  return globalThis.fetch(url, { ...init, headers: { ...init.headers, 'Accept-Encoding': 'identity' } } as RequestInit)
}

interface Args {
  docs: number
  iters: number
  mixedCount: number
  concurrency: number
  concurrentRequests: number
  liveUpserts: number
  threads: number
  batchSize: number
  engines: string[]
  bin: string
  typesenseBin: string
  meilisearchBin: string
  typesenseUrl: string
  typesenseKey: string
  meilisearchUrl: string
  meilisearchKey: string
  noSync: boolean
  exactCount: boolean
  out: string
  markdown: boolean
  dataset: string[]
  datasetName: string
  datasetLimit: number
}

function parseArgs(argv: string[]): Args {
  const get = (flag: string, fallback: string): string => {
    const idx = argv.indexOf(flag)
    return idx >= 0 && argv[idx + 1] ? argv[idx + 1]! : fallback
  }
  const has = (flag: string) => argv.includes(flag)

  const defaultEngines = ['zig-search', 'typesense', 'meilisearch']
  const rawEngines = get('--engines', defaultEngines.join(','))
  const engines = rawEngines.split(',').map(s => s.trim()).filter(Boolean)

  return {
    docs: Math.max(1000, Number(get('--docs', '100000')) || 100000),
    iters: Math.max(5, Number(get('--iters', '40')) || 40),
    mixedCount: Math.max(20, Number(get('--mixed', '200')) || 200),
    concurrency: Math.max(1, Number(get('--concurrency', '8')) || 8),
    concurrentRequests: Math.max(50, Number(get('--concurrent-requests', '800')) || 800),
    liveUpserts: Math.max(0, Number(get('--live-upserts', '15')) ?? 15),
    threads: Math.max(1, Number(get('--threads', '4')) || 4),
    batchSize: Math.max(500, Number(get('--batch-size', '5000')) || 5000),
    engines,
    bin: get('--bin', resolve(import.meta.dir, '../zig-out/bin/zig-search')),
    typesenseBin: get('--typesense-bin', Bun.which('typesense-server') ?? ''),
    meilisearchBin: get('--meilisearch-bin', Bun.which('meilisearch') ?? ''),
    typesenseUrl: get('--typesense-url', ''),
    typesenseKey: get('--typesense-key', ''),
    meilisearchUrl: get('--meilisearch-url', ''),
    meilisearchKey: get('--meilisearch-key', ''),
    noSync: has('--no-sync'),
    exactCount: !has('--estimated-count'),
    out: get('--out', ''),
    markdown: has('--markdown'),
    dataset: get('--dataset', '').split(',').map(s => s.trim()).filter(Boolean),
    datasetName: get('--dataset-name', ''),
    // With --dataset, --docs caps the documents read; without it every document is used.
    datasetLimit: has('--docs') ? Math.max(1, Number(get('--docs', '0')) || 0) : 0,
  }
}

// Track active child process groups so SIGINT/SIGTERM never leaves orphans behind.
const activeChildren = new Set<number>()
const activeTempDirs = new Set<string>()

function killProcessGroup(pid: number | undefined) {
  if (!pid) return
  try {
    process.kill(-pid, 'SIGKILL')
  }
  catch {}
  try {
    process.kill(pid, 'SIGKILL')
  }
  catch {}
  activeChildren.delete(pid)
}

function cleanupAll() {
  for (const pid of [...activeChildren]) killProcessGroup(pid)
  for (const dir of [...activeTempDirs]) {
    try {
      rmSync(dir, { recursive: true, force: true })
    }
    catch {}
    activeTempDirs.delete(dir)
  }
}

process.on('SIGINT', () => {
  cleanupAll()
  process.exit(130)
})
process.on('SIGTERM', () => {
  cleanupAll()
  process.exit(143)
})

// ---- Deterministic street + geo corpus (MapsHQ / OpenAddresses style) ----

const PREFIXES = [
  'Rue de', 'Avenue', 'Boulevard', 'Hauptstrasse', 'High', 'Station', 'Church', 'Mill',
  'Victoria', 'King', 'Queen', 'Park', 'Oak', 'Elm', 'Cedar', 'Maple',
  'Bredgade', 'Strandvej', 'Via', 'Calle',
]
const MID_WORDS = [
  'Rivoli', 'Republique', 'Liberte', 'Pasteur', 'Hugo', 'Voltaire', 'Jaures', 'Gambetta',
  'Mozart', 'Goethe', 'Schiller', 'Linden', 'Birken', 'Buchen', 'Eichen', 'Tannen',
  'Wellington', 'Windsor', 'Nelson', 'Cromwell', 'Regent', 'Oxford', 'Cambridge', 'York',
  'Harbour', 'Bridge', 'Castle', 'Market', 'Meadow', 'Orchard', 'Forest', 'River',
  'Kongens', 'Dronningens', 'Amager', 'Nordre', 'Sondre', 'Vester', 'Oster', 'Frederiks',
  'Garibaldi', 'Mazzini', 'Dante', 'Verdi', 'Roma', 'Milano', 'Torino', 'Firenze',
  'Mayor', 'Sol', 'Prado', 'Alcala', 'Serrano', 'Castellana', 'Gran', 'Valencia',
  'Lincoln', 'Franklin', 'Madison', 'Jefferson', 'Washington', 'Monroe', 'Adams', 'Jackson',
  'Chestnut', 'Walnut', 'Spruce', 'Willow', 'Poplar', 'Sycamore', 'Hickory', 'Ash',
  'Northgate', 'Southgate', 'Eastgate', 'Westgate', 'Hillside', 'Lakeside', 'Parkside', 'Woodside',
  'Silver', 'Golden', 'Copper', 'Iron', 'Stone', 'Granite', 'Marble', 'Quartz',
  'Spring', 'Summer', 'Autumn', 'Winter', 'Sunset', 'Sunrise', 'Harbor', 'Beacon',
  'Bellevue', 'Montmartre', 'Champs', 'Bastille', 'Nation', 'Opera', 'Louvre', 'Marais',
  'Kensington', 'Chelsea', 'Mayfair', 'Soho', 'Camden', 'Greenwich', 'Richmond', 'Putney',
  'Friedrich', 'Alexander', 'Potsdamer', 'Kurfursten', 'Charlotten', 'Kreuzberg', 'Neukolln', 'Mitte',
  'Nyhavn', 'Tivoli', 'Christians', 'Rosenborg', 'Valby', 'Vanlose', 'Bronshoj', 'Hellerup',
]
const COMPOUND_ENDS = [
  '', 'berg', 'lund', 'holm', 'gard', 'feld', 'dorf', 'stadt', 'heim', 'wood',
  'field', 'brook', 'ridge', 'hurst', 'stone', 'vale', 'croft', 'ford', 'haven', 'port',
  'ville', 'mont', 'clair', 'bourg', 'pont', 'dale', 'moor', 'wick', 'stead', 'ton',
  'by', 'rup', 'lev', 'sted', 'skov', 'strand', 'bakke', 'dal', 'vang', 'mark',
]
const DISTRICTS = [
  'Nord', 'Sud', 'Est', 'Ouest', 'Centre', 'Vieux', 'Nouveau', 'Grand', 'Petit', 'Haut',
  'Bas', 'Saint', 'Sainte', 'Bel', 'Beau', 'Mont', 'Val', 'Font', 'Roche', 'Bois',
  'North', 'South', 'East', 'West', 'Old', 'New', 'Upper', 'Lower', 'Little', 'Great',
  'Alt', 'Neu', 'Ober', 'Unter', 'Gross', 'Klein', 'Mittel', 'Hohen', 'Tiefen', 'Kalten',
]
const SUFFIXES = [
  'Close', 'Street', 'Road', 'Lane', 'Way', 'Drive', 'Place', 'Gardens',
  'Terrace', 'Court', 'Square', 'Allee',
]
const CITIES = [
  { city: 'Paris', country: 'FR', lat: 48.8566, lng: 2.3522 },
  { city: 'Lyon', country: 'FR', lat: 45.7640, lng: 4.8357 },
  { city: 'Marseille', country: 'FR', lat: 43.2965, lng: 5.3698 },
  { city: 'Elgin', country: 'GB', lat: 57.6494, lng: -3.3189 },
  { city: 'London', country: 'GB', lat: 51.5074, lng: -0.1278 },
  { city: 'Edinburgh', country: 'GB', lat: 55.9533, lng: -3.1883 },
  { city: 'Aarhus', country: 'DK', lat: 56.1629, lng: 10.2039 },
  { city: 'Copenhagen', country: 'DK', lat: 55.6761, lng: 12.5683 },
  { city: 'Berlin', country: 'DE', lat: 52.5200, lng: 13.4050 },
  { city: 'Austin', country: 'US', lat: 30.2672, lng: -97.7431 },
]

interface StreetDoc {
  id: string
  name: string
  city: string
  country: string
  importance: number
  lat: number
  lng: number
}

function toZigTypesenseJson(doc: StreetDoc): string {
  return JSON.stringify({
    id: doc.id,
    name: doc.name,
    city: doc.city,
    country: doc.country,
    importance: doc.importance,
    location: [doc.lat, doc.lng],
  })
}

function toMeiliJson(doc: StreetDoc): string {
  return JSON.stringify({
    id: doc.id,
    name: doc.name,
    city: doc.city,
    country: doc.country,
    importance: doc.importance,
    _geo: { lat: doc.lat, lng: doc.lng },
  })
}

function buildCorpus(count: number): { docs: StreetDoc[], ndjson: string[], meiliNdjson: string[] } {
  const docs: StreetDoc[] = new Array(count)
  const ndjson: string[] = new Array(count)
  const meiliNdjson: string[] = new Array(count)

  const seeded: StreetDoc[] = [
    { id: '1', name: 'Hopeman Close', city: 'Elgin', country: 'GB', importance: 980, lat: 57.6494, lng: -3.3189 },
    { id: '2', name: 'Hopeman Crescent', city: 'Elgin', country: 'GB', importance: 820, lat: 57.6512, lng: -3.3145 },
    { id: '3', name: 'Rue de Rivoli', city: 'Paris', country: 'FR', importance: 990, lat: 48.8566, lng: 2.3522 },
    { id: '4', name: 'Kongens Nytorv', city: 'Copenhagen', country: 'DK', importance: 970, lat: 55.6805, lng: 12.5858 },
    { id: '5', name: 'Friedrichstrasse', city: 'Berlin', country: 'DE', importance: 960, lat: 52.5200, lng: 13.3889 },
  ]
  for (let i = 0; i < seeded.length && i < count; i++) {
    docs[i] = seeded[i]!
    ndjson[i] = toZigTypesenseJson(seeded[i]!)
    meiliNdjson[i] = toMeiliJson(seeded[i]!)
  }

  let seed = 0x12345678
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed
  }
  for (let i = seeded.length; i < count; i++) {
    const r1 = next()
    const r2 = next()
    const r3 = next()
    const r4 = next()
    // Ensure ~12.5% of corpus contains "Rue" to stress common-word posting lists
    const prefix = (i % 8 === 0) ? 'Rue de' : PREFIXES[r1 % PREFIXES.length]!
    const stem = MID_WORDS[r2 % MID_WORDS.length]!
    const end = COMPOUND_ENDS[(r2 >>> 8) % COMPOUND_ENDS.length]!
    const mid = end ? `${stem}${end}` : stem
    const suffix = SUFFIXES[(r2 >>> 16) % SUFFIXES.length]!
    const loc = CITIES[r3 % CITIES.length]!
    const dist = DISTRICTS[r4 % DISTRICTS.length]!
    const zone = ((r4 >>> 8) % 900) + 100
    // Spread coordinates within ~22 km of the city center
    const dLat = (((r1 >>> 16) % 4000) - 2000) / 10000
    const dLng = (((r3 >>> 16) % 4000) - 2000) / 10000
    const doc: StreetDoc = {
      id: String(i + 1),
      name: `${prefix} ${mid} ${suffix}`,
      city: `${loc.city} ${dist}${zone}`,
      country: loc.country,
      importance: (r3 % 1000) + 1,
      lat: Number((loc.lat + dLat).toFixed(5)),
      lng: Number((loc.lng + dLng).toFixed(5)),
    }
    docs[i] = doc
    ndjson[i] = toZigTypesenseJson(doc)
    meiliNdjson[i] = toMeiliJson(doc)
  }
  return { docs, ndjson, meiliNdjson }
}

// ---- Corpus sources: in-memory (synthetic) or streamed from disk (--dataset) ----

interface Corpus {
  length: number
  /** Bulk payloads of `size` documents: NDJSON lines, or a JSON array with `'array'`. */
  batches: (size: number, format?: 'ndjson' | 'array') => AsyncGenerator<string>
}

function joinBatch(lines: string[], format: 'ndjson' | 'array'): string {
  return format === 'array' ? `[${lines.join(',')}]` : `${lines.join('\n')}\n`
}

function memoryCorpus(lines: string[]): Corpus {
  return {
    length: lines.length,
    async* batches(size, format = 'ndjson') {
      for (let i = 0; i < lines.length; i += size) yield joinBatch(lines.slice(i, i + size), format)
    },
  }
}

/** Streams an NDJSON file in batches, so a 15M-document corpus never sits in the client's heap. */
function fileCorpus(path: string, length: number): Corpus {
  return {
    length,
    async* batches(size, format = 'ndjson') {
      const decoder = new TextDecoder()
      let rest = ''
      let batch: string[] = []
      let sent = 0
      const every = 1_000_000
      enterPhase('import')
      for await (const chunk of Bun.file(path).stream()) {
        const lines = (rest + decoder.decode(chunk, { stream: true })).split('\n')
        rest = lines.pop() ?? ''
        for (const line of lines) {
          if (!line) continue
          batch.push(line)
          if (batch.length >= size) {
            yield joinBatch(batch, format)
            sent += batch.length
            if (sent % every < size) enterPhase(`import ${sent.toLocaleString()}/${length.toLocaleString()}`)
            batch = []
          }
        }
      }
      rest += decoder.decode()
      if (rest) batch.push(rest)
      if (batch.length) yield joinBatch(batch, format)
    },
  }
}

/** Street names the targeted queries expect to find, keyed by the query that checks for them. */
const DATASET_TARGETS: Record<string, { name: string, country: string }> = {
  exact: { name: 'hopeman close', country: 'GB' },
  prefix: { name: 'hopeman close', country: 'GB' },
  one_letter_last: { name: 'hopeman close', country: 'GB' },
  typo_1: { name: 'hopeman close', country: 'GB' },
  typo_2: { name: 'friedrichstrasse', country: 'DE' },
}

function foldName(name: string): string {
  return name.toLowerCase().replace(/ß/g, 'ss').normalize('NFD').replace(/[\u0300-\u036F]/g, '').trim()
}

interface DatasetCorpus {
  sample: StreetDoc[]
  ndjson: Corpus
  meiliNdjson: Corpus
  expectedIds: Record<string, string | undefined>
  stats: { files: string[], read: number, documents: number, duplicates: number, skipped: number }
}

/**
 * Converts MapsHQ release street files (`streets-*.jsonl`, one street per line:
 * id, d_street, d_locality, country, importance, location [lat, lng]) into the
 * benchmark's schema, written once to temporary NDJSON files that each engine
 * then streams. Duplicate ids and rows without a name or location are dropped.
 */
async function loadDataset(args: Args): Promise<DatasetCorpus> {
  const dir = mkdtempSync(join(tmpdir(), 'bench-dataset-'))
  activeTempDirs.add(dir)
  const needsMeili = args.engines.some(e => e.includes('meilisearch'))
  const zigPath = join(dir, 'streets.ndjson')
  const meiliPath = join(dir, 'streets-meili.ndjson')
  const zigOut = Bun.file(zigPath).writer({ highWaterMark: 1 << 20 })
  const meiliOut = needsMeili ? Bun.file(meiliPath).writer({ highWaterMark: 1 << 20 }) : null

  const seen = new Set<string>()
  const sampleSize = 50_000
  const sample: StreetDoc[] = []
  const best: Record<string, { id: string, importance: number } | undefined> = {}
  const stats = { files: args.dataset.map(f => f.split('/').pop()!), read: 0, documents: 0, duplicates: 0, skipped: 0 }
  let seed = 0x0dd5ea5e
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed
  }

  const take = (line: string): boolean => {
    if (!line) return true
    stats.read++
    let rec: any
    try {
      rec = JSON.parse(line)
    }
    catch {
      stats.skipped++
      return true
    }
    const id = rec.id == null ? '' : String(rec.id)
    const name = String(rec.d_street ?? rec.name ?? '')
    const loc = rec.location
    if (!id || !name || !Array.isArray(loc) || loc.length < 2 || !Number.isFinite(loc[0]) || !Number.isFinite(loc[1])) {
      stats.skipped++
      return true
    }
    if (seen.has(id)) {
      stats.duplicates++
      return true
    }
    seen.add(id)
    const doc: StreetDoc = {
      id,
      name,
      city: String(rec.d_locality ?? (Array.isArray(rec.locality) ? rec.locality[0] : '') ?? ''),
      country: String(rec.country ?? ''),
      importance: Math.max(0, Math.round(Number(rec.importance) || 0)),
      lat: Number(loc[0]),
      lng: Number(loc[1]),
    }
    zigOut.write(`${toZigTypesenseJson(doc)}\n`)
    meiliOut?.write(`${toMeiliJson(doc)}\n`)
    stats.documents++

    // Deterministic reservoir sample for the mixed workload.
    if (sample.length < sampleSize) sample.push(doc)
    else {
      const j = next() % stats.documents
      if (j < sampleSize) sample[j] = doc
    }
    // MapsHQ's `name` is the abbreviated search form ("hopeman ave"); match the display name and the expansions.
    const names = [name, ...(Array.isArray(rec.name_alt) ? rec.name_alt : [])].map(n => foldName(String(n)))
    for (const [queryId, target] of Object.entries(DATASET_TARGETS)) {
      if (doc.country === target.country && names.includes(target.name) && (!best[queryId] || doc.importance > best[queryId]!.importance))
        best[queryId] = { id, importance: doc.importance }
    }
    return !(args.datasetLimit && stats.documents >= args.datasetLimit)
  }

  outer: for (const file of args.dataset) {
    if (!existsSync(file)) throw new Error(`Dataset file not found: ${file}`)
    const decoder = new TextDecoder()
    let rest = ''
    for await (const chunk of Bun.file(file).stream()) {
      const lines = (rest + decoder.decode(chunk, { stream: true })).split('\n')
      rest = lines.pop() ?? ''
      for (const line of lines) {
        if (!take(line)) break outer
      }
    }
    rest += decoder.decode()
    if (rest && !take(rest)) break
  }
  await zigOut.end()
  await meiliOut?.end()
  seen.clear()

  const expectedIds: Record<string, string | undefined> = {}
  for (const queryId of Object.keys(DATASET_TARGETS)) expectedIds[queryId] = best[queryId]?.id
  console.error(`[bench] Dataset: ${stats.documents.toLocaleString()} documents from ${stats.read.toLocaleString()} rows (${stats.duplicates.toLocaleString()} duplicate ids, ${stats.skipped.toLocaleString()} without name/location dropped)`)
  return {
    sample,
    ndjson: fileCorpus(zigPath, stats.documents),
    meiliNdjson: needsMeili ? fileCorpus(meiliPath, stats.documents) : memoryCorpus([]),
    expectedIds,
    stats,
  }
}

// ---- Query definitions ----

interface QuerySpec {
  id: string
  label: string
  q: string
  countryFilter?: string
  notCountryFilter?: string
  minImportance?: number
  maxImportance?: number
  sortImportanceDesc?: boolean
  facetColumns?: string[]
  geoRadius?: { lat: number, lng: number, metres: number }
  geoSort?: { lat: number, lng: number }
  offset?: number
  expectedId?: string
}

const TARGETED_QUERIES: QuerySpec[] = [
  { id: 'exact', label: 'Exact phrase ("hopeman close")', q: 'hopeman close', expectedId: '1' },
  { id: 'prefix', label: 'Prefix ("hopeman")', q: 'hopeman', expectedId: '1' },
  { id: 'one_letter', label: 'One-letter prefix ("r")', q: 'r' },
  { id: 'two_letter', label: 'Two-letter prefix ("ru")', q: 'ru' },
  { id: 'one_letter_last', label: 'Rare word + trailing letter ("hopeman c")', q: 'hopeman c', expectedId: '1' },
  { id: 'common_trailing', label: 'Common word + trailing letter ("rue d")', q: 'rue d' },
  { id: 'common_word', label: 'Common word (~12.5% of corpus: "rue")', q: 'rue' },
  { id: 'common_two', label: 'Two common words ("rue street")', q: 'rue street' },
  { id: 'typo_1', label: '1-typo multi-word ("hopman clse")', q: 'hopman clse', expectedId: '1' },
  { id: 'typo_2', label: '2-typo long word ("friedrychstrasze")', q: 'friedrychstrasze', expectedId: '5' },
  { id: 'filtered', label: 'Equality filter ("rue", country = FR)', q: 'rue', countryFilter: 'FR' },
  { id: 'range_filter', label: 'Numeric range ("rue", importance 500..800)', q: 'rue', minImportance: 500, maxImportance: 800 },
  { id: 'negation_filter', label: 'Negation filter ("rue", country != FR)', q: 'rue', notCountryFilter: 'FR' },
  { id: 'sorted', label: 'Sorted ("rue", importance desc)', q: 'rue', sortImportanceDesc: true },
  { id: 'faceted_low', label: 'Facet low-card ("rue", country: 5 vals)', q: 'rue', facetColumns: ['country'] },
  { id: 'faceted_high', label: 'Facet high-card ("hopeman", city: ~36k vals)', q: 'hopeman', facetColumns: ['city'] },
  { id: 'geo_radius', label: 'Geo radius (15 km around Paris)', q: '', geoRadius: { lat: 48.8566, lng: 2.3522, metres: 15_000 } },
  { id: 'geo_sort', label: 'Geo distance sort (nearest to Copenhagen)', q: '', geoSort: { lat: 55.6761, lng: 12.5683 } },
  { id: 'deep_page', label: 'Deep pagination ("rue", offset=200)', q: 'rue', offset: 200 },
]

/** What the current engine is doing, logged on long dataset runs and named when an engine fails. */
let currentPhase = ''

function enterPhase(name: string) {
  currentPhase = name
  if (datasetMode) console.error(`[bench]   ${new Date().toISOString()} ${name}`)
}

/** The targeted queries for this run: the synthetic set, or one checked against a real dataset. */
let targetedQueries: QuerySpec[] = TARGETED_QUERIES
let datasetMode = false
/** Maps the synthetic 1..1000 importance scale onto the dataset's (its 99th percentile becomes 1000). */
let importanceScale = 1

function scaleImportance(value: number | undefined): number | undefined {
  return value === undefined ? undefined : Math.round(value * importanceScale)
}

function importanceScaleOf(docs: StreetDoc[]): number {
  const sorted = docs.map(d => d.importance).sort((a, b) => a - b)
  const p99 = sorted[Math.floor(sorted.length * 0.99)] ?? 1000
  return Math.max(1, p99) / 1000
}

const DATASET_LABELS: Record<string, string> = {
  one_letter_last: 'Rare word + trailing letter ("hopeman c")',
  common_word: 'Common word ("rue")',
  faceted_low: 'Facet low-card ("rue", country)',
  faceted_high: 'Facet high-card ("hopeman", city)',
}

function datasetQueries(expectedIds: Record<string, string | undefined>): QuerySpec[] {
  return TARGETED_QUERIES.map((tc) => {
    const { expectedId: _synthetic, ...rest } = tc
    const expectedId = expectedIds[tc.id]
    const label = DATASET_LABELS[tc.id] ?? (tc.minImportance !== undefined
      ? `Numeric range ("rue", importance ${scaleImportance(tc.minImportance)}..${scaleImportance(tc.maxImportance)})`
      : tc.label)
    return {
      ...rest,
      label,
      minImportance: scaleImportance(tc.minImportance),
      maxImportance: scaleImportance(tc.maxImportance),
      ...(expectedId ? { expectedId } : {}),
    }
  })
}

function buildMixedQueries(count: number, docs: StreetDoc[]): QuerySpec[] {
  const queries: QuerySpec[] = []
  let seed = 0x51a7beef
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
    return seed
  }
  for (let i = 0; i < count; i++) {
    const r1 = next()
    const r2 = next()
    const doc = docs[5 + (r1 % (docs.length - 5))]!
    const parts = doc.name.toLowerCase().split(/\s+/)
    const suf = parts[parts.length - 1]!
    const mid = parts[parts.length - 2] ?? parts[0]!
    const cityWord = doc.city.toLowerCase().split(/\s+/)[0]!
    const kind = i % 10

    if (kind === 0) {
      queries.push({ id: `m${i}`, label: 'mixed-exact', q: `${mid} ${suf}` })
    }
    else if (kind === 1) {
      queries.push({ id: `m${i}`, label: 'mixed-prefix', q: mid.slice(0, Math.min(mid.length, 5)) })
    }
    else if (kind === 2) {
      queries.push({ id: `m${i}`, label: 'mixed-instant', q: `${mid} ${suf[0]}` })
    }
    else if (kind === 3) {
      const typo = mid.length >= 6 ? `${mid.slice(0, 2)}${mid.slice(3)}` : mid
      queries.push({ id: `m${i}`, label: 'mixed-typo', q: typo })
    }
    else if (kind === 4) {
      queries.push({ id: `m${i}`, label: 'mixed-filter', q: mid, countryFilter: doc.country })
    }
    else if (kind === 5) {
      queries.push({ id: `m${i}`, label: 'mixed-range', q: 'rue', minImportance: scaleImportance(500 + (r2 % 350)), maxImportance: scaleImportance(950) })
    }
    else if (kind === 6) {
      queries.push({ id: `m${i}`, label: 'mixed-sort', q: mid.slice(0, Math.min(mid.length, 6)), sortImportanceDesc: true })
    }
    else if (kind === 7) {
      queries.push({ id: `m${i}`, label: 'mixed-facet', q: `${mid} ${cityWord}`, facetColumns: ['country'] })
    }
    else if (kind === 8) {
      const c = CITIES[r2 % CITIES.length]!
      queries.push({ id: `m${i}`, label: 'mixed-geo-radius', q: '', geoRadius: { lat: c.lat, lng: c.lng, metres: 10_000 } })
    }
    else {
      queries.push({ id: `m${i}`, label: 'mixed-common-trailing', q: `rue ${suf[0]}` })
    }
  }
  return queries
}

// ---- System helpers ----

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
  if (!existsSync(root)) return 0
  let total = 0
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const full = join(root, entry.name)
    if (entry.isDirectory()) total += dirSizeBytes(full)
    else total += statSync(full).size
  }
  return total
}

function resolveRealBinary(binPath: string): string {
  if (!binPath || !existsSync(binPath)) return binPath
  const real = realpathSync(binPath)
  const st = statSync(real)
  if (st.size < 4096) {
    try {
      const content = readFileSync(real, 'utf8')
      const match = content.match(/exec\s+"\$d\/([^"]+)"/)
      if (match?.[1]) {
        const target = resolve(dirname(real), match[1])
        if (existsSync(target)) return realpathSync(target)
      }
    }
    catch {}
  }
  return real
}

function binarySizeBytes(binPath: string): number {
  const real = resolveRealBinary(binPath)
  if (!real || !existsSync(real)) return 0
  return statSync(real).size
}

function processRssBytes(pid: number): number {
  const out = Bun.spawnSync(['ps', '-o', 'rss=', '-p', String(pid)])
  const kb = Number.parseInt(out.stdout.toString().trim(), 10)
  return Number.isFinite(kb) ? kb * 1024 : 0
}

/** Peak resident set (VmHWM) on Linux; 0 where /proc is unavailable. */
function processPeakRssBytes(pid: number): number {
  try {
    const m = /^VmHWM:\s+(\d+) kB/m.exec(readFileSync(`/proc/${pid}/status`, 'utf8'))
    return m ? Number(m[1]) * 1024 : 0
  }
  catch {
    return 0
  }
}

function percentile(sorted: number[], p: number): number {
  if (!sorted.length) return 0
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1))
  return Number(sorted[idx]!.toFixed(3))
}

function spawnDetached(cmd: string, argv: string[], env?: Record<string, string | undefined>): ChildProcess {
  const proc = spawn(cmd, argv, {
    detached: true,
    // Nothing reads the engines' output: a pipe would fill (Typesense logs every import batch)
    // and block the engine's logging thread, which stalls its HTTP responses mid-run.
    stdio: 'ignore',
    env: env ?? process.env,
  })
  if (proc.pid) activeChildren.add(proc.pid)
  return proc
}

async function stopProcess(proc: ChildProcess | null, dir: string | null) {
  if (proc?.pid) {
    killProcessGroup(proc.pid)
    await new Promise<void>((done) => {
      if (proc.exitCode !== null || proc.signalCode !== null) return done()
      const timer = setTimeout(done, 2000)
      proc.once('exit', () => {
        clearTimeout(timer)
        done()
      })
    })
  }
  if (dir) {
    try {
      rmSync(dir, { recursive: true, force: true })
    }
    catch {}
    activeTempDirs.delete(dir)
  }
}

async function waitForHealth(url: string, timeoutMs = 30_000): Promise<number> {
  const t0 = performance.now()
  const deadline = t0 + timeoutMs
  while (performance.now() < deadline) {
    try {
      const res = await fetch(url)
      if (res.ok) return Number((performance.now() - t0).toFixed(1))
    }
    catch {}
    await Bun.sleep(15)
  }
  throw new Error(`Server did not become healthy at ${url} within ${timeoutMs}ms`)
}

// ---- Common benchmark runner ----

interface QueryMetrics {
  label: string
  found: number
  verified: boolean
  p50Ms: number
  p95Ms: number
  p99Ms: number
  maxMs: number
  qps: number
}

interface ConcurrentMetrics {
  concurrency: number
  requests: number
  qps: number
  p50Ms: number
  p95Ms: number
  p99Ms: number
}

interface LiveWriteMetrics {
  writes: number
  p50Ms: number
  p95Ms: number
}

interface EngineResult {
  engine: string
  version: string
  api: string
  docs: number
  binaryBytes: number
  startupMs: number
  importTimeMs: number
  importDocsPerSec: number
  rssAfterImportBytes: number
  rssAfterQueriesBytes: number
  peakRssBytes: number
  diskBytes: number
  queries: Record<string, QueryMetrics>
  mixed: QueryMetrics
  concurrent: ConcurrentMetrics
  liveUpsert: LiveWriteMetrics | null
}

type SearchFn = (spec: QuerySpec) => Promise<{ found: number, hitIds: string[] }>
type UpsertFn = (doc: StreetDoc) => Promise<void>

async function runQueryBenchmarks(
  args: Args,
  mixedQueries: QuerySpec[],
  search: SearchFn,
  upsert?: UpsertFn,
): Promise<{
  queries: Record<string, QueryMetrics>
  mixed: QueryMetrics
  concurrent: ConcurrentMetrics
  liveUpsert: LiveWriteMetrics | null
}> {
  const queries: Record<string, QueryMetrics> = {}

  for (const tc of targetedQueries) {
    enterPhase(`query ${tc.id}`)
    let found = 0
    let verified = true
    for (let w = 0; w < 5; w++) {
      const res = await search(tc)
      found = res.found
      if (tc.expectedId && !res.hitIds.includes(tc.expectedId)) verified = false
      if (res.found === 0 || res.hitIds.length === 0) verified = false
    }
    if (!verified) {
      // A synthetic corpus is built to answer every query; a real one may not, so record it instead.
      if (!datasetMode) throw new Error(`Query verification failed for "${tc.id}" (q="${tc.q}", found=${found})`)
      console.error(`[bench] Query "${tc.id}" (q="${tc.q}") not verified on the dataset (found=${found})`)
    }

    const samples: number[] = []
    const wallStart = performance.now()
    for (let i = 0; i < args.iters; i++) {
      const t0 = performance.now()
      await search(tc)
      samples.push(performance.now() - t0)
    }
    const wallMs = performance.now() - wallStart
    samples.sort((a, b) => a - b)

    queries[tc.id] = {
      label: tc.label,
      found,
      verified,
      p50Ms: percentile(samples, 50),
      p95Ms: percentile(samples, 95),
      p99Ms: percentile(samples, 99),
      maxMs: percentile(samples, 100),
      qps: Math.round((args.iters / wallMs) * 1000),
    }
  }

  // Diverse uncached mixed workload (sequential)
  enterPhase('mixed workload')
  for (let w = 0; w < Math.min(20, mixedQueries.length); w++) {
    await search(mixedQueries[w]!)
  }
  const mixedSamples: number[] = []
  let mixedNonEmpty = 0
  const mixedStart = performance.now()
  for (const mq of mixedQueries) {
    const t0 = performance.now()
    const res = await search(mq)
    mixedSamples.push(performance.now() - t0)
    if (res.found > 0) mixedNonEmpty++
  }
  const mixedWallMs = performance.now() - mixedStart
  mixedSamples.sort((a, b) => a - b)

  const mixed: QueryMetrics = {
    label: `Mixed workload (${mixedQueries.length} distinct queries)`,
    found: mixedNonEmpty,
    verified: mixedNonEmpty > mixedQueries.length * 0.9,
    p50Ms: percentile(mixedSamples, 50),
    p95Ms: percentile(mixedSamples, 95),
    p99Ms: percentile(mixedSamples, 99),
    maxMs: percentile(mixedSamples, 100),
    qps: Math.round((mixedQueries.length / mixedWallMs) * 1000),
  }

  // Concurrent throughput workload
  enterPhase('concurrent workload')
  const concSamples: number[] = []
  let nextIdx = 0
  const concStart = performance.now()
  const workers = Array.from({ length: args.concurrency }, async () => {
    while (true) {
      const idx = nextIdx++
      if (idx >= args.concurrentRequests) break
      const mq = mixedQueries[idx % mixedQueries.length]!
      const t0 = performance.now()
      await search(mq)
      concSamples.push(performance.now() - t0)
    }
  })
  await Promise.all(workers)
  const concWallMs = performance.now() - concStart
  concSamples.sort((a, b) => a - b)

  const concurrent: ConcurrentMetrics = {
    concurrency: args.concurrency,
    requests: args.concurrentRequests,
    qps: Math.round((args.concurrentRequests / concWallMs) * 1000),
    p50Ms: percentile(concSamples, 50),
    p95Ms: percentile(concSamples, 95),
    p99Ms: percentile(concSamples, 99),
  }

  // Live single-doc upsert + immediate visibility latency
  enterPhase('live upserts')
  let liveUpsert: LiveWriteMetrics | null = null
  if (upsert && args.liveUpserts > 0) {
    const writeSamples: number[] = []
    for (let i = 0; i < args.liveUpserts; i++) {
      const token = `liveupsert${i}z`
      const doc: StreetDoc = {
        id: String(args.docs + 1000 + i),
        name: `Rue ${token} Lane`,
        city: 'Paris Centre100',
        country: 'FR',
        importance: 777,
        lat: 48.8566,
        lng: 2.3522,
      }
      const t0 = performance.now()
      await upsert(doc)
      writeSamples.push(performance.now() - t0)
      if (i === args.liveUpserts - 1) {
        const check = await search({ id: 'live-verify', label: 'live-verify', q: token })
        if (!check.hitIds.includes(doc.id)) {
          throw new Error(`Live upsert verification failed for ${doc.id}`)
        }
      }
    }
    writeSamples.sort((a, b) => a - b)
    liveUpsert = {
      writes: args.liveUpserts,
      p50Ms: percentile(writeSamples, 50),
      p95Ms: percentile(writeSamples, 95),
    }
  }

  return { queries, mixed, concurrent, liveUpsert }
}

// ---- Engine 1: zig-search (native HTTP API) ----

async function benchZigSearch(args: Args, ndjson: Corpus, mixedQueries: QuerySpec[]): Promise<EngineResult> {
  if (!existsSync(args.bin)) {
    throw new Error(`zig-search binary not found at ${args.bin}. Run: zig build -j1 -Doptimize=fast`)
  }
  const verOut = Bun.spawnSync([args.bin, 'version']).stdout.toString().trim().split('\n')[0] ?? 'zig-search'
  const version = verOut.replace(/^zig-search\s+/, '') || '0.1.1'

  const dir = mkdtempSync(join(tmpdir(), 'bench-zig-search-'))
  activeTempDirs.add(dir)
  const port = await findFreePort()
  const adminKey = 'h2h-bench-zig-search-root-key-01'
  const url = `http://127.0.0.1:${port}`

  const argv = [
    'serve', dir,
    '--host', '127.0.0.1',
    '--port', String(port),
    '--threads', String(args.threads),
    '--cache-mb', '0',
  ]
  if (args.noSync) argv.push('--no-sync')

  const proc = spawnDetached(args.bin, argv, { ...process.env, ZIG_SEARCH_ADMIN_KEY: adminKey })

  try {
    const startupMs = await waitForHealth(`${url}/health`)
    const headers = { Authorization: `Bearer ${adminKey}`, 'Content-Type': 'application/json' }

    const colRes = await fetch(`${url}/v1/collections/streets`, {
      method: 'PUT',
      headers,
      body: JSON.stringify({
        fields: ['name', 'city'],
        columns: [
          { name: 'country', type: 'keyword' },
          { name: 'city', type: 'keyword' },
          { name: 'importance', type: 'int' },
          { name: 'location', type: 'geo' },
        ],
      }),
    })
    if (!colRes.ok) throw new Error(`zig-search create collection failed: ${await colRes.text()}`)

    const importStart = performance.now()
    for await (const payload of ndjson.batches(args.batchSize)) {
      const r = await fetch(`${url}/v1/collections/streets/documents`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${adminKey}`, 'Content-Type': 'application/x-ndjson' },
        body: payload,
      })
      if (!r.ok) throw new Error(`zig-search import batch failed: ${await r.text()}`)
      await r.text()
    }
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((ndjson.length / importTimeMs) * 1000)

    const statsRes = await fetch(`${url}/v1/collections/streets`, { headers })
    const statsJson = statsRes.ok ? await statsRes.json() as any : {}
    const indexedDocs = Number(statsJson.documents ?? 0)
    if (indexedDocs !== ndjson.length) {
      throw new Error(`zig-search indexed ${indexedDocs} docs, expected ${ndjson.length}`)
    }
    // Wait for background segment merges to settle (2 stable readings; max 3s, or 120s on a real dataset) before recording disk/RSS.
    let prevSegs = -1
    let stableReads = 0
    const settleDeadline = performance.now() + (datasetMode ? 120_000 : 3000)
    while (performance.now() < settleDeadline) {
      const sr = await fetch(`${url}/v1/collections/streets`, { headers })
      const sj = sr.ok ? await sr.json() as any : {}
      const segs = Number(sj.segments ?? 0)
      if (segs === prevSegs) {
        stableReads += 1
        if (stableReads >= 2) break
      }
      else {
        prevSegs = segs
        stableReads = 0
      }
      await Bun.sleep(datasetMode ? 2000 : 150)
    }

    const rssAfterImportBytes = processRssBytes(proc.pid!)
    const diskBytes = dirSizeBytes(dir)

    const { queries, mixed, concurrent, liveUpsert } = await runQueryBenchmarks(
      args,
      mixedQueries,
      async (spec) => {
        const filterParts: string[] = []
        if (spec.countryFilter) filterParts.push(`country = ${spec.countryFilter}`)
        if (spec.notCountryFilter) filterParts.push(`country != ${spec.notCountryFilter}`)
        if (spec.minImportance !== undefined) filterParts.push(`importance >= ${spec.minImportance}`)
        if (spec.maxImportance !== undefined) filterParts.push(`importance <= ${spec.maxImportance}`)
        if (spec.geoRadius) {
          filterParts.push(`geo_radius(location, ${spec.geoRadius.lat}, ${spec.geoRadius.lng}, ${spec.geoRadius.metres})`)
        }

        const body: Record<string, unknown> = {
          q: spec.q,
          limit: 10,
          offset: spec.offset ?? 0,
          typos: 2,
          count: args.exactCount,
        }
        if (filterParts.length > 0) body.filter = filterParts.join(' AND ')
        if (spec.sortImportanceDesc) body.sort = '-importance'
        else if (spec.geoSort) body.sort = `location@${spec.geoSort.lat}:${spec.geoSort.lng}`
        if (spec.facetColumns?.length) body.facets = spec.facetColumns.join(',')

        const r = await fetch(`${url}/v1/collections/streets/search`, {
          method: 'POST',
          headers,
          body: JSON.stringify(body),
        })
        if (!r.ok) throw new Error(`zig-search query failed (${r.status}): ${await r.text()}`)
        const json = await r.json() as any
        return {
          found: Number(json.found ?? 0),
          hitIds: (json.hits ?? []).map((h: any) => String(h.document?.id ?? '')),
        }
      },
      async (doc) => {
        const r = await fetch(`${url}/v1/collections/streets/documents`, {
          method: 'POST',
          headers: { Authorization: `Bearer ${adminKey}`, 'Content-Type': 'application/x-ndjson' },
          body: `${toZigTypesenseJson(doc)}\n`,
        })
        if (!r.ok) throw new Error(`zig-search upsert failed: ${await r.text()}`)
        await r.text()
      },
    )

    const rssAfterQueriesBytes = processRssBytes(proc.pid!)

    const peakRssBytes = processPeakRssBytes(proc.pid!)

    return {
      engine: 'zig-search',
      version,
      api: args.noSync ? 'native HTTP (--no-sync, uncached)' : 'native HTTP (durable sync, uncached)',
      docs: ndjson.length,
      binaryBytes: binarySizeBytes(args.bin),
      startupMs,
      importTimeMs,
      importDocsPerSec,
      rssAfterImportBytes,
      rssAfterQueriesBytes,
      peakRssBytes,
      diskBytes,
      queries,
      mixed,
      concurrent,
      liveUpsert,
    }
  }
  finally {
    await stopProcess(proc, dir)
  }
}

// ---- Engine 2: Typesense ----

async function benchTypesense(args: Args, ndjson: Corpus, mixedQueries: QuerySpec[]): Promise<EngineResult> {
  const external = Boolean(args.typesenseUrl)
  let proc: ChildProcess | null = null
  let dir: string | null = null
  let url = args.typesenseUrl
  let apiKey = args.typesenseKey || 'h2h-bench-typesense-api-key-01'
  let startupMs = 0
  let binaryBytes = 0

  if (!external) {
    if (!args.typesenseBin || !existsSync(args.typesenseBin)) {
      throw new Error('typesense-server binary not found. Pass --typesense-bin or --typesense-url.')
    }
    binaryBytes = binarySizeBytes(args.typesenseBin)
    dir = mkdtempSync(join(tmpdir(), 'bench-typesense-'))
    activeTempDirs.add(dir)
    const port = await findFreePort()
    const peeringPort = await findFreePort()
    url = `http://127.0.0.1:${port}`

    proc = spawnDetached(args.typesenseBin, [
      '--data-dir', dir,
      '--api-key', apiKey,
      '--api-address', '127.0.0.1',
      '--api-port', String(port),
      '--peering-address', '127.0.0.1',
      '--peering-port', String(peeringPort),
      '--thread-pool-size', String(args.threads),
      '--cache-num-entries', '0',
      '--enable-search-analytics=false',
    ])
  }

  const colName = `streets_${Date.now().toString(36)}`

  try {
    startupMs = await waitForHealth(`${url}/health`)
    const headers = { 'X-TYPESENSE-API-KEY': apiKey, 'Content-Type': 'application/json' }

    const debugRes = await fetch(`${url}/debug`, { headers })
    const debugJson = debugRes.ok ? await debugRes.json() as any : {}
    const version = String(debugJson.version ?? 'unknown')

    const colRes = await fetch(`${url}/collections`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        name: colName,
        fields: [
          { name: 'name', type: 'string' },
          { name: 'city', type: 'string', facet: true },
          { name: 'country', type: 'string', facet: true },
          { name: 'importance', type: 'int32', sort: true },
          { name: 'location', type: 'geopoint' },
        ],
      }),
    })
    if (!colRes.ok) throw new Error(`Typesense create collection failed: ${await colRes.text()}`)

    const importStart = performance.now()
    for await (const payload of ndjson.batches(args.batchSize)) {
      const r = await fetch(`${url}/collections/${colName}/documents/import?action=create`, {
        method: 'POST',
        headers: { 'X-TYPESENSE-API-KEY': apiKey, 'Content-Type': 'text/plain' },
        body: payload,
      })
      if (!r.ok) throw new Error(`Typesense import failed: ${await r.text()}`)
      const respText = await r.text()
      if (respText.includes('"success":false')) {
        throw new Error(`Typesense import had failed rows: ${respText.slice(0, 300)}`)
      }
    }
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((ndjson.length / importTimeMs) * 1000)

    const colInfoRes = await fetch(`${url}/collections/${colName}`, { headers })
    const colInfoJson = colInfoRes.ok ? await colInfoRes.json() as any : {}
    const indexedDocs = Number(colInfoJson.num_documents ?? 0)
    if (indexedDocs !== ndjson.length) {
      throw new Error(`Typesense indexed ${indexedDocs} docs, expected ${ndjson.length}`)
    }
    await Bun.sleep(300)

    const rssAfterImportBytes = proc?.pid ? processRssBytes(proc.pid) : 0
    const diskBytes = dir ? dirSizeBytes(dir) : 0

    const { queries, mixed, concurrent, liveUpsert } = await runQueryBenchmarks(
      args,
      mixedQueries,
      async (spec) => {
        const params = new URLSearchParams({
          q: spec.q || '*',
          query_by: 'name,city',
          per_page: '10',
          page: String(Math.floor((spec.offset ?? 0) / 10) + 1),
          num_typos: '2',
          use_cache: 'false',
        })
        const filterParts: string[] = []
        if (spec.countryFilter) filterParts.push(`country:=${spec.countryFilter}`)
        if (spec.notCountryFilter) filterParts.push(`country:!=${spec.notCountryFilter}`)
        if (spec.minImportance !== undefined) filterParts.push(`importance:>=${spec.minImportance}`)
        if (spec.maxImportance !== undefined) filterParts.push(`importance:<=${spec.maxImportance}`)
        if (spec.geoRadius) {
          const km = Number((spec.geoRadius.metres / 1000).toFixed(3))
          filterParts.push(`location:(${spec.geoRadius.lat}, ${spec.geoRadius.lng}, ${km} km)`)
        }
        if (filterParts.length > 0) params.set('filter_by', filterParts.join(' && '))
        if (spec.sortImportanceDesc) params.set('sort_by', 'importance:desc')
        else if (spec.geoSort) params.set('sort_by', `location(${spec.geoSort.lat}, ${spec.geoSort.lng}):asc`)
        if (spec.facetColumns?.length) params.set('facet_by', spec.facetColumns.join(','))

        const r = await fetch(`${url}/collections/${colName}/documents/search?${params.toString()}`, {
          headers: { 'X-TYPESENSE-API-KEY': apiKey },
        })
        if (!r.ok) throw new Error(`Typesense query failed (${r.status}): ${await r.text()}`)
        const json = await r.json() as any
        return {
          found: Number(json.found ?? 0),
          hitIds: (json.hits ?? []).map((h: any) => String(h.document?.id ?? '')),
        }
      },
      async (doc) => {
        const r = await fetch(`${url}/collections/${colName}/documents?action=upsert`, {
          method: 'POST',
          headers,
          body: toZigTypesenseJson(doc),
        })
        if (!r.ok) throw new Error(`Typesense upsert failed: ${await r.text()}`)
        await r.text()
      },
    )

    const rssAfterQueriesBytes = proc?.pid ? processRssBytes(proc.pid) : 0

    const peakRssBytes = proc?.pid ? processPeakRssBytes(proc.pid) : 0

    if (external) {
      await fetch(`${url}/collections/${colName}`, { method: 'DELETE', headers }).catch(() => {})
    }

    return {
      engine: 'Typesense',
      version,
      api: 'HTTP (use_cache=false)',
      docs: ndjson.length,
      binaryBytes,
      startupMs,
      importTimeMs,
      importDocsPerSec,
      rssAfterImportBytes,
      rssAfterQueriesBytes,
      peakRssBytes,
      diskBytes,
      queries,
      mixed,
      concurrent,
      liveUpsert,
    }
  }
  finally {
    await stopProcess(proc, dir)
  }
}

// ---- Engine 3: Meilisearch ----

/** Millions of real documents take Meilisearch hours, where the synthetic set takes seconds. */
const meiliTaskTimeoutMs = () => datasetMode ? 12 * 3_600_000 : 300_000

async function waitForMeiliTask(url: string, headers: Record<string, string>, taskUid: number, timeoutMs = meiliTaskTimeoutMs()) {
  const deadline = performance.now() + timeoutMs
  let delayMs = 1
  while (performance.now() < deadline) {
    const r = await fetch(`${url}/tasks/${taskUid}`, { headers })
    if (!r.ok) throw new Error(`Meilisearch task poll failed: ${await r.text()}`)
    const task = await r.json() as any
    if (task.status === 'succeeded') return
    if (task.status === 'failed' || task.status === 'canceled') {
      throw new Error(`Meilisearch task ${taskUid} ${task.status}: ${JSON.stringify(task.error)}`)
    }
    await Bun.sleep(delayMs)
    delayMs = Math.min(delayMs * 2, 16)
  }
  throw new Error(`Meilisearch task ${taskUid} timed out after ${timeoutMs}ms`)
}

async function benchMeilisearch(args: Args, meiliNdjson: Corpus, mixedQueries: QuerySpec[]): Promise<EngineResult> {
  const external = Boolean(args.meilisearchUrl)
  let proc: ChildProcess | null = null
  let dir: string | null = null
  let url = args.meilisearchUrl
  let masterKey = args.meilisearchKey || 'h2h-bench-meilisearch-master-key-01'
  let startupMs = 0
  let binaryBytes = 0

  if (!external) {
    if (!args.meilisearchBin || !existsSync(args.meilisearchBin)) {
      throw new Error('meilisearch binary not found. Pass --meilisearch-bin or --meilisearch-url.')
    }
    binaryBytes = binarySizeBytes(args.meilisearchBin)
    dir = mkdtempSync(join(tmpdir(), 'bench-meilisearch-'))
    activeTempDirs.add(dir)
    const port = await findFreePort()
    url = `http://127.0.0.1:${port}`

    proc = spawnDetached(args.meilisearchBin, [
      '--db-path', join(dir, 'data.ms'),
      '--http-addr', `127.0.0.1:${port}`,
      '--master-key', masterKey,
      '--env', 'production',
      '--no-analytics',
      '--log-level', 'ERROR',
      '--max-indexing-threads', String(args.threads),
      '--max-indexing-memory', '2GiB',
    ])
  }

  const indexUid = `streets_${Date.now().toString(36)}`

  try {
    startupMs = await waitForHealth(`${url}/health`)
    const headers = { Authorization: `Bearer ${masterKey}`, 'Content-Type': 'application/json' }

    const verRes = await fetch(`${url}/version`, { headers })
    const verJson = verRes.ok ? await verRes.json() as any : {}
    const version = String(verJson.pkgVersion ?? 'unknown')

    const createRes = await fetch(`${url}/indexes`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ uid: indexUid, primaryKey: 'id' }),
    })
    if (!createRes.ok) throw new Error(`Meilisearch create index failed: ${await createRes.text()}`)
    const createTask = await createRes.json() as any
    await waitForMeiliTask(url, headers, createTask.taskUid)

    const settingsRes = await fetch(`${url}/indexes/${indexUid}/settings`, {
      method: 'PATCH',
      headers,
      body: JSON.stringify({
        searchableAttributes: ['name', 'city'],
        filterableAttributes: ['country', 'city', 'importance', '_geo'],
        sortableAttributes: ['importance', '_geo'],
      }),
    })
    if (!settingsRes.ok) throw new Error(`Meilisearch settings failed: ${await settingsRes.text()}`)
    const settingsTask = await settingsRes.json() as any
    await waitForMeiliTask(url, headers, settingsTask.taskUid)

    const importStart = performance.now()
    let lastTaskUid = -1
    for await (const payload of meiliNdjson.batches(args.batchSize)) {
      const r = await fetch(`${url}/indexes/${indexUid}/documents?primaryKey=id`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${masterKey}`, 'Content-Type': 'application/x-ndjson' },
        body: payload,
      })
      if (!r.ok) throw new Error(`Meilisearch import batch failed: ${await r.text()}`)
      const task = await r.json() as any
      lastTaskUid = task.taskUid
    }
    if (lastTaskUid >= 0) await waitForMeiliTask(url, headers, lastTaskUid)
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((meiliNdjson.length / importTimeMs) * 1000)

    const statsRes = await fetch(`${url}/indexes/${indexUid}/stats`, { headers })
    const statsJson = statsRes.ok ? await statsRes.json() as any : {}
    const indexedDocs = Number(statsJson.numberOfDocuments ?? 0)
    if (indexedDocs !== meiliNdjson.length) {
      throw new Error(`Meilisearch indexed ${indexedDocs} docs, expected ${meiliNdjson.length}`)
    }
    await Bun.sleep(300)

    const rssAfterImportBytes = proc?.pid ? processRssBytes(proc.pid) : 0
    const diskBytes = dir ? dirSizeBytes(dir) : 0

    const { queries, mixed, concurrent, liveUpsert } = await runQueryBenchmarks(
      args,
      mixedQueries,
      async (spec) => {
        const filterParts: string[] = []
        if (spec.countryFilter) filterParts.push(`country = "${spec.countryFilter}"`)
        if (spec.notCountryFilter) filterParts.push(`country != "${spec.notCountryFilter}"`)
        if (spec.minImportance !== undefined) filterParts.push(`importance >= ${spec.minImportance}`)
        if (spec.maxImportance !== undefined) filterParts.push(`importance <= ${spec.maxImportance}`)
        if (spec.geoRadius) {
          filterParts.push(`_geoRadius(${spec.geoRadius.lat}, ${spec.geoRadius.lng}, ${spec.geoRadius.metres})`)
        }

        const body: Record<string, unknown> = {
          q: spec.q,
          limit: 10,
          offset: spec.offset ?? 0,
        }
        if (filterParts.length > 0) body.filter = filterParts.join(' AND ')
        if (spec.sortImportanceDesc) body.sort = ['importance:desc']
        else if (spec.geoSort) body.sort = [`_geoPoint(${spec.geoSort.lat}, ${spec.geoSort.lng}):asc`]
        if (spec.facetColumns?.length) body.facets = spec.facetColumns

        const r = await fetch(`${url}/indexes/${indexUid}/search`, {
          method: 'POST',
          headers,
          body: JSON.stringify(body),
        })
        if (!r.ok) throw new Error(`Meilisearch query failed (${r.status}): ${await r.text()}`)
        const json = await r.json() as any
        return {
          found: Number(json.estimatedTotalHits ?? json.totalHits ?? (json.hits?.length ?? 0)),
          hitIds: (json.hits ?? []).map((h: any) => String(h.id ?? '')),
        }
      },
      async (doc) => {
        const r = await fetch(`${url}/indexes/${indexUid}/documents?primaryKey=id`, {
          method: 'POST',
          headers,
          body: `[${toMeiliJson(doc)}]`,
        })
        if (!r.ok) throw new Error(`Meilisearch upsert failed: ${await r.text()}`)
        const task = await r.json() as any
        await waitForMeiliTask(url, headers, task.taskUid)
      },
    )

    const rssAfterQueriesBytes = proc?.pid ? processRssBytes(proc.pid) : 0

    const peakRssBytes = proc?.pid ? processPeakRssBytes(proc.pid) : 0

    if (external) {
      await fetch(`${url}/indexes/${indexUid}`, { method: 'DELETE', headers }).catch(() => {})
    }

    return {
      engine: 'Meilisearch',
      version,
      api: 'HTTP (auto-batched LMDB)',
      docs: meiliNdjson.length,
      binaryBytes,
      startupMs,
      importTimeMs,
      importDocsPerSec,
      rssAfterImportBytes,
      rssAfterQueriesBytes,
      peakRssBytes,
      diskBytes,
      queries,
      mixed,
      concurrent,
      liveUpsert,
    }
  }
  finally {
    await stopProcess(proc, dir)
  }
}

// ---- Optional: zig-search speaking Typesense API ----

async function benchZigSearchTypesenseApi(args: Args, ndjson: Corpus, mixedQueries: QuerySpec[]): Promise<EngineResult> {
  if (!existsSync(args.bin)) {
    throw new Error(`zig-search binary not found at ${args.bin}. Run: zig build -j1 -Doptimize=fast`)
  }
  const verOut = Bun.spawnSync([args.bin, 'version']).stdout.toString().trim().split('\n')[0] ?? 'zig-search'
  const version = verOut.replace(/^zig-search\s+/, '') || '0.1.1'

  const dir = mkdtempSync(join(tmpdir(), 'bench-zig-ts-'))
  activeTempDirs.add(dir)
  const port = await findFreePort()
  const adminKey = 'h2h-bench-zig-ts-root-key-01'
  const url = `http://127.0.0.1:${port}`

  const argv = [
    'serve', dir,
    '--host', '127.0.0.1',
    '--port', String(port),
    '--threads', String(args.threads),
    '--cache-mb', '0',
  ]
  if (args.noSync) argv.push('--no-sync')

  const proc = spawnDetached(args.bin, argv, { ...process.env, ZIG_SEARCH_ADMIN_KEY: adminKey })

  try {
    const startupMs = await waitForHealth(`${url}/health`)
    const headers = { 'X-TYPESENSE-API-KEY': adminKey, 'Content-Type': 'application/json' }

    const colRes = await fetch(`${url}/collections`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        name: 'streets',
        fields: [
          { name: 'name', type: 'string' },
          { name: 'city', type: 'string', facet: true },
          { name: 'country', type: 'string', facet: true },
          { name: 'importance', type: 'int32', sort: true },
          { name: 'location', type: 'geopoint' },
        ],
      }),
    })
    if (!colRes.ok) throw new Error(`zig-search (Typesense API) create failed: ${await colRes.text()}`)

    const importStart = performance.now()
    for await (const payload of ndjson.batches(args.batchSize)) {
      const r = await fetch(`${url}/collections/streets/documents/import?action=create`, {
        method: 'POST',
        headers: { 'X-TYPESENSE-API-KEY': adminKey, 'Content-Type': 'text/plain' },
        body: payload,
      })
      if (!r.ok) throw new Error(`zig-search (Typesense API) import failed: ${await r.text()}`)
      await r.text()
    }
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((ndjson.length / importTimeMs) * 1000)

    const colInfoRes = await fetch(`${url}/collections/streets`, { headers })
    const colInfoJson = colInfoRes.ok ? await colInfoRes.json() as any : {}
    const indexedDocs = Number(colInfoJson.num_documents ?? 0)
    if (indexedDocs !== ndjson.length) {
      throw new Error(`zig-search (Typesense API) indexed ${indexedDocs} docs, expected ${ndjson.length}`)
    }
    // Wait for background segment merges to settle (2 stable readings; max 3s, or 120s on a real dataset) before recording disk/RSS.
    let prevSegs = -1
    let stableReads = 0
    const settleDeadline = performance.now() + (datasetMode ? 120_000 : 3000)
    while (performance.now() < settleDeadline) {
      const sr = await fetch(`${url}/v1/collections/streets`, { headers })
      const sj = sr.ok ? await sr.json() as any : {}
      const segs = Number(sj.segments ?? 0)
      if (segs === prevSegs) {
        stableReads += 1
        if (stableReads >= 2) break
      }
      else {
        prevSegs = segs
        stableReads = 0
      }
      await Bun.sleep(datasetMode ? 2000 : 150)
    }

    const rssAfterImportBytes = processRssBytes(proc.pid!)
    const diskBytes = dirSizeBytes(dir)

    const { queries, mixed, concurrent, liveUpsert } = await runQueryBenchmarks(
      args,
      mixedQueries,
      async (spec) => {
        const params = new URLSearchParams({
          q: spec.q || '*',
          query_by: 'name,city',
          per_page: '10',
          page: String(Math.floor((spec.offset ?? 0) / 10) + 1),
          num_typos: '2',
          use_cache: 'false',
        })
        const filterParts: string[] = []
        if (spec.countryFilter) filterParts.push(`country:=${spec.countryFilter}`)
        if (spec.notCountryFilter) filterParts.push(`country:!=${spec.notCountryFilter}`)
        if (spec.minImportance !== undefined) filterParts.push(`importance:>=${spec.minImportance}`)
        if (spec.maxImportance !== undefined) filterParts.push(`importance:<=${spec.maxImportance}`)
        if (spec.geoRadius) {
          const km = Number((spec.geoRadius.metres / 1000).toFixed(3))
          filterParts.push(`location:(${spec.geoRadius.lat}, ${spec.geoRadius.lng}, ${km} km)`)
        }
        if (filterParts.length > 0) params.set('filter_by', filterParts.join(' && '))
        if (spec.sortImportanceDesc) params.set('sort_by', 'importance:desc')
        else if (spec.geoSort) params.set('sort_by', `location(${spec.geoSort.lat}, ${spec.geoSort.lng}):asc`)
        if (spec.facetColumns?.length) params.set('facet_by', spec.facetColumns.join(','))

        const r = await fetch(`${url}/collections/streets/documents/search?${params.toString()}`, {
          headers: { 'X-TYPESENSE-API-KEY': adminKey },
        })
        if (!r.ok) throw new Error(`zig-search (Typesense API) query failed (${r.status}): ${await r.text()}`)
        const json = await r.json() as any
        return {
          found: Number(json.found ?? 0),
          hitIds: (json.hits ?? []).map((h: any) => String(h.document?.id ?? '')),
        }
      },
      async (doc) => {
        const r = await fetch(`${url}/collections/streets/documents?action=upsert`, {
          method: 'POST',
          headers,
          body: toZigTypesenseJson(doc),
        })
        if (!r.ok) throw new Error(`zig-search (Typesense API) upsert failed: ${await r.text()}`)
        await r.text()
      },
    )

    const rssAfterQueriesBytes = processRssBytes(proc.pid!)

    const peakRssBytes = processPeakRssBytes(proc.pid!)

    return {
      engine: 'zig-search (Typesense API)',
      version,
      api: 'Typesense-compat HTTP (uncached)',
      docs: ndjson.length,
      binaryBytes: binarySizeBytes(args.bin),
      startupMs,
      importTimeMs,
      importDocsPerSec,
      rssAfterImportBytes,
      rssAfterQueriesBytes,
      peakRssBytes,
      diskBytes,
      queries,
      mixed,
      concurrent,
      liveUpsert,
    }
  }
  finally {
    await stopProcess(proc, dir)
  }
}

// ---- Optional: zig-search speaking Meilisearch API ----

async function benchZigSearchMeilisearchApi(args: Args, meiliNdjson: Corpus, mixedQueries: QuerySpec[]): Promise<EngineResult> {
  if (!existsSync(args.bin)) {
    throw new Error(`zig-search binary not found at ${args.bin}. Run: zig build -j1 -Doptimize=fast`)
  }
  const verOut = Bun.spawnSync([args.bin, 'version']).stdout.toString().trim().split('\n')[0] ?? 'zig-search'
  const version = verOut.replace(/^zig-search\s+/, '') || '0.1.1'

  const dir = mkdtempSync(join(tmpdir(), 'bench-zig-ms-'))
  activeTempDirs.add(dir)
  const port = await findFreePort()
  const masterKey = 'h2h-bench-zig-ms-master-key-01'
  const url = `http://127.0.0.1:${port}`

  const argv = [
    'serve', dir,
    '--host', '127.0.0.1',
    '--port', String(port),
    '--threads', String(args.threads),
    '--cache-mb', '0',
  ]
  if (args.noSync) argv.push('--no-sync')

  const proc = spawnDetached(args.bin, argv, { ...process.env, ZIG_SEARCH_ADMIN_KEY: masterKey })

  try {
    const startupMs = await waitForHealth(`${url}/health`)
    const headers = { Authorization: `Bearer ${masterKey}`, 'Content-Type': 'application/json' }

    const createRes = await fetch(`${url}/indexes`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ uid: 'streets', primaryKey: 'id' }),
    })
    if (!createRes.ok) throw new Error(`zig-search (Meilisearch API) create failed: ${await createRes.text()}`)
    const createTask = await createRes.json() as any
    await waitForMeiliTask(url, headers, createTask.taskUid)

    const settingsRes = await fetch(`${url}/indexes/streets/settings`, {
      method: 'PATCH',
      headers,
      body: JSON.stringify({
        searchableAttributes: ['name', 'city'],
        filterableAttributes: ['country', 'city', 'importance', '_geo'],
        sortableAttributes: ['importance', '_geo'],
      }),
    })
    if (!settingsRes.ok) throw new Error(`zig-search (Meilisearch API) settings failed: ${await settingsRes.text()}`)
    const settingsTask = await settingsRes.json() as any
    await waitForMeiliTask(url, headers, settingsTask.taskUid)

    const importStart = performance.now()
    let lastTaskUid = -1
    for await (const payload of meiliNdjson.batches(args.batchSize, 'array')) {
      const r = await fetch(`${url}/indexes/streets/documents?primaryKey=id`, {
        method: 'POST',
        headers,
        body: payload,
      })
      if (!r.ok) throw new Error(`zig-search (Meilisearch API) import failed: ${await r.text()}`)
      const task = await r.json() as any
      lastTaskUid = task.taskUid
    }
    if (lastTaskUid >= 0) await waitForMeiliTask(url, headers, lastTaskUid)
    const importTimeMs = Number((performance.now() - importStart).toFixed(2))
    const importDocsPerSec = Math.round((meiliNdjson.length / importTimeMs) * 1000)

    const statsRes = await fetch(`${url}/indexes/streets/stats`, { headers })
    const statsJson = statsRes.ok ? await statsRes.json() as any : {}
    const indexedDocs = Number(statsJson.numberOfDocuments ?? 0)
    if (indexedDocs !== meiliNdjson.length) {
      throw new Error(`zig-search (Meilisearch API) indexed ${indexedDocs} docs, expected ${meiliNdjson.length}`)
    }
    // Wait for background segment merges to settle (2 stable readings; max 3s, or 120s on a real dataset) before recording disk/RSS.
    let prevSegs = -1
    let stableReads = 0
    const settleDeadline = performance.now() + (datasetMode ? 120_000 : 3000)
    while (performance.now() < settleDeadline) {
      const sr = await fetch(`${url}/v1/collections/streets`, { headers })
      const sj = sr.ok ? await sr.json() as any : {}
      const segs = Number(sj.segments ?? 0)
      if (segs === prevSegs) {
        stableReads += 1
        if (stableReads >= 2) break
      }
      else {
        prevSegs = segs
        stableReads = 0
      }
      await Bun.sleep(datasetMode ? 2000 : 150)
    }

    const rssAfterImportBytes = processRssBytes(proc.pid!)
    const diskBytes = dirSizeBytes(dir)

    const { queries, mixed, concurrent, liveUpsert } = await runQueryBenchmarks(
      args,
      mixedQueries,
      async (spec) => {
        const filterParts: string[] = []
        if (spec.countryFilter) filterParts.push(`country = "${spec.countryFilter}"`)
        if (spec.notCountryFilter) filterParts.push(`country != "${spec.notCountryFilter}"`)
        if (spec.minImportance !== undefined) filterParts.push(`importance >= ${spec.minImportance}`)
        if (spec.maxImportance !== undefined) filterParts.push(`importance <= ${spec.maxImportance}`)
        if (spec.geoRadius) {
          filterParts.push(`_geoRadius(${spec.geoRadius.lat}, ${spec.geoRadius.lng}, ${spec.geoRadius.metres})`)
        }

        const body: Record<string, unknown> = {
          q: spec.q,
          limit: 10,
          offset: spec.offset ?? 0,
        }
        if (filterParts.length > 0) body.filter = filterParts.join(' AND ')
        if (spec.sortImportanceDesc) body.sort = ['importance:desc']
        else if (spec.geoSort) body.sort = [`_geoPoint(${spec.geoSort.lat}, ${spec.geoSort.lng}):asc`]
        if (spec.facetColumns?.length) body.facets = spec.facetColumns

        const r = await fetch(`${url}/indexes/streets/search`, {
          method: 'POST',
          headers,
          body: JSON.stringify(body),
        })
        if (!r.ok) throw new Error(`zig-search (Meilisearch API) query failed (${r.status}): ${await r.text()}`)
        const json = await r.json() as any
        return {
          found: Number(json.estimatedTotalHits ?? json.totalHits ?? (json.hits?.length ?? 0)),
          hitIds: (json.hits ?? []).map((h: any) => String(h.id ?? '')),
        }
      },
      async (doc) => {
        const r = await fetch(`${url}/indexes/streets/documents?primaryKey=id`, {
          method: 'POST',
          headers,
          body: `[${toMeiliJson(doc)}]`,
        })
        if (!r.ok) throw new Error(`zig-search (Meilisearch API) upsert failed: ${await r.text()}`)
        const task = await r.json() as any
        await waitForMeiliTask(url, headers, task.taskUid)
      },
    )

    const rssAfterQueriesBytes = processRssBytes(proc.pid!)

    const peakRssBytes = processPeakRssBytes(proc.pid!)

    return {
      engine: 'zig-search (Meilisearch API)',
      version,
      api: 'Meilisearch-compat HTTP (uncached)',
      docs: meiliNdjson.length,
      binaryBytes: binarySizeBytes(args.bin),
      startupMs,
      importTimeMs,
      importDocsPerSec,
      rssAfterImportBytes,
      rssAfterQueriesBytes,
      peakRssBytes,
      diskBytes,
      queries,
      mixed,
      concurrent,
      liveUpsert,
    }
  }
  finally {
    await stopProcess(proc, dir)
  }
}

// ---- Formatting ----

function fmtMb(bytes: number): string {
  if (bytes <= 0) return 'n/a'
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

function fmtMs(ms: number): string {
  return ms < 1 ? `${ms.toFixed(2)} ms` : `${ms.toFixed(1)} ms`
}

function renderMarkdown(engines: EngineResult[], args: Args): string {
  const lines: string[] = []
  const headers = engines.map(e => `${e.engine} ${e.version}`).join(' | ')
  const sep = engines.map(() => '---:').join('|')

  lines.push(`### Footprint, Startup & Indexing (${args.docs.toLocaleString()} documents)`)
  lines.push('')
  lines.push(`| Metric | ${headers} |`)
  lines.push(`|---|${sep}|`)
  lines.push(`| Binary size | ${engines.map(e => fmtMb(e.binaryBytes)).join(' | ')} |`)
  lines.push(`| Cold start to \`/health\` | ${engines.map(e => fmtMs(e.startupMs)).join(' | ')} |`)
  lines.push(`| Bulk index (${args.docs.toLocaleString()} docs) | ${engines.map(e => `${(e.importTimeMs / 1000).toFixed(2)} s (${e.importDocsPerSec.toLocaleString()} docs/s)`).join(' | ')} |`)
  lines.push(`| RAM (RSS after indexing) | ${engines.map(e => fmtMb(e.rssAfterImportBytes)).join(' | ')} |`)
  lines.push(`| RAM (RSS after queries) | ${engines.map(e => fmtMb(e.rssAfterQueriesBytes)).join(' | ')} |`)
  if (engines.some(e => e.peakRssBytes > 0))
    lines.push(`| RAM (peak RSS, import + queries) | ${engines.map(e => fmtMb(e.peakRssBytes)).join(' | ')} |`)
  lines.push(`| Index size on disk | ${engines.map(e => fmtMb(e.diskBytes)).join(' | ')} |`)
  if (engines.some(e => e.liveUpsert)) {
    lines.push(`| Live 1-doc upsert (p50 / p95) | ${engines.map(e => e.liveUpsert ? `${fmtMs(e.liveUpsert.p50Ms)} / ${fmtMs(e.liveUpsert.p95Ms)}` : 'n/a').join(' | ')} |`)
  }
  lines.push('')
  lines.push(`### Uncached HTTP Search Latency (p50 / p95)`)
  lines.push('')
  lines.push(`| Query | ${headers} |`)
  lines.push(`|---|${sep}|`)
  for (const tc of targetedQueries) {
    const vals = engines.map(e => {
      const q = e.queries[tc.id]
      return q ? `${fmtMs(q.p50Ms)} / ${fmtMs(q.p95Ms)}` : 'n/a'
    })
    lines.push(`| ${tc.label} | ${vals.join(' | ')} |`)
  }
  lines.push(`| **Mixed (${args.mixedCount} distinct queries, p50 / p95 / p99)** | ${engines.map(e => `**${fmtMs(e.mixed.p50Ms)} / ${fmtMs(e.mixed.p95Ms)} / ${fmtMs(e.mixed.p99Ms)}**`).join(' | ')} |`)
  lines.push(`| **Concurrent throughput (${args.concurrency} clients, QPS / p95)** | ${engines.map(e => `**${e.concurrent.qps.toLocaleString()} QPS** (${fmtMs(e.concurrent.p95Ms)})`).join(' | ')} |`)
  return lines.join('\n')
}

async function main() {
  const args = parseArgs(process.argv.slice(2))
  let docs: StreetDoc[]
  let ndjson: Corpus
  let meiliNdjson: Corpus
  let datasetStats: DatasetCorpus['stats'] | null = null
  if (args.dataset.length) {
    const dataset = await loadDataset(args)
    datasetMode = true
    importanceScale = importanceScaleOf(dataset.sample)
    targetedQueries = datasetQueries(dataset.expectedIds)
    docs = dataset.sample
    ndjson = dataset.ndjson
    meiliNdjson = dataset.meiliNdjson
    datasetStats = dataset.stats
    args.docs = dataset.stats.documents
  }
  else {
    const corpus = buildCorpus(args.docs)
    docs = corpus.docs
    ndjson = memoryCorpus(corpus.ndjson)
    meiliNdjson = memoryCorpus(corpus.meiliNdjson)
  }
  const mixedQueries = buildMixedQueries(args.mixedCount, docs)

  const results: EngineResult[] = []
  const failures: { engine: string, phase: string, error: string }[] = []
  const runners: Record<string, () => Promise<EngineResult>> = {
    'zig-search': () => benchZigSearch(args, ndjson, mixedQueries),
    'zig-search-typesense': () => benchZigSearchTypesenseApi(args, ndjson, mixedQueries),
    'zig-search-meilisearch': () => benchZigSearchMeilisearchApi(args, meiliNdjson, mixedQueries),
    'typesense': () => benchTypesense(args, ndjson, mixedQueries),
    'meilisearch': () => benchMeilisearch(args, meiliNdjson, mixedQueries),
  }
  for (const name of args.engines) {
    if (!runners[name])
      throw new Error(`Unknown engine "${name}". Supported: ${Object.keys(runners).join(', ')}`)
  }

  const buildReport = () => ({
    generatedAt: new Date().toISOString(),
    machine: {
      platform: platform(),
      arch: process.arch,
      cpuCount: cpus().length,
      cpuModel: cpus()[0]?.model ?? 'unknown',
      totalMemoryGb: Number((totalmem() / (1024 ** 3)).toFixed(1)),
      host: hostname(),
    },
    dataset: datasetStats
      ? { name: args.datasetName || 'dataset', ...datasetStats, expectedIds: Object.fromEntries(targetedQueries.filter(q => q.expectedId).map(q => [q.id, q.expectedId])) }
      : { name: 'synthetic-streets', documents: args.docs },
    config: {
      documents: args.docs,
      batchSize: args.batchSize,
      iterationsPerQuery: args.iters,
      mixedQueries: args.mixedCount,
      concurrency: args.concurrency,
      concurrentRequests: args.concurrentRequests,
      liveUpserts: args.liveUpserts,
      threads: args.threads,
      cacheEnabled: false,
      durableSync: !args.noSync,
      exactCount: args.exactCount,
    },
    command: datasetStats
      ? `bun run bench/head-to-head.ts --dataset <${args.datasetName || 'dataset'} streets-*.jsonl> --iters ${args.iters} --threads ${args.threads} --engines ${args.engines.join(',')}`
      : `bun run bench/head-to-head.ts --docs ${args.docs} --iters ${args.iters} --threads ${args.threads}`,
    engines: results,
    failures,
  })
  const writeReport = () => {
    if (args.out) writeFileSync(args.out, `${JSON.stringify(buildReport(), null, 2)}\n`, 'utf8')
  }

  for (const name of args.engines) {
    console.error(`[bench] Running ${name} (${args.docs.toLocaleString()} docs, ${args.iters} iters/query, ${args.threads} threads)...`)
    currentPhase = 'start'
    try {
      results.push(await runners[name]!())
    }
    catch (err) {
      // One engine failing (a timeout, a crash) must not throw away the engines that finished.
      const error = err instanceof Error ? `${err.name}: ${err.message}` : String(err)
      failures.push({ engine: name, phase: currentPhase, error })
      console.error(`[bench] ${name} failed during ${currentPhase}: ${error}`)
    }
    writeReport()
  }

  const report = buildReport()
  const json = JSON.stringify(report, null, 2)
  if (args.markdown) {
    console.log(renderMarkdown(results, args))
    if (!args.out) {
      console.error('\n(Pass --out <file.json> to also persist raw JSON results.)')
    }
  }
  else {
    console.log(json)
  }
}

await main()
