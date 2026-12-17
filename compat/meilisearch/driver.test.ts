/**
 * Stacks' own Meilisearch driver, unchanged, against a running server.
 *
 * Runs the real `meilisearch` JS SDK and Stacks' Meilisearch driver live
 * against zig-search (or real Meilisearch to cross-check behavior).
 *
 *   NODE_PATH=~/.bun/install/global/node_modules STACKS_DIR=~/Code/stacks COMPAT_PORT=7700 COMPAT_KEY=... bun test compat/meilisearch
 */
import { afterAll, beforeAll, describe as describeAlways, expect, test } from 'bun:test'
import { join } from 'node:path'

const STACKS = process.env.STACKS_DIR ?? join(process.env.HOME ?? '', 'Code/stacks')
const PACKAGE = join(STACKS, 'storage/framework/core/search-engine')
const HOST = process.env.COMPAT_HOST ?? '127.0.0.1'
const LIVE = process.env.COMPAT_PORT !== undefined
const describe = LIVE ? describeAlways : describeAlways.skip
const PORT = Number(process.env.COMPAT_PORT ?? 7700)
const KEY = process.env.COMPAT_KEY ?? 'master'
const BASE = `http://${HOST}:${PORT}`
const RUN = `m${Date.now().toString(36)}`
const name = (suffix: string) => `${RUN}_${suffix}`

const { searchEngine } = LIVE ? await import(Bun.resolveSync('@stacksjs/config', PACKAGE)) : { searchEngine: {} as any }
const { default: meilisearch } = LIVE ? await import(join(PACKAGE, 'src/drivers/meilisearch.ts')) : { default: undefined as any }

async function raw(method: string, path: string, key = KEY, body?: unknown): Promise<{ status: number, json: any }> {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: { 'Content-Type': 'application/json', 'Authorization': `Bearer ${key}`, 'X-Meilisearch-Client': 'Meilisearch JavaScript (v0.62.0)' },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let json: any
  try { json = JSON.parse(text) }
  catch { json = text }
  return { status: res.status, json }
}

const ids = (response: { hits: Array<Record<string, unknown>> }) => response.hits.map(hit => String(hit.id))

const BOOKS = name('books')
const books = [
  { id: '1', title: 'The Hobbit', author: 'Tolkien', year: 1937, rating: 4.7, genres: ['fantasy', 'classic'], in_print: true, _geo: { lat: 55.6761, lng: 12.5683 } },
  { id: '2', title: 'The Lord of the Rings', author: 'Tolkien', year: 1954, rating: 4.9, genres: ['fantasy'], in_print: true, _geo: { lat: 55.70, lng: 12.55 } },
  { id: '3', title: 'Dune', author: 'Herbert', year: 1965, rating: 4.5, genres: ['science fiction'], in_print: true, _geo: { lat: 59.3293, lng: 18.0686 } },
  { id: '4', title: 'Neuromancer', author: 'Gibson', year: 1984, rating: 4.1, genres: ['science fiction', 'cyberpunk'], in_print: false, _geo: { lat: 59.91, lng: 10.75 } },
  { id: '5', title: 'The Left Hand of Darkness', author: 'Le Guin', year: 1969, rating: 4.3, genres: ['science fiction', 'classic'], in_print: true, _geo: { lat: 60.17, lng: 24.94 } },
  { id: '6', title: 'A Wizard of Earthsea', author: 'Le Guin', year: 1968, rating: 4.2, genres: ['fantasy'], in_print: false, _geo: { lat: 55.68, lng: 12.57 } },
]
const schema = {
  fields: [
    { name: 'title', type: 'string' },
    { name: 'author', type: 'string', facet: true, sort: true },
    { name: 'year', type: 'int32', facet: true, sort: true },
    { name: 'rating', type: 'float', sort: true },
    { name: 'genres', type: 'string[]', facet: true },
    { name: 'in_print', type: 'bool', facet: true },
    { name: 'shop', type: 'geopoint', facet: true, sort: true },
  ],
}

beforeAll(async () => {
  if (!LIVE) return
  searchEngine.meilisearch = { host: BASE, apiKey: KEY }
  meilisearch.resetClient?.()
})

afterAll(async () => {
  if (!LIVE) return
  const all = await meilisearch.listAllIndexes()
  for (const idx of all.results) {
    if (idx.uid.startsWith(RUN)) await meilisearch.deleteIndex(idx.uid)
  }
})

describe('Meilisearch driver live against zig-search', () => {
  test('health and version report ready', async () => {
    expect(await meilisearch.health()).toEqual({ ok: true })
    const ver = await raw('GET', '/version')
    expect(ver.status).toBe(200)
    expect(typeof ver.json.pkgVersion).toBe('string')
  })

  test('createIndex with declared schema, getIndex, and tasks', async () => {
    const task = await meilisearch.createIndex(BOOKS, { primaryKey: 'id', schema })
    expect(typeof task.taskUid).toBe('number')
    expect(task.indexUid).toBe(BOOKS)

    const polled = await raw('GET', `/tasks/${task.taskUid}`)
    expect(polled.status).toBe(200)
    expect(polled.json.status).toBe('succeeded')

    const idx = await meilisearch.getIndex(BOOKS)
    expect(idx.uid).toBe(BOOKS)
    expect(idx.primaryKey).toBe('id')

    const filterable = await meilisearch.getFilterableAttributes(BOOKS)
    expect(filterable).toEqual(expect.arrayContaining(['author', 'year', 'genres', 'in_print', '_geo']))
  })

  test('addDocuments, getDocument, partial updateDocument, and 404', async () => {
    const t1 = await meilisearch.addDocuments(BOOKS, books)
    expect(typeof t1.taskUid).toBe('number')

    const got = await meilisearch.getDocument(BOOKS, '3')
    expect(got.title).toBe('Dune')
    expect(got.author).toBe('Herbert')

    // Partial merge preserves untouched attributes
    await meilisearch.updateDocument(BOOKS, { id: '6', rating: 4.6 } as any)
    const updated = await meilisearch.getDocument(BOOKS, '6')
    expect(updated.title).toBe('A Wizard of Earthsea')
    expect(updated.rating).toBe(4.6)

    await expect(meilisearch.getDocument(BOOKS, 'missing-id')).rejects.toThrow(/not found/i)
  })

  test('full-text search, typo tolerance, pagination, highlighting, and ranking score', async () => {
    const exact = await meilisearch.search(BOOKS, { q: 'hobbit' })
    expect(ids(exact)).toEqual(['1'])

    // Typo tolerance
    const typo = await meilisearch.search(BOOKS, { q: 'hobbti' })
    expect(ids(typo)).toEqual(['1'])

    // Pagination (perPage + page -> limit + offset)
    const p1 = await meilisearch.search(BOOKS, { q: '', sort: 'year:asc', perPage: 2, page: 1 })
    const p2 = await meilisearch.search(BOOKS, { q: '', sort: 'year:asc', perPage: 2, page: 2 })
    expect(ids(p1)).toEqual(['1', '2'])
    expect(ids(p2)).toEqual(['3', '6'])
    expect(p1.estimatedTotalHits).toBe(6)

    // Highlight + matches position + ranking score
    const hl = await meilisearch.search(BOOKS, {
      q: 'wizard',
      attributesToHighlight: ['title'],
      highlightPreTag: '<mark>',
      highlightPostTag: '</mark>',
      showMatchesPosition: true,
      showRankingScore: true,
    })
    expect(hl.hits[0]!._formatted?.title).toContain('<mark>Wizard</mark>')
    expect(hl.hits[0]!._matchesPosition?.title?.length).toBeGreaterThan(0)
    expect(hl.hits[0]!._rankingScore).toBeGreaterThan(0)
  })

  test('filters: object, string, nested OR array, IN, range TO, and facets', async () => {
    // Object filter
    const byObj = await meilisearch.search(BOOKS, { q: '', filter: { author: 'Tolkien' }, sort: 'year:asc' })
    expect(ids(byObj)).toEqual(['1', '2'])

    // Nested array filter (AND of ORs)
    const byArr = await meilisearch.search(BOOKS, {
      q: '',
      filter: ["in_print = true", ["author = 'Tolkien'", "author = 'Herbert'"]],
      sort: 'year:asc',
    })
    expect(ids(byArr)).toEqual(['1', '2', '3'])

    // Range filter TO + facets
    const faceted = await meilisearch.search(BOOKS, {
      q: '',
      filter: 'year 1950 TO 1970',
      facets: ['author', 'genres'],
      sort: 'year:asc',
    })
    expect(ids(faceted)).toEqual(['2', '3', '6', '5'])
    expect(faceted.facetDistribution?.author).toMatchObject({ Tolkien: 1, Herbert: 1, 'Le Guin': 2 })

    // Facet search endpoint
    const fsearch = await raw('POST', `/indexes/${BOOKS}/facet-search`, KEY, { facetName: 'author', facetQuery: 'tol' })
    expect(fsearch.status).toBe(200)
    expect(fsearch.json.facetHits).toEqual([{ value: 'Tolkien', count: 2 }])
  })

  test('geo radius, bounding box, and distance sort surface _meta.geoDistanceMeters', async () => {
    const copenhagen = { lat: 55.6761, lng: 12.5683 }
    const near = await meilisearch.search(BOOKS, { q: '', geo: { field: 'shop', near: copenhagen, radiusKm: 10 } })
    expect(ids(near)).toEqual(['1', '6', '2'])
    expect(near.hits[0]!._meta?.geoDistanceMeters?.shop).toBe(0)
    const metres = near.hits[2]!._meta?.geoDistanceMeters?.shop!
    expect(metres).toBeGreaterThan(2500)
    expect(metres).toBeLessThan(3200)

    const box = await meilisearch.search(BOOKS, { q: '', geo: { field: 'shop', box: [59, 10, 61, 25], sort: false }, sort: 'year:asc' })
    expect(ids(box)).toEqual(['3', '5', '4'])

    const far = await meilisearch.search(BOOKS, { q: '', geo: { field: 'shop', near: copenhagen, sort: 'desc' }, limit: 1 })
    expect(ids(far)).toEqual(['5'])
  })

  test('multiSearch: separate results, federated union, and error propagation', async () => {
    const { results } = await meilisearch.multiSearch([
      { index: BOOKS, q: 'dune' },
      { index: BOOKS, q: 'hobbit' },
    ], { limit: 5 })
    expect(results.map(r => [r.index, r.hits?.map((h: any) => h.id)])).toEqual([
      [BOOKS, ['3']],
      [BOOKS, ['1']],
    ])

    const union = await meilisearch.multiSearch([
      { index: BOOKS, q: 'dune' },
      { index: BOOKS, q: 'hobbit' },
    ], { limit: 5 }, { union: true })
    expect(union.results).toEqual([])
    expect(ids(union.union!)).toEqual(expect.arrayContaining(['1', '3']))

    // Missing index fails the whole request (isolatedErrors = false)
    const failed = await meilisearch.multiSearch([
      { index: name('nope'), q: 'x' },
      { index: BOOKS, q: 'dune' },
    ])
    expect(failed.results.every(r => r.error !== undefined)).toBe(true)
  })

  test('all settings getters, updaters, synonyms, distinct, and resets', async () => {
    await meilisearch.updateSynonyms(BOOKS, { sorcerer: ['wizard'] })
    expect(await meilisearch.getSynonyms(BOOKS)).toEqual({ sorcerer: ['wizard'] })
    expect(ids(await meilisearch.search(BOOKS, { q: 'sorcerer' }))).toEqual(['6'])
    await meilisearch.resetSynonyms(BOOKS)
    expect(await meilisearch.getSynonyms(BOOKS)).toEqual({})

    await meilisearch.updateDistinctAttribute(BOOKS, 'author')
    expect(await meilisearch.getDistinctAttribute(BOOKS)).toBe('author')
    const distinct = await meilisearch.search(BOOKS, { q: '', sort: 'year:asc' })
    expect(distinct.hits.length).toBe(4)
    await meilisearch.resetDistinctAttribute(BOOKS)
    expect(await meilisearch.getDistinctAttribute(BOOKS)).toBeNull()

    await meilisearch.updatePagination(BOOKS, { maxTotalHits: 500 })
    expect(await meilisearch.getPagination(BOOKS)).toEqual({ maxTotalHits: 500 })
    await meilisearch.resetPagination(BOOKS)

    await meilisearch.updateFaceting(BOOKS, { maxValuesPerFacet: 50 })
    expect(await meilisearch.getFaceting(BOOKS)).toEqual({ maxValuesPerFacet: 50 })
    await meilisearch.resetFaceting(BOOKS)

    await meilisearch.updateTypoTolerance(BOOKS, { enabled: false })
    expect((await meilisearch.getTypoTolerance(BOOKS)).enabled).toBe(false)
    expect(ids(await meilisearch.search(BOOKS, { q: 'hobbti' }))).toEqual([])
    await meilisearch.resetTypoTolerance(BOOKS)
    expect((await meilisearch.getTypoTolerance(BOOKS)).enabled).toBe(true)

    await meilisearch.updateDictionary(BOOKS, ['Earthsea'])
    expect(await meilisearch.getDictionary(BOOKS)).toEqual(['Earthsea'])
    await meilisearch.resetDictionary(BOOKS)

    await meilisearch.updateRankingRules(BOOKS, ['sort', 'words', 'typo', 'proximity', 'attribute', 'exactness'])
    expect((await meilisearch.getRankingRules(BOOKS))[0]).toBe('sort')
    await meilisearch.resetRankingRules(BOOKS)

    await meilisearch.updateDisplayedAttributes(BOOKS, ['id', 'title'])
    expect(await meilisearch.getDisplayedAttributes(BOOKS)).toEqual(['id', 'title'])
    const projected = await meilisearch.search(BOOKS, { q: 'dune' })
    expect(Object.keys(projected.hits[0]!)).toEqual(expect.arrayContaining(['id', 'title']))
    expect(projected.hits[0]!.author).toBeUndefined()
    await meilisearch.resetDisplayedAttributes(BOOKS)
  })

  test('API keys and HS256 JWT tenant tokens via meilisearch/token', async () => {
    const key = await meilisearch.createSearchKey({ indexes: [BOOKS], description: `${RUN} search key` })
    expect(key.id.length).toBe(36)
    expect(key.value.length).toBeGreaterThan(16)
    expect(key.indexes).toEqual([BOOKS])

    const keys = await meilisearch.listSearchKeys()
    expect(keys.find(k => k.id === key.id)).toBeDefined()

    // Parent search key searches BOOKS, cannot write
    const ok = await raw('POST', `/indexes/${BOOKS}/search`, key.value, { q: 'dune' })
    expect(ok.status).toBe(200)
    expect(ids(ok.json)).toEqual(['3'])
    const deniedWrite = await raw('DELETE', `/indexes/${BOOKS}/documents`, key.value)
    expect(deniedWrite.status).toBe(403)

    // Tenant token generated with official `meilisearch/token`
    const token = await meilisearch.createScopedSearchKey(key.value, {
      parentKeyId: key.id,
      indexes: [BOOKS],
      filter: { author: 'Tolkien' },
      expiresAt: new Date(Date.now() + 3600_000),
    })
    const scoped = await raw('POST', `/indexes/${BOOKS}/search`, token, { q: '', sort: ['year:asc'] })
    expect(scoped.status).toBe(200)
    expect(ids(scoped.json)).toEqual(['1', '2'])

    // Combining tenant filter with caller filter
    const narrowed = await raw('POST', `/indexes/${BOOKS}/search`, token, { q: '', filter: 'year > 1940' })
    expect(narrowed.status).toBe(200)
    expect(ids(narrowed.json)).toEqual(['2'])

    // Revoking parent key invalidates both parent key and tenant token
    await meilisearch.revokeSearchKey(key.id)
    expect((await raw('POST', `/indexes/${BOOKS}/search`, key.value, { q: '' })).status).toBe(401)
    expect((await raw('POST', `/indexes/${BOOKS}/search`, token, { q: '' })).status).toBe(401)
  })

  test('metrics, swap-indexes, delete by id/filter/all, and deleteIndex', async () => {
    const m = await meilisearch.metrics()
    expect(m.documents).toBeGreaterThanOrEqual(6)
    expect(m.indexes.find(i => i.name === BOOKS)?.documents).toBe(6)

    // Swap indexes
    const ALT = name('alt')
    await meilisearch.createIndex(ALT, { primaryKey: 'id' })
    await meilisearch.addDocuments(ALT, [{ id: '99', title: 'Swapped' }])
    const swap = await raw('POST', '/swap-indexes', KEY, [{ indexes: [BOOKS, ALT] }])
    expect(swap.status).toBe(202)
    expect(ids(await meilisearch.search(BOOKS, { q: 'swapped' }))).toEqual(['99'])
    // Swap back
    await raw('POST', '/swap-indexes', KEY, [{ indexes: [BOOKS, ALT] }])
    expect(ids(await meilisearch.search(BOOKS, { q: 'hobbit' }))).toEqual(['1'])
    await meilisearch.deleteIndex(ALT)

    // Delete by filter, by id, and deleteAllDocuments
    await meilisearch.deleteDocuments(BOOKS, 'in_print = false')
    expect((await meilisearch.search(BOOKS, { q: '' })).estimatedTotalHits).toBe(4)

    await meilisearch.deleteDocument(BOOKS, 1)
    expect((await meilisearch.search(BOOKS, { q: '' })).estimatedTotalHits).toBe(3)

    await meilisearch.deleteAllDocuments(BOOKS)
    expect((await meilisearch.search(BOOKS, { q: '' })).estimatedTotalHits).toBe(0)

    await meilisearch.deleteIndex(BOOKS)
    await expect(meilisearch.getIndex(BOOKS)).rejects.toThrow(/not found/i)
  })
})
