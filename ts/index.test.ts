import { afterEach, describe, expect, it } from 'bun:test'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import pkg from '../package.json'
import { EmbeddedCollection, EmbeddedEngine, version } from './index'

const temps: string[] = []
function tempDir(): string {
  const dir = mkdtempSync(join(tmpdir(), 'zig-search-ffi-'))
  temps.push(dir)
  return dir
}

afterEach(() => {
  while (temps.length > 0) rmSync(temps.pop()!, { recursive: true, force: true })
})

describe('zig-search Bun FFI binding', () => {
  it('reports the version in package.json', () => {
    const [major, minor, patch] = pkg.version.split('.').map(Number)
    expect(version()).toBe(major! * 10_000 + minor! * 100 + patch!)
  })

  it('indexes, searches, filters, facets, runs vector/hybrid search, and snapshots in-process', () => {
    const dir = tempDir()
    const colPath = join(dir, 'books')
    const snapPath = join(dir, 'books-snap')

    const col = EmbeddedCollection.open(colPath, {
      fields: ['title', 'author'],
      columns: [
        { name: 'year', type: 'int' },
        { name: 'author', type: 'keyword' },
      ],
      vectors: [{ name: 'emb', dims: 4, metric: 'cosine', quantization: 'int8' }],
      sync: false,
    })

    col.put([
      { id: '1', title: 'The Hobbit', author: 'Tolkien', year: 1937, emb: [1, 0, 0, 0] },
      { id: '2', title: 'Dune', author: 'Herbert', year: 1965, emb: [0, 1, 0, 0] },
      { id: '3', title: 'The Lord of the Rings', author: 'Tolkien', year: 1954, emb: [0.9, 0.43, 0, 0] },
    ])
    col.commit()

    expect(col.stats().documents).toBe(3)
    expect(col.get<{ title: string }>('2')?.title).toBe('Dune')
    expect(col.get('missing')).toBeNull()

    // Lexical + filter + sort + facets
    const lex = col.search<{ id: string, title: string }>({
      q: 'the',
      filter: 'year < 1960',
      sort: ['year:asc'],
      facets: ['author'],
      count: true,
    })
    expect(lex.found).toBe(2)
    expect(lex.hits.map(h => h.document.id)).toEqual(['1', '3'])
    expect(lex.facets?.[0]?.values).toEqual([{ value: 'Tolkien', count: 2 }])

    // Vector kNN
    const vec = col.search<{ id: string }>({
      vector: { field: 'emb', values: [0, 1, 0, 0], k: 1 },
    })
    expect(vec.hits[0]?.document.id).toBe('2')

    // Hybrid RRF + DBSF
    const hyb = col.search<{ id: string }>({
      q: 'rings',
      vector: { field: 'emb', values: [1, 0, 0, 0] },
      hybrid: { alpha: 0.5, method: 'dbsf' },
      limit: 3,
    })
    expect(hyb.hits[0]?.document.id).toBe('3')
    expect(hyb.hits[0]?.hybrid_score).toBeGreaterThan(0)

    // Facets and groups of a search by vector, and what there is no such thing as
    const grouped = col.search<{ id: string }>({
      vector: { field: 'emb', values: [0, 1, 0, 0] },
      facets: ['author'],
      group_by: 'author',
      limit: 3,
    })
    expect(grouped.found_groups).toBe(2)
    expect(grouped.hits.length).toBe(2)
    expect(grouped.facets?.[0]?.values?.[0]).toEqual({ value: 'Tolkien', count: 2 })
    expect(() => col.search({ q: 'x', vector: { field: 'emb', values: [1, 0, 0, 0] }, hybrid: { method: 'none' as any } })).toThrow()

    // BM25 + explain + schema + page
    const exp = col.search<{ id: string }>({ q: 'hobbit', bm25: true, explain: true })
    expect(exp.hits[0]?._explain?.bm25_total).toBeGreaterThan(0)
    expect(col.schema().fields).toEqual(['title', 'author'])
    const pg = col.page<{ id: string }>(null, 2)
    expect(pg.documents.length).toBe(2)

    // Snapshot isolation + static restore
    col.snapshot(snapPath)
    const restPath = join(dir, 'books-restored')
    EmbeddedCollection.restore(snapPath, restPath)
    col.delete('1')
    col.commit()
    expect(col.stats().documents).toBe(2)
    col.close()

    const restored = EmbeddedCollection.open(restPath)
    expect(restored.stats().documents).toBe(3)
    expect(restored.get('1')).not.toBeNull()
    restored.close()
  })

  it('EmbeddedEngine manages collections and aliases with zero server', () => {
    const dir = tempDir()
    const engine = new EmbeddedEngine(dir, false)

    const v1 = engine.collection('books_v1', { fields: ['title'] })
    v1.put({ id: '1', title: 'Old Edition' })
    v1.commit()

    const v2 = engine.collection('books_v2', { fields: ['title'] })
    v2.put({ id: '2', title: 'New Edition' })
    v2.commit()

    engine.upsertAlias('books', 'books_v1')
    expect(engine.collection('books').search({ q: 'edition' }).hits[0]?.document.id).toBe('1')

    engine.upsertAlias('books', 'books_v2')
    expect(engine.collection('books').search({ q: 'edition' }).hits[0]?.document.id).toBe('2')
    expect(engine.listCollections()).toEqual(['books_v1', 'books_v2'])
    engine.close()
  })

  it('takes text cut in the middle of a character, and leaves the rest of the batch as it is', () => {
    const col = EmbeddedCollection.open(join(tempDir(), 'cut'), { fields: ['t'], sync: false })
    const pizza = String.fromCodePoint(0x1F355)
    col.put([{ id: '1', t: 'plain \\ud83c' }, { id: '2', t: `great ${pizza}`.slice(0, 7) }, { id: '3', t: `whole ${pizza}` }])
    col.commit()
    expect(col.get('1')).toEqual({ id: '1', t: 'plain \\ud83c' })
    expect(col.get('2')).toEqual({ id: '2', t: 'great \uFFFD' })
    expect(col.get('3')).toEqual({ id: '3', t: `whole ${pizza}` })
    expect(col.search({ q: `great ${pizza}`.slice(0, 7) }).hits[0]?.document.id).toBe('2')
    expect(() => col.search({ q: 'x', limit: Number.MAX_SAFE_INTEGER })).not.toThrow()
    col.close()
  })
})
