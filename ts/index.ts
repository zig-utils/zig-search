/**
 * Bun FFI binding for the zig-search C ABI (`zig_search_*_v1`).
 *
 * Looks up the native library in the local build first (`zig build lib`), then in
 * `prebuilt/<platform>/`, so repository tests run against current Zig source while
 * published packages need no Zig toolchain.
 */
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { arch, platform } from 'node:os'
import { join } from 'node:path'
import { CString, dlopen, FFIType, ptr, suffix, toArrayBuffer } from 'bun:ffi'

const NAME = 'zig-search'
const FILE = suffix === 'dll' ? `${NAME}.dll` : `lib${NAME}.${suffix}`

export function platformSlug(): string | null {
  const key = `${platform()}-${arch()}`
  const slugs: Record<string, string> = {
    'darwin-arm64': 'darwin-arm64',
    'darwin-x64': 'darwin-x64',
    'linux-arm64': 'linux-arm64',
    'linux-x64': 'linux-x64',
    'win32-x64': 'windows-x64',
    'win32-arm64': 'windows-arm64',
    'freebsd-x64': 'freebsd-x64',
  }
  return slugs[key] ?? null
}

export function candidatePaths(root = join(import.meta.dir, '..')): string[] {
  const slug = platformSlug()
  const paths = [join(root, 'zig-out', 'lib', FILE), join(root, 'zig-out', 'bin', FILE)]
  if (slug) paths.push(join(root, 'prebuilt', slug, FILE))
  return paths
}

const symbols = {
  zig_search_version_v1: { args: [], returns: FFIType.u32 },
  zig_search_free_v1: { args: [FFIType.ptr, FFIType.usize], returns: FFIType.void },
  zig_search_last_error_v1: { args: [], returns: FFIType.ptr },
  zig_search_open_v1: { args: [FFIType.cstring, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
  zig_search_close_v1: { args: [FFIType.ptr], returns: FFIType.void },
  zig_search_put_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.usize], returns: FFIType.i32 },
  zig_search_delete_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.usize], returns: FFIType.i32 },
  zig_search_commit_v1: { args: [FFIType.ptr], returns: FFIType.i32 },
  zig_search_optimize_v1: { args: [FFIType.ptr], returns: FFIType.i32 },
  zig_search_get_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.usize, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
  zig_search_search_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.usize, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
  zig_search_stats_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
  zig_search_snapshot_v1: { args: [FFIType.ptr, FFIType.cstring], returns: FFIType.i32 },
  zig_search_restore_v1: { args: [FFIType.cstring, FFIType.cstring], returns: FFIType.i32 },
  zig_search_schema_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
  zig_search_page_v1: { args: [FFIType.ptr, FFIType.ptr, FFIType.usize, FFIType.ptr, FFIType.ptr], returns: FFIType.i32 },
} as const

let _lib: ReturnType<typeof dlopen<typeof symbols>> | null = null

function getLib() {
  if (!_lib) {
    const paths = candidatePaths()
    const found = paths.find(p => existsSync(p))
    if (!found) {
      throw new Error(`zig-search: no native library for ${platform()}-${arch()}. Looked in:\n${paths.map(p => `  ${p}`).join('\n')}\nRun \`zig build lib\` or install a release that ships prebuilt/${platformSlug() ?? '<unsupported>'}.`)
    }
    _lib = dlopen(found, symbols)
  }
  return _lib
}

export const Status = {
  ok: 0,
  invalidArgument: 1,
  notFound: 2,
  exists: 3,
  ioError: 4,
  outOfMemory: 5,
  internal: 6,
} as const

export class SearchError extends Error {
  constructor(public readonly status: number, detail?: string) {
    super(detail ? `zig-search error (${status}): ${detail}` : `zig-search call failed with status ${status}`)
  }
}

function lastError(): string {
  const p = getLib().symbols.zig_search_last_error_v1()
  if (!p) return ''
  return new CString(p).toString()
}

function check(status: number): void {
  if (status !== Status.ok) throw new SearchError(status, lastError())
}

const encoder = new TextEncoder()

/** JSON of a value, with the halves of characters that were cut in two (an emoji by `slice`,
 * say) written as U+FFFD: alone they are not text, and would be refused. */
function toJson(value: unknown): string {
  const text = JSON.stringify(value)
  // Only such halves are written as `\ud…`, so all else is done here.
  if (text === undefined || !/\\ud[89a-f]/i.test(text)) return text
  return JSON.stringify(value, (_key, one) => (typeof one === 'string' ? (one as any).toWellFormed() : one))
}

const decoder = new TextDecoder()

function toCStr(text: string): Uint8Array {
  const raw = encoder.encode(text)
  const buf = new Uint8Array(raw.length + 1)
  buf.set(raw)
  buf[raw.length] = 0
  return buf
}

const VALID_NAME_RE = /^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$/

function assertValidName(name: string): void {
  if (!VALID_NAME_RE.test(name) || name.includes('..')) {
    throw new Error(`zig-search: invalid collection/alias name "${name}"`)
  }
}

const collectionFinalizer = new FinalizationRegistry<bigint>((handle) => {
  if (handle !== 0n) {
    try {
      getLib().symbols.zig_search_close_v1(handle as any)
    }
    catch {}
  }
})

function readAndFree(ptrOut: BigUint64Array, lenOut: BigUint64Array): string {
  const rawPtr = ptrOut[0]!
  const rawLen = Number(lenOut[0]!)
  if (rawPtr === 0n || rawLen === 0) return ''
  try {
    const view = new Uint8Array(toArrayBuffer(rawPtr as any, 0, rawLen))
    return decoder.decode(view)
  }
  finally {
    getLib().symbols.zig_search_free_v1(rawPtr as any, rawLen)
  }
}

/** Library version as major * 10000 + minor * 100 + patch. */
export function version(): number {
  return getLib().symbols.zig_search_version_v1()
}

export interface ColumnSchema {
  name: string
  type: 'int' | 'float' | 'keyword' | 'geo'
}

export interface VectorSchema {
  name: string
  dims: number
  metric?: 'cosine' | 'dot' | 'l2'
  quantization?: 'int8' | 'binary' | 'f16' | 'f32' | 'sq4'
  m?: number
  ef_construction?: number
}

export interface CollectionSchema {
  id?: string
  fields: string[]
  columns?: ColumnSchema[]
  vectors?: VectorSchema[]
  text?: { split?: 'punctuation' | 'whitespace', separators?: string, symbols?: string, stem?: string, cjk_bigrams?: boolean }
  sync?: boolean
}

export interface SearchQuery {
  q?: string
  limit?: number
  offset?: number
  typos?: number
  prefix?: boolean
  bm25?: boolean
  infix?: 'off' | 'always' | 'fallback'
  drop_words?: boolean
  split_join?: boolean
  explain?: boolean
  timeout_ms?: number
  fields?: string[]
  field_weights?: number[]
  without?: string[]
  only?: string[]
  filter?: string
  sort?: string[]
  facets?: string[]
  /** One column, or several with commas between. */
  group_by?: string
  group_limit?: number
  count?: boolean
  vector?: { field: string, values: number[], k?: number, ef?: number, max_distance?: number }
  hybrid?: { alpha?: number, rrf_k?: number, candidates?: number, method?: 'rrf' | 'linear_minmax' | 'dbsf' }
}

export interface CollectionStats {
  documents: number
  segments: number
  fresh: number
  removed: number
}

export interface EmbeddedSearchResult<T = Record<string, unknown>> {
  found: number
  found_exact: boolean
  partial?: boolean
  found_groups?: number
  groups?: Array<{ first: number, len: number, total: number }>
  hits: Array<{
    document: T
    score?: { missing: number, typos: number, proximity: number, attribute: number, inexact: number }
    vector_distance?: number
    hybrid_score?: number
    _explain?: {
      score_key: number
      bm25_total: number
      words: Array<{ word: string, field: string, df: number, idf: number, tf: number, typos: number, exact: boolean, bm25: number }>
    }
  }>
  facets?: Array<{
    column: string
    distinct: number
    values: Array<{ value: string | number | null, count: number }>
    stats?: { min: number | null, max: number | null, sum: number | null, avg: number | null, count: number }
  }>
}

/** One embedded zig-search collection backed by a directory on disk. */
export class EmbeddedCollection {
  private handle: bigint
  private closed = false

  private constructor(handle: bigint, public readonly path: string) {
    this.handle = handle
    collectionFinalizer.register(this, handle, this)
  }

  static open(path: string, schema?: CollectionSchema): EmbeddedCollection {
    const lib = getLib()
    const pathBuf = toCStr(path)
    const schemaBuf = schema ? toCStr(JSON.stringify(schema)) : null
    const outHandle = new BigUint64Array(1)
    const status = lib.symbols.zig_search_open_v1(
      pathBuf,
      schemaBuf ? ptr(schemaBuf) : null,
      ptr(outHandle),
    )
    check(status)
    return new EmbeddedCollection(outHandle[0]!, path)
  }

  get isClosed(): boolean {
    return this.closed
  }

  private ensureOpen(): bigint {
    if (this.closed) throw new Error('EmbeddedCollection is closed')
    return this.handle
  }

  put(doc: Record<string, unknown> | Array<Record<string, unknown>>): void {
    const h = this.ensureOpen()
    const ndjson = Array.isArray(doc) ? doc.map(d => toJson(d)).join('\n') : toJson(doc)
    if (ndjson.length === 0) return
    const buf = encoder.encode(ndjson)
    check(getLib().symbols.zig_search_put_v1(h as any, ptr(buf), buf.length))
  }

  delete(id: string | number): void {
    const h = this.ensureOpen()
    const buf = encoder.encode(String(id))
    if (buf.length === 0) throw new SearchError(Status.invalidArgument, 'id is empty')
    check(getLib().symbols.zig_search_delete_v1(h as any, ptr(buf), buf.length))
  }

  commit(): void {
    check(getLib().symbols.zig_search_commit_v1(this.ensureOpen() as any))
  }

  optimize(): void {
    check(getLib().symbols.zig_search_optimize_v1(this.ensureOpen() as any))
  }

  get<T = Record<string, unknown>>(id: string | number): T | null {
    const h = this.ensureOpen()
    const buf = encoder.encode(String(id))
    if (buf.length === 0) return null
    const ptrOut = new BigUint64Array(1)
    const lenOut = new BigUint64Array(1)
    const status = getLib().symbols.zig_search_get_v1(h as any, ptr(buf), buf.length, ptr(ptrOut), ptr(lenOut))
    if (status === Status.notFound) return null
    check(status)
    return JSON.parse(readAndFree(ptrOut, lenOut)) as T
  }

  search<T = Record<string, unknown>>(query: SearchQuery = {}): EmbeddedSearchResult<T> {
    const h = this.ensureOpen()
    const buf = encoder.encode(toJson(query))
    const ptrOut = new BigUint64Array(1)
    const lenOut = new BigUint64Array(1)
    check(getLib().symbols.zig_search_search_v1(h as any, ptr(buf), buf.length, ptr(ptrOut), ptr(lenOut)))
    return JSON.parse(readAndFree(ptrOut, lenOut)) as EmbeddedSearchResult<T>
  }

  stats(): CollectionStats {
    const h = this.ensureOpen()
    const ptrOut = new BigUint64Array(1)
    const lenOut = new BigUint64Array(1)
    check(getLib().symbols.zig_search_stats_v1(h as any, ptr(ptrOut), ptr(lenOut)))
    return JSON.parse(readAndFree(ptrOut, lenOut)) as CollectionStats
  }

  snapshot(destPath: string): void {
    const h = this.ensureOpen()
    const buf = toCStr(destPath)
    check(getLib().symbols.zig_search_snapshot_v1(h as any, buf))
  }

  static restore(snapshotPath: string, destPath: string): void {
    const snapBuf = toCStr(snapshotPath)
    const destBuf = toCStr(destPath)
    check(getLib().symbols.zig_search_restore_v1(snapBuf, destBuf))
  }

  schema(): CollectionSchema {
    const h = this.ensureOpen()
    const ptrOut = new BigUint64Array(1)
    const lenOut = new BigUint64Array(1)
    check(getLib().symbols.zig_search_schema_v1(h as any, ptr(ptrOut), ptr(lenOut)))
    return JSON.parse(readAndFree(ptrOut, lenOut)) as CollectionSchema
  }

  page<T = Record<string, unknown>>(cursor?: string | null, limit = 100): { documents: T[], next: string | null } {
    const h = this.ensureOpen()
    const curBuf = cursor ? toCStr(cursor) : null
    const ptrOut = new BigUint64Array(1)
    const lenOut = new BigUint64Array(1)
    check(getLib().symbols.zig_search_page_v1(h as any, curBuf ? ptr(curBuf) : null, limit, ptr(ptrOut), ptr(lenOut)))
    return JSON.parse(readAndFree(ptrOut, lenOut)) as { documents: T[], next: string | null }
  }

  close(): void {
    if (this.closed) return
    this.closed = true
    collectionFinalizer.unregister(this)
    getLib().symbols.zig_search_close_v1(this.handle as any)
    this.handle = 0n
  }

  [Symbol.dispose](): void {
    this.close()
  }
}

/**
 * Multi-collection embedded engine over a local data directory — zero network,
 * zero external daemon. Used by Stacks' `zig-search` driver in `embedded` mode.
 */
export class EmbeddedEngine {
  private collections = new Map<string, EmbeddedCollection>()
  private aliases = new Map<string, string>()
  private readonly aliasFile: string

  constructor(public readonly dataDir: string, public readonly sync = false) {
    mkdirSync(dataDir, { recursive: true })
    this.aliasFile = join(dataDir, 'aliases.json')
    if (existsSync(this.aliasFile)) {
      const parsed = JSON.parse(readFileSync(this.aliasFile, 'utf8')) as Record<string, string>
      for (const [k, v] of Object.entries(parsed)) this.aliases.set(k, v)
    }
  }

  private saveAliases(): void {
    const tmp = `${this.aliasFile}.tmp`
    writeFileSync(tmp, JSON.stringify(Object.fromEntries(this.aliases), null, 2))
    renameSync(tmp, this.aliasFile)
  }

  private resolveName(name: string): string {
    return this.aliases.get(name) ?? name
  }

  collection(name: string, schema?: CollectionSchema): EmbeddedCollection {
    const real = this.resolveName(name)
    assertValidName(real)
    let col = this.collections.get(real)
    if (!col || col.isClosed) {
      const resolvedSchema = schema ? { ...schema, sync: schema.sync ?? this.sync } : undefined
      col = EmbeddedCollection.open(join(this.dataDir, real), resolvedSchema)
      this.collections.set(real, col)
    }
    return col
  }

  hasCollection(name: string): boolean {
    const real = this.resolveName(name)
    if (!VALID_NAME_RE.test(real) || real.includes('..')) return false
    return this.collections.has(real) || existsSync(join(this.dataDir, real, 'MANIFEST'))
  }

  listCollections(): string[] {
    const names = new Set<string>(this.collections.keys())
    if (existsSync(this.dataDir)) {
      for (const entry of readdirSync(this.dataDir, { withFileTypes: true })) {
        if (entry.isDirectory() && existsSync(join(this.dataDir, entry.name, 'MANIFEST'))) {
          names.add(entry.name)
        }
      }
    }
    return [...names].sort()
  }

  dropCollection(name: string): void {
    assertValidName(name)
    if (this.aliases.has(name) && !existsSync(join(this.dataDir, name, 'MANIFEST'))) {
      throw new Error(`zig-search: "${name}" is an alias; call deleteAlias("${name}") instead of dropCollection`)
    }
    const col = this.collections.get(name)
    if (col) {
      col.close()
      this.collections.delete(name)
    }
    let changed = false
    for (const [alias, target] of [...this.aliases.entries()]) {
      if (target === name) {
        this.aliases.delete(alias)
        changed = true
      }
    }
    if (changed) this.saveAliases()
    rmSync(join(this.dataDir, name), { recursive: true, force: true })
  }

  upsertAlias(alias: string, target: string): { alias: string, index: string } {
    assertValidName(alias)
    assertValidName(target)
    this.aliases.set(alias, target)
    this.saveAliases()
    return { alias, index: target }
  }

  getAlias(alias: string): { alias: string, index: string } | null {
    const target = this.aliases.get(alias)
    return target ? { alias, index: target } : null
  }

  listAliases(): Array<{ alias: string, index: string }> {
    return [...this.aliases.entries()].map(([alias, index]) => ({ alias, index }))
  }

  deleteAlias(alias: string): void {
    this.aliases.delete(alias)
    this.saveAliases()
  }

  close(): void {
    for (const col of this.collections.values()) col.close()
    this.collections.clear()
  }

  [Symbol.dispose](): void {
    this.close()
  }
}
