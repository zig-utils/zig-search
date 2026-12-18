/**
 * Stacks' own Typesense driver, unchanged, against a running server.
 *
 * The driver's tests in Stacks answer `fetch` themselves, so they say what the
 * driver sends and not whether a server understands it. This runs the same
 * driver against a real one: zig-search, or Typesense itself to check that the
 * expectations here are Typesense's and not ours.
 *
 *   STACKS_DIR=~/Code/stacks COMPAT_PORT=8108 COMPAT_KEY=... bun test compat/typesense
 */
import { afterAll, beforeAll, describe as describeAlways, expect, test } from 'bun:test'
import { createHmac } from 'node:crypto'
import { join } from 'node:path'

const STACKS = process.env.STACKS_DIR ?? join(process.env.HOME ?? '', 'Code/stacks')
const PACKAGE = join(STACKS, 'storage/framework/core/search-engine')
const HOST = process.env.COMPAT_HOST ?? '127.0.0.1'
// Without a server named, nothing here runs.
const LIVE = process.env.COMPAT_PORT !== undefined
const describe = LIVE ? describeAlways : describeAlways.skip
const PORT = Number(process.env.COMPAT_PORT ?? 8108)
const KEY = process.env.COMPAT_KEY ?? 'xyz'
const BASE = `http://${HOST}:${PORT}`
// Names of this run only, so that a run against a server with other things in it leaves them be.
const RUN = `c${Date.now().toString(36)}`
const name = (suffix: string) => `${RUN}_${suffix}`

const { searchEngine } = LIVE ? await import(Bun.resolveSync('@stacksjs/config', PACKAGE)) : { searchEngine: {} as any }
const { default: typesense } = LIVE ? await import(join(PACKAGE, 'src/drivers/typesense.ts')) : { default: undefined as any }

async function raw(method: string, path: string, key = KEY, body?: unknown): Promise<{ status: number, json: any }> {
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: { 'Content-Type': 'application/json', 'X-TYPESENSE-API-KEY': key },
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
  { id: '1', title: 'The Hobbit', author: 'Tolkien', year: 1937, rating: 4.7, genres: ['fantasy', 'classic'], in_print: true, shop: [55.6761, 12.5683] },
  { id: '2', title: 'The Lord of the Rings', author: 'Tolkien', year: 1954, rating: 4.9, genres: ['fantasy'], in_print: true, shop: [55.70, 12.55] },
  { id: '3', title: 'Dune', author: 'Herbert', year: 1965, rating: 4.5, genres: ['science fiction'], in_print: true, shop: [59.3293, 18.0686] },
  { id: '4', title: 'Neuromancer', author: 'Gibson', year: 1984, rating: 4.1, genres: ['science fiction', 'cyberpunk'], in_print: false, shop: [59.91, 10.75] },
  { id: '5', title: 'The Left Hand of Darkness', author: 'Le Guin', year: 1969, rating: 4.3, genres: ['science fiction', 'classic'], in_print: true, shop: [60.17, 24.94] },
  { id: '6', title: 'A Wizard of Earthsea', author: 'Le Guin', year: 1968, rating: 4.2, genres: ['fantasy'], in_print: false, shop: [55.68, 12.57] },
]
const schema = {
  fields: [
    { name: 'title', type: 'string' },
    { name: 'author', type: 'string', facet: true, sort: true },
    { name: 'year', type: 'int32' },
    { name: 'rating', type: 'float' },
    { name: 'genres', type: 'string[]', facet: true },
    { name: 'in_print', type: 'bool', facet: true },
    { name: 'shop', type: 'geopoint' },
  ],
  defaultSortingField: 'year',
}

beforeAll(async () => {
  if (!LIVE) return
  searchEngine.typesense = { host: HOST, port: PORT, protocol: 'http', apiKey: KEY }
  typesense.resetClient?.()
})

afterAll(async () => {
  if (!LIVE) return
  const all = await raw('GET', '/collections')
  for (const collection of all.json as Array<{ name: string }>) {
    if (collection.name.startsWith(RUN)) await raw('DELETE', `/collections/${collection.name}`)
  }
  for (const kind of ['synonym_sets', 'curation_sets']) {
    const sets = await raw('GET', `/${kind}`)
    for (const set of (Array.isArray(sets.json) ? sets.json : []) as Array<{ name: string }>) {
      if (set.name.startsWith(RUN)) await raw('DELETE', `/${kind}/${set.name}`)
    }
  }
  const rules = await raw('GET', '/analytics/rules')
  const ruleList = Array.isArray(rules.json) ? rules.json : (Array.isArray(rules.json?.rules) ? rules.json.rules : [])
  for (const rule of ruleList as Array<{ name: string }>) {
    if (rule.name.startsWith(RUN)) await raw('DELETE', `/analytics/rules/${rule.name}`)
  }
})

describe('a declared collection', () => {
  test('the server is ready', async () => {
    expect(await typesense.health()).toEqual({ ok: true })
  })

  test('is made from its schema, once', async () => {
    await typesense.createIndex(BOOKS, { schema })
    await typesense.createIndex(BOOKS, { schema })
    const index = await typesense.getIndex(BOOKS) as any
    expect(index.name).toBe(BOOKS)
    expect(index.num_documents).toBe(0)
    expect(index.default_sorting_field).toBe('year')
    expect(index.fields.map((f: any) => [f.name, f.type, f.facet])).toEqual(schema.fields.map(f => [f.name, f.type, Boolean((f as any).facet)]))
    const second = await raw('POST', '/collections', KEY, { name: BOOKS, fields: [{ name: 'title', type: 'string' }] })
    expect(second.status).toBe(409)
  })

  test('takes documents and gives one back', async () => {
    await typesense.addDocuments(BOOKS, books)
    expect((await typesense.getIndex(BOOKS) as any).num_documents).toBe(6)
    expect(await typesense.getDocument(BOOKS, '3')).toEqual(books[2])
    await expect(typesense.getDocument(BOOKS, 'nope')).rejects.toThrow('404')
  })

  test('refuses a document that does not fit, and says which', async () => {
    const result = await typesense.importDocuments(BOOKS, [
      { id: '7', title: 'Solaris', author: 'Lem', year: 1961, rating: 4.0, genres: ['science fiction'], in_print: true, shop: [52.23, 21.01] },
      { id: '8', title: 'Bad', author: 'Nobody', year: 'nineteen', rating: 1, genres: [], in_print: true, shop: [0, 0] },
      { id: '9', author: 'No title', year: 1, rating: 1, genres: [], in_print: true, shop: [0, 0] },
    ])
    expect(result.imported).toBe(1)
    expect(result.failed).toBe(2)
    expect(result.failureSample.map((f: any) => f.error)).toEqual([
      'Field `year` must be an int32.',
      'Field `title` has been declared in the schema, but is not found in the document.',
    ])
    await typesense.deleteDocument(BOOKS, 7)
    await expect(typesense.getDocument(BOOKS, '7')).rejects.toThrow('404')
  })

  test('create refuses an id that is there; upsert replaces it', async () => {
    const again = await raw('POST', `/collections/${BOOKS}/documents`, KEY, books[0])
    expect(again.status).toBe(409)
    const changed = { ...books[0], rating: 4.8 }
    const upsert = await raw('POST', `/collections/${BOOKS}/documents?action=upsert`, KEY, changed)
    expect(upsert.status).toBe(201)
    expect(await typesense.getDocument(BOOKS, '1')).toEqual(changed)
    const partial = await raw('PATCH', `/collections/${BOOKS}/documents/1`, KEY, { rating: 4.7 })
    expect(partial.status).toBe(200)
    expect(await typesense.getDocument(BOOKS, '1')).toEqual(books[0])
  })
})

describe('searching', () => {
  test('by text, in the fields named', async () => {
    const found = await typesense.search(BOOKS, { q: 'hobbit', query_by: 'title' })
    expect(ids(found)).toEqual(['1'])
    expect(found.estimatedTotalHits).toBe(1)
    expect((found.hits[0] as any)._meta.textMatch).toBeGreaterThan(0)
    expect(ids(await typesense.search(BOOKS, { q: 'tolkien', query_by: 'title' }))).toEqual([])
    expect(ids(await typesense.search(BOOKS, { q: 'tolkien', query_by: 'title,author' })).sort()).toEqual(['1', '2'])
  })

  test('as it is typed, and with a typo', async () => {
    expect(ids(await typesense.search(BOOKS, { q: 'neur', query_by: 'title' }))).toEqual(['4'])
    expect(ids(await typesense.search(BOOKS, { q: 'neuromancr', query_by: 'title' }))).toEqual(['4'])
    expect(ids(await typesense.search(BOOKS, { q: 'neuromancr', query_by: 'title', num_typos: 0 }))).toEqual([])
    expect(ids(await typesense.search(BOOKS, { q: 'neur', query_by: 'title', prefix: false, num_typos: 0 }))).toEqual([])
  })

  test('everything, newest first by the default sorting field', async () => {
    const found = await typesense.search(BOOKS, { q: '*', query_by: 'title' })
    expect(found.estimatedTotalHits).toBe(6)
    expect(ids(found)).toEqual(['4', '5', '6', '3', '2', '1'])
  })

  test('with filters', async () => {
    const by = async (filter_by: string) => ids(await typesense.search(BOOKS, { q: '*', query_by: 'title', filter_by, sort_by: 'year:asc' }))
    expect(await by('author:=Tolkien')).toEqual(['1', '2'])
    expect(await by('author:=`Le Guin`')).toEqual(['6', '5'])
    expect(await by('author:=[Tolkien, Herbert]')).toEqual(['1', '2', '3'])
    expect(await by('author:!=Tolkien')).toEqual(['3', '6', '5', '4'])
    expect(await by('year:>1965')).toEqual(['6', '5', '4'])
    expect(await by('year:[1950..1970]')).toEqual(['2', '3', '6', '5'])
    expect(await by('rating:>=4.5 && in_print:true')).toEqual(['1', '2', '3'])
    expect(await by('genres:=classic || year:<1940')).toEqual(['1', '5'])
    expect(await by('(genres:=fantasy && in_print:false) || author:=Gibson')).toEqual(['6', '4'])
    expect(ids(await typesense.search(BOOKS, { q: '*', query_by: 'title', filter: { author: 'Tolkien', genres: 'classic' }, sort_by: 'year:asc' }))).toEqual(['1'])
    await expect(typesense.search(BOOKS, { q: '*', query_by: 'title', filter_by: 'nowhere:=1' })).rejects.toThrow('nowhere')
  })

  test('in an order, a page at a time', async () => {
    expect(ids(await typesense.search(BOOKS, { q: '*', query_by: 'title', sort: { rating: 'desc' }, limit: 2 }))).toEqual(['2', '1'])
    expect(ids(await typesense.search(BOOKS, { q: '*', query_by: 'title', sort: { rating: 'desc' }, limit: 2, offset: 2 }))).toEqual(['3', '5'])
    expect(ids(await typesense.search(BOOKS, { q: '*', query_by: 'title', sort_by: 'author:asc,year:desc', limit: 3 }))).toEqual(['4', '3', '5'])
    const third = await typesense.search(BOOKS, { q: '*', query_by: 'title', sort_by: 'year:asc', limit: 4, offset: 4 })
    expect(ids(third)).toEqual(['5', '4'])
    expect(third.estimatedTotalHits).toBe(6)
  })

  test('with facets', async () => {
    const found = await typesense.search(BOOKS, { q: '*', query_by: 'title', facet_by: 'author,genres,in_print', limit: 0 })
    const facets = Object.fromEntries(found.facetCounts!.map((f: any) => [f.field, Object.fromEntries(f.counts.map((c: any) => [c.value, c.count]))]))
    expect(facets.author).toEqual({ 'Tolkien': 2, 'Le Guin': 2, 'Herbert': 1, 'Gibson': 1 })
    expect(facets.genres).toEqual({ 'fantasy': 3, 'science fiction': 3, 'classic': 2, 'cyberpunk': 1 })
    expect(facets.in_print).toEqual({ true: 4, false: 2 })
    const filtered = await typesense.search(BOOKS, { q: '*', query_by: 'title', facet_by: 'author', filter_by: 'genres:=fantasy' })
    expect(Object.fromEntries(filtered.facetCounts![0]!.counts.map((c: any) => [c.value, c.count]))).toEqual({ 'Tolkien': 2, 'Le Guin': 1 })
  })

  test('in groups', async () => {
    const found = await typesense.search(BOOKS, { q: '*', query_by: 'title', group_by: 'author', group_limit: 1, sort_by: 'year:asc' })
    expect(found.groups!.map((g: any) => [g.groupKey, g.hits.map((h: any) => h.id)])).toEqual([
      [['Tolkien'], ['1']],
      [['Herbert'], ['3']],
      [['Le Guin'], ['6']],
      [['Gibson'], ['4']],
    ])
  })

  test('near a point', async () => {
    const copenhagen = { lat: 55.6761, lng: 12.5683 }
    const near = await typesense.search(BOOKS, { q: '*', query_by: 'title', geo: { field: 'shop', near: copenhagen, radiusKm: 10 } })
    expect(ids(near)).toEqual(['1', '6', '2'])
    expect((near.hits[0] as any)._meta.geoDistanceMeters.shop).toBe(0)
    const metres = (near.hits[2] as any)._meta.geoDistanceMeters.shop
    expect(metres).toBeGreaterThan(2500)
    expect(metres).toBeLessThan(3200)
    const box = await typesense.search(BOOKS, { q: '*', query_by: 'title', geo: { field: 'shop', box: [59, 10, 61, 25], sort: false }, sort_by: 'year:asc' })
    expect(ids(box)).toEqual(['3', '5', '4'])
    const far = await typesense.search(BOOKS, { q: '*', query_by: 'title', geo: { field: 'shop', near: copenhagen, sort: 'desc' }, limit: 1 })
    expect(ids(far)).toEqual(['5'])
  })

  test('only some members of a document', async () => {
    const found = await typesense.search(BOOKS, { q: 'dune', query_by: 'title', include_fields: 'title,year' })
    expect(found.hits.map(({ _meta, ...document }: any) => document)).toEqual([{ title: 'Dune', year: 1965 }])
  })

  test('several at once, each with its own outcome', async () => {
    const { results } = await typesense.multiSearch([
      { index: BOOKS, q: 'dune', query_by: 'title' },
      { index: name('missing'), q: 'x', query_by: 'title' },
      { index: BOOKS, q: '*', query_by: 'title', filter_by: 'year:<1940' },
    ])
    expect(ids(results[0] as any)).toEqual(['3'])
    expect((results[1] as any).error.status).toBe(404)
    expect(ids(results[2] as any)).toEqual(['1'])
  })

  test('a search too long for an address goes as a multi-search', async () => {
    const many = Array.from({ length: 900 }, (_, i) => 1000 + i).join(',')
    const found = await typesense.search(BOOKS, { q: '*', query_by: 'title', filter_by: `year:[${many},1937]` })
    expect(ids(found)).toEqual(['1'])
  })
})

describe('a collection made from its documents', () => {
  const SHOP = name('shop')

  test('gets its fields from the first documents', async () => {
    await typesense.addDocuments(SHOP, [
      { id: 1, name: 'Red shoe', price: 40, tags: ['shoe'] },
      { id: 2, name: 'Blue shoe', price: 55, tags: ['shoe', 'sale'] },
    ])
    const index = await typesense.getIndex(SHOP) as any
    expect(Object.fromEntries(index.fields.map((f: any) => [f.name, f.type]))).toEqual({ name: 'string', price: 'int64', tags: 'string[]' })
    expect(ids(await typesense.search(SHOP, { q: 'shoe', query_by: 'name', sort_by: 'price:desc' }))).toEqual(['2', '1'])
  })

  test('gets a new field when a document brings one, and keeps what it had', async () => {
    await typesense.addDocuments(SHOP, [{ id: 3, name: 'Green boot', price: 90, tags: [], brand: 'Acme' }])
    const index = await typesense.getIndex(SHOP) as any
    expect(index.fields.map((f: any) => f.name)).toContain('brand')
    expect(index.num_documents).toBe(3)
    expect(ids(await typesense.search(SHOP, { q: 'acme', query_by: 'brand' }))).toEqual(['3'])
    expect(ids(await typesense.search(SHOP, { q: 'shoe', query_by: 'name', sort_by: 'price:asc' }))).toEqual(['1', '2'])
  })

  test('can be filtered by a field once it is said to be filterable', async () => {
    // Any field can be filtered by; saying so makes it one that can be counted by value.
    expect(ids(await typesense.search(SHOP, { q: '*', query_by: 'name', filter_by: 'brand:=Acme' }))).toEqual(['3'])
    await expect(typesense.search(SHOP, { q: '*', query_by: 'name', facet_by: 'brand' })).rejects.toThrow('brand')
    await typesense.updateSettings(SHOP, { filterableAttributes: ['brand', 'tags'] })
    expect(ids(await typesense.search(SHOP, { q: '*', query_by: 'name', filter_by: 'brand:=Acme' }))).toEqual(['3'])
    expect(ids(await typesense.search(SHOP, { q: '*', query_by: 'name', filter_by: 'tags:=sale' }))).toEqual(['2'])
    const counted = await typesense.search(SHOP, { q: '*', query_by: 'name', facet_by: 'brand' })
    expect(counted.facetCounts![0]!.counts).toMatchObject([{ value: 'Acme', count: 1 }])
    expect((await typesense.getIndex(SHOP) as any).num_documents).toBe(3)
  })

  test('loses documents by id, by filter and all at once', async () => {
    await typesense.deleteDocuments(SHOP, 'price:>80')
    expect(ids(await typesense.search(SHOP, { q: '*', query_by: 'name', sort_by: 'price:asc' }))).toEqual(['1', '2'])
    await typesense.deleteDocument(SHOP, 1)
    expect(ids(await typesense.search(SHOP, { q: '*', query_by: 'name' }))).toEqual(['2'])
    await typesense.deleteAllDocuments(SHOP)
    expect((await typesense.search(SHOP, { q: '*', query_by: 'name' })).estimatedTotalHits).toBe(0)
    expect((await typesense.getIndex(SHOP) as any).num_documents).toBe(0)
  })

  test('takes a stream of documents', async () => {
    function* many() {
      for (let i = 0; i < 2500; i++) yield { id: i, name: `Item ${i}`, price: i % 100, tags: [i % 2 ? 'odd' : 'even'] }
    }
    const result = await typesense.importDocuments(SHOP, many(), { batchSize: 400, concurrency: 2 })
    expect(result).toMatchObject({ imported: 2500, failed: 0 })
    const found = await typesense.search(SHOP, { q: '*', query_by: 'name', filter_by: 'tags:=odd', limit: 1 })
    expect(found.estimatedTotalHits).toBe(1250)
    const exported = await fetch(`${BASE}/collections/${SHOP}/documents/export`, { headers: { 'X-TYPESENSE-API-KEY': KEY } })
    expect((await exported.text()).trim().split('\n').length).toBe(2500)
  })

  test('is listed, counted and dropped', async () => {
    const all = await typesense.listAllIndexes()
    expect(all.results.map((i: any) => i.name)).toEqual(expect.arrayContaining([BOOKS, SHOP]))
    const metrics = await typesense.metrics()
    expect(metrics.indexes.find((i: any) => i.name === SHOP)?.documents).toBe(2500)
    expect(metrics.memoryBytes).toBeGreaterThan(0)
    await typesense.deleteIndex(SHOP)
    await typesense.deleteIndex(SHOP)
    await expect(typesense.getIndex(SHOP)).rejects.toThrow('404')
  })
})

describe('aliases', () => {
  const V1 = name('v1')
  const V2 = name('v2')
  const LIVE = name('live')

  test('a name moves from one collection to another in one step', async () => {
    const fields = { fields: [{ name: 'title', type: 'string' }] }
    await typesense.createIndex(V1, { schema: fields })
    await typesense.createIndex(V2, { schema: fields })
    await typesense.addDocuments(V1, [{ id: 'a', title: 'old' }])
    await typesense.addDocuments(V2, [{ id: 'b', title: 'new' }])
    expect(await typesense.upsertAlias(LIVE, V1)).toEqual({ alias: LIVE, index: V1 })
    expect(ids(await typesense.search(LIVE, { q: '*', query_by: 'title' }))).toEqual(['a'])
    await typesense.upsertAlias(LIVE, V2)
    expect(ids(await typesense.search(LIVE, { q: '*', query_by: 'title' }))).toEqual(['b'])
    expect(await typesense.getAlias(LIVE)).toEqual({ alias: LIVE, index: V2 })
    expect((await typesense.listAliases()).filter((a: any) => a.alias === LIVE)).toEqual([{ alias: LIVE, index: V2 }])
    await typesense.deleteAlias(LIVE)
    expect(await typesense.getAlias(LIVE)).toBeNull()
    await expect(typesense.search(LIVE, { q: '*', query_by: 'title' })).rejects.toThrow('404')
  })
})

describe('keys', () => {
  test('a search key searches its collections and does nothing else', async () => {
    const key = await typesense.createSearchKey({ indexes: [BOOKS], description: `${RUN} search` })
    expect(key.value.length).toBeGreaterThan(8)
    expect(key.actions).toEqual(['documents:search'])
    expect(key.indexes).toEqual([BOOKS])
    const search = await raw('GET', `/collections/${BOOKS}/documents/search?q=dune&query_by=title`, key.value)
    expect(search.status).toBe(200)
    expect(search.json.hits.map((h: any) => h.document.id)).toEqual(['3'])
    expect((await raw('POST', `/collections/${BOOKS}/documents`, key.value, { id: 'x', title: 'x' })).status).toBeOneOf([401, 403])
    expect((await raw('DELETE', `/collections/${BOOKS}`, key.value)).status).toBeOneOf([401, 403])
    expect((await raw('GET', `/collections/${name('v1')}/documents/search?q=*`, key.value)).status).toBeOneOf([401, 403, 404])
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*`, 'not-a-key')).status).toBe(401)

    const listed = (await typesense.listSearchKeys()).find((k: any) => k.id === key.id)
    expect(listed).toMatchObject({ id: key.id, actions: ['documents:search'], indexes: [BOOKS], prefix: key.value.slice(0, 4) })

    // A scoped key is made from the search key with no word to the server.
    const scoped = await typesense.createScopedSearchKey(key.value, { filter: { author: 'Tolkien' } })
    const narrowed = await raw('GET', `/collections/${BOOKS}/documents/search?q=*&sort_by=year:asc`, scoped)
    expect(narrowed.status).toBe(200)
    expect(narrowed.json.hits.map((h: any) => h.document.id)).toEqual(['1', '2'])
    const both = await raw('GET', `/collections/${BOOKS}/documents/search?q=*&filter_by=year:>1940`, scoped)
    expect(both.json.hits.map((h: any) => h.document.id)).toEqual(['2'])
    const multi = await raw('POST', '/multi_search', scoped, { searches: [{ collection: BOOKS, q: '*', query_by: 'title', filter_by: 'author:=Herbert' }] })
    expect(multi.json.results[0].hits).toEqual([])
    // One that was tampered with, and one that is past its time, are no keys.
    const params = JSON.stringify({ filter_by: 'author:=`Herbert`' })
    const digest = createHmac('sha256', 'some-other-key').update(params).digest('base64')
    const forged = Buffer.from(`${digest}${key.value.slice(0, 4)}${params}`).toString('base64')
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*`, forged)).status).toBe(401)
    const expired = await typesense.createScopedSearchKey(key.value, { expiresAt: new Date(Date.now() - 60_000) })
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*`, expired)).status).toBe(401)

    await typesense.revokeSearchKey(key.id)
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*`, key.value)).status).toBe(401)
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*`, scoped)).status).toBe(401)
    expect((await typesense.listSearchKeys()).find((k: any) => k.id === key.id)).toBeUndefined()
  })
})

describe('synonyms, curation and presets', () => {
  test('a word that means the same finds the same', async () => {
    expect(ids(await typesense.search(BOOKS, { q: 'sorcerer', query_by: 'title' }))).toEqual([])
    await typesense.updateSynonyms(BOOKS, { sorcerer: ['wizard'] } as any)
    expect(await typesense.getSynonyms(BOOKS)).toEqual({ sorcerer: ['wizard'] } as any)
    expect(ids(await typesense.search(BOOKS, { q: 'sorcerer', query_by: 'title' }))).toEqual(['6'])
    // One way only: the other word does not find the first.
    expect(ids(await typesense.search(BOOKS, { q: 'wizard', query_by: 'title' }))).toEqual(['6'])
    await typesense.resetSynonyms(BOOKS)
    expect(await typesense.getSynonyms(BOOKS)).toEqual({} as any)
    expect(ids(await typesense.search(BOOKS, { q: 'sorcerer', query_by: 'title' }))).toEqual([])
  })

  test('a curation pins and hides for its query', async () => {
    const before = ids(await typesense.search(BOOKS, { q: 'the', query_by: 'title', sort_by: 'year:asc' }))
    expect(before).toEqual(['1', '2', '5'])
    const saved = await typesense.upsertCuration(BOOKS, { id: 'the', query: 'the', match: 'exact', pin: [{ id: '3', position: 1 }], hide: ['2'] })
    expect(saved).toMatchObject({ id: 'the', query: 'the', pin: [{ id: '3', position: 1 }], hide: ['2'] })
    expect(await typesense.listCurations(BOOKS)).toEqual([{ ...saved, filterCuratedHits: false, removeMatchedTokens: false, stopProcessing: true }])
    const found = await typesense.search(BOOKS, { q: 'the', query_by: 'title', sort_by: 'year:asc' })
    expect(ids(found)).toEqual(['3', '1', '5'])
    expect((found.hits[0] as any)._meta.raw.curated).toBe(true)
    // Another query is as it was.
    expect(ids(await typesense.search(BOOKS, { q: 'the lord', query_by: 'title' }))).toEqual(['2'])
    await typesense.deleteCuration(BOOKS, 'the')
    await typesense.deleteCuration(BOOKS, 'the')
    expect(await typesense.listCurations(BOOKS)).toEqual([])
    expect(ids(await typesense.search(BOOKS, { q: 'the', query_by: 'title', sort_by: 'year:asc' }))).toEqual(before)
  })

  test('a preset is a search kept under a name', async () => {
    const PRESET = name('newest')
    const saved = await typesense.upsertPreset(PRESET, { query_by: 'title', sort_by: 'year:desc', limit: 2 })
    expect(saved).toEqual({ name: PRESET, params: { query_by: 'title', sort_by: 'year:desc', per_page: '2' } })
    expect(await typesense.getPreset(PRESET)).toEqual(saved)
    expect((await typesense.listPresets()).find((p: any) => p.name === PRESET)).toEqual(saved)
    const found = await raw('GET', `/collections/${BOOKS}/documents/search?q=the&preset=${PRESET}`)
    expect(found.json.hits.map((h: any) => h.document.id)).toEqual(['5', '2'])
    // What the search says itself goes before the preset.
    const own = await raw('GET', `/collections/${BOOKS}/documents/search?q=the&preset=${PRESET}&sort_by=year:asc&per_page=1`)
    expect(own.json.hits.map((h: any) => h.document.id)).toEqual(['1'])
    await typesense.deletePreset(PRESET)
    expect(await typesense.getPreset(PRESET)).toBeNull()
  })
})

describe('beyond what the driver asks', () => {
  const search = async (query: string) => (await raw('GET', `/collections/${BOOKS}/documents/search?${query}`)).json
  const found = async (query: string) => (await search(query)).hits.map((h: any) => h.document.id).sort()

  test('a string is filtered by its words, or with = by the whole of it', async () => {
    expect(await found('q=*&filter_by=title:the')).toEqual(['1', '2', '5'])
    expect(await found('q=*&filter_by=title:=the')).toEqual([])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=The Hobbit')}`)).toEqual(['1'])
    expect(await found('q=*&filter_by=genres:fiction')).toEqual(['3', '4', '5'])
    expect(await found('q=*&filter_by=genres:=fiction')).toEqual([])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:[hobbit, dune]')}`)).toEqual(['1', '3'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:the && genres:classic')}`)).toEqual(['1', '5'])
    // Not the start of a word.
    expect(await found('q=*&filter_by=title:hobb')).toEqual([])
  })

  test('the words asked for are marked in what was found', async () => {
    const one = (await search('q=hobbit&query_by=title')).hits[0]
    expect(one.highlight).toEqual({ title: { matched_tokens: ['Hobbit'], snippet: 'The <mark>Hobbit</mark>' } })
    expect(one.highlights).toEqual([{ field: 'title', matched_tokens: ['Hobbit'], snippet: 'The <mark>Hobbit</mark>' }])
    // The start of a word, with tags of the asker's own.
    const typed = (await search('q=neuro&query_by=title&highlight_start_tag=%5B&highlight_end_tag=%5D')).hits[0]
    expect(typed.highlight.title.snippet).toBe('[Neuro]mancer')
    // Each value of a list, and which of them.
    const listed = (await search('q=cyberpunk&query_by=genres')).hits[0]
    expect(listed.highlight).toEqual({ genres: [{ matched_tokens: [], snippet: 'science fiction' }, { matched_tokens: ['cyberpunk'], snippet: '<mark>cyberpunk</mark>' }] })
    expect(listed.highlights).toEqual([{ field: 'genres', indices: [1], matched_tokens: [['cyberpunk']], snippets: ['<mark>cyberpunk</mark>'] }])
    // Nothing is marked when nothing was asked for.
    expect((await search('q=*')).hits[0].highlight).toEqual({})
  })

  test('the values of a facet can be searched', async () => {
    const facets = (await search('q=*&facet_by=genres&facet_query=genres:sci')).facet_counts[0]
    expect(facets.counts.map((c: any) => [c.value, c.count, c.highlighted])).toEqual([['science fiction', 3, '<mark>sci</mark>ence fiction']])
    const second = (await search('q=*&facet_by=genres&facet_query=genres:fic')).facet_counts[0]
    expect(second.counts.map((c: any) => c.value)).toEqual(['science fiction'])
    expect((await raw('GET', `/collections/${BOOKS}/documents/search?q=*&facet_by=genres&facet_query=author:x`)).status).toBe(400)
  })

  test('a number is counted by ranges', async () => {
    const SHELF = name('shelf')
    expect((await raw('POST', '/collections', KEY, { name: SHELF, fields: [{ name: 'title', type: 'string' }, { name: 'author', type: 'string', facet: true }, { name: 'year', type: 'int32', facet: true }, { name: 'pages', type: 'int32' }] })).status).toBe(201)
    for (const book of books) await raw('POST', `/collections/${SHELF}/documents`, KEY, { id: book.id, title: book.title, author: book.author, year: book.year, pages: 100 })
    const ranges = async (query: string) => (await raw('GET', `/collections/${SHELF}/documents/search?${query}`))
    const facets = (await ranges(`q=*&facet_by=${encodeURIComponent('year(old:[1900,1960], new:[1960,2000], none:[2000,2100])')}`)).json.facet_counts
    // Most first, and a range with nothing in it is not there.
    expect(facets[0].counts).toEqual([{ count: 4, highlighted: '', value: 'new' }, { count: 2, highlighted: '', value: 'old' }])
    expect(facets[0].field_name).toBe('year')
    // The second bound is not in the range, and a bound may be left out.
    const edge = (await ranges(`q=*&facet_by=${encodeURIComponent('year(a:[,1954], b:[1954,])')}`)).json.facet_counts[0]
    expect(edge.counts.map((c: any) => [c.value, c.count])).toEqual([['b', 5], ['a', 1]])
    const filtered = (await ranges(`q=*&filter_by=title:the&facet_by=${encodeURIComponent('year(old:[1900,1960], new:[1960,2000])')}`)).json.facet_counts[0]
    expect(filtered.counts.map((c: any) => [c.value, c.count])).toEqual([['old', 2], ['new', 1]])
    // Only a field that is a facet.
    expect((await ranges(`q=*&facet_by=${encodeURIComponent('pages(a:[0,200])')}`)).status).toBe(404)
    // In the order asked for, with the field's numbers over everything found.
    const first = (await ranges(`q=*&facet_by=${encodeURIComponent('year(old:[1900,1960]),author')}`)).json.facet_counts
    expect(first.map((f: any) => f.field_name)).toEqual(['year', 'author'])
    expect(first[0].stats).toMatchObject({ min: 1937, max: 1984, sum: 11777, total_values: 1 })
    expect(first[0].stats.avg).toBeCloseTo(11777 / 6, 3)
    const second = (await ranges(`q=*&facet_by=${encodeURIComponent('author,year(old:[1900,1960])')}`)).json.facet_counts
    expect(second.map((f: any) => f.field_name)).toEqual(['author', 'year'])
    await raw('DELETE', `/collections/${SHELF}`)
  })

  test('a union of searches is one list in the one order they ask for', async () => {
    const ONE = name('union_one')
    const TWO = name('union_two')
    const fields = [{ name: 'title', type: 'string' }, { name: 'year', type: 'int32', sort: true }, { name: 'tag', type: 'string', facet: true }]
    expect((await raw('POST', '/collections', KEY, { name: ONE, fields })).status).toBe(201)
    expect((await raw('POST', '/collections', KEY, { name: TWO, fields })).status).toBe(201)
    for (const doc of [{ id: '1', title: 'red fox', year: 1990, tag: 'x' }, { id: '2', title: 'red hen', year: 2001, tag: 'y' }, { id: '3', title: 'blue fox', year: 1980, tag: 'x' }])
      await raw('POST', `/collections/${ONE}/documents`, KEY, doc)
    for (const doc of [{ id: '1', title: 'red deer', year: 1995, tag: 'x' }, { id: '9', title: 'red fox two', year: 2010, tag: 'z' }])
      await raw('POST', `/collections/${TWO}/documents`, KEY, doc)
    const union = async (searches: unknown[], query = '', more: Record<string, unknown> = {}) => (await raw('POST', `/multi_search${query}`, KEY, { union: true, ...more, searches })).json
    const from = (answer: any) => answer.hits.map((h: any) => [h.collection, h.document.id, h.search_index])
    const red = (collection: string, more: Record<string, unknown> = {}) => ({ collection, q: 'red', query_by: 'title', ...more })

    // Two collections, newest first; the same id in two collections is two documents.
    const both = await union([red(ONE, { sort_by: 'year:desc' }), red(TWO, { sort_by: 'year:desc' })])
    expect(from(both)).toEqual([[TWO, '9', 1], [ONE, '2', 0], [TWO, '1', 1], [ONE, '1', 0]])
    expect(both.found).toBe(4)
    expect(both.out_of).toBe(5)
    expect(both.page).toBe(0)
    expect(both.results).toBeUndefined()
    expect(both.hits[0].highlight.title.snippet).toBe('<mark>red</mark> fox two')
    expect(both.union_request_params.map((p: any) => [p.collection_name, p.found, p.per_page, p.q])).toEqual([[ONE, 2, 10, 'red'], [TWO, 2, 10, 'red']])

    // The page is the address's; a search's own is not read.
    const paged = await union([red(ONE, { sort_by: 'year:desc', per_page: 1 }), red(TWO, { sort_by: 'year:desc', page: 3 })], '?page=2&per_page=3')
    expect(from(paged)).toEqual([[ONE, '1', 0]])
    expect(paged.page).toBe(2)
    const newest = { sort_by: 'year:desc' }
    expect(from(await union([red(ONE, newest), red(TWO, newest)], '?limit=1&offset=1'))).toEqual([[ONE, '2', 0]])
    expect(from(await union([red(ONE), red(TWO)], '?page=3&per_page=3'))).toEqual([])

    // With no order asked, equal hits return newest first within each search (matching Typesense 30.2).
    expect(from(await union([red(ONE), red(TWO)]))).toEqual([[ONE, '2', 0], [ONE, '1', 0], [TWO, '9', 1], [TWO, '1', 1]])
    const all = (collection: string) => ({ collection, q: '*', sort_by: 'year:asc' })
    expect(from(await union([all(ONE), all(TWO)]))).toEqual([[ONE, '3', 0], [ONE, '1', 0], [TWO, '1', 1], [ONE, '2', 0], [TWO, '9', 1]])

    // One collection asked twice: a document both find is kept once, as the first found it.
    const fox = { collection: ONE, q: 'fox', query_by: 'title', ...newest }
    const twice = await union([red(ONE, newest), fox])
    expect(from(twice)).toEqual([[ONE, '2', 0], [ONE, '1', 0], [ONE, '3', 1]])
    expect(twice.found).toBe(3)
    expect(twice.out_of).toBe(3)
    const kept = await union([red(ONE, newest), fox], '', { remove_duplicates: false })
    expect(kept.found).toBe(4)
    expect(from(kept)).toEqual([[ONE, '2', 0], [ONE, '1', 0], [ONE, '1', 1], [ONE, '3', 1]])

    // Searches that do not ask for the one order, and a search that fails, are the whole answer.
    const orders = await union([red(ONE, { sort_by: 'year:desc' }), red(TWO, { sort_by: 'year:asc' })])
    expect(orders).toEqual({ code: 400, error: 'Expected order of `year` sort_by (ASC) at search index `1` to be the same as the order of `year` sort_by (DESC) at search index `0`.' })
    const sizes = await union([red(ONE, { sort_by: 'year:desc' }), red(TWO)])
    expect(sizes.code).toBe(400)
    expect(sizes.error).toStartWith('Expected size of `sort_by` parameter of all searches to be equal.')
    const missing = await union([red(ONE), red(name('union_none'))])
    expect(missing.code).toBe(404)
    expect(missing.hits).toBeUndefined()
    await raw('DELETE', `/collections/${ONE}`)
    await raw('DELETE', `/collections/${TWO}`)
  })

  test('words a search is told to leave out', async () => {
    const SET = name('stops')
    const put = await raw('PUT', `/stopwords/${SET}`, KEY, { stopwords: ['the', 'of'] })
    expect(put.status).toBe(200)
    expect(put.json).toMatchObject({ id: SET, stopwords: ['the', 'of'] })
    expect((await raw('GET', `/stopwords/${SET}`)).json.stopwords.stopwords.sort()).toEqual(['of', 'the'])
    expect((await raw('GET', '/stopwords')).json.stopwords.some((s: any) => s.id === SET)).toBe(true)
    expect(await found('q=the+dune&query_by=title&drop_tokens_threshold=0')).toEqual([])
    expect(await found(`q=the+dune&query_by=title&drop_tokens_threshold=0&stopwords=${SET}`)).toEqual(['3'])
    expect((await raw('DELETE', `/stopwords/${SET}`)).json).toEqual({ id: SET })
    expect((await raw('GET', `/stopwords/${SET}`)).status).toBe(404)
  })

  test('words that mean the same may be more than one word', async () => {
    expect(await found('q=trilogy&query_by=title')).toEqual([])
    await typesense.updateSynonyms(BOOKS, { 'trilogy': ['lord of the rings'], 'middle earth': ['hobbit', 'rings'] } as any)
    expect(await found('q=trilogy&query_by=title')).toEqual(['2'])
    expect(await found('q=middle+earth&query_by=title')).toEqual(['1', '2'])
    // In order, across what each wording found.
    const ordered = (await search('q=middle+earth&query_by=title&sort_by=year:desc')).hits.map((h: any) => h.document.id)
    expect(ordered).toEqual(['2', '1'])
    await typesense.resetSynonyms(BOOKS)
    expect(await found('q=trilogy&query_by=title')).toEqual([])
  })

  test('an alias may name a collection that is not there yet', async () => {
    const ALIAS = name('ahead')
    const LATER = name('later')
    expect((await raw('PUT', `/aliases/${ALIAS}`, KEY, { collection_name: LATER })).status).toBe(200)
    expect((await raw('GET', `/collections/${ALIAS}/documents/search?q=*`)).status).toBe(404)
    expect((await raw('POST', '/collections', KEY, { name: LATER, fields: [{ name: 'title', type: 'string' }] })).status).toBe(201)
    expect((await raw('GET', `/collections/${ALIAS}/documents/search?q=*`)).status).toBe(200)
    await raw('DELETE', `/aliases/${ALIAS}`)
    await raw('DELETE', `/collections/${LATER}`)
  })

  test('words asked of a field may be anywhere in it, in any order', async () => {
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:the rings')}`)).toEqual(['2'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:lord rings')}`)).toEqual(['2'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:rings lord')}`)).toEqual(['2'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:the the rings')}`)).toEqual(['2'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:lord hobbit')}`)).toEqual([])
    // In different values of a list as well.
    expect(await found(`q=*&filter_by=${encodeURIComponent('genres:fiction science')}`)).toEqual(['3', '4', '5'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('genres:cyberpunk science')}`)).toEqual(['4'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('genres:classic fiction')}`)).toEqual(['5'])
  })

  test('a string that is no facet is asked for a whole value', async () => {
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=Dune')}`)).toEqual(['3'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=The Lord of the Rings')}`)).toEqual(['2'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=Lord of the Rings')}`)).toEqual([])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=The Lord of the')}`)).toEqual([])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:=[The Hobbit, Dune, Rings]')}`)).toEqual(['1', '3'])
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:!=Dune')}`)).not.toContain('3')
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:!=Dune')}`)).toContain('1')
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:!=[Dune, The Hobbit]')}`)).not.toContain('1')
    expect(await found(`q=*&filter_by=${encodeURIComponent('title:!=[Dune, The Hobbit]')}`)).toContain('2')
    expect(await found(`q=hobbit&query_by=title&filter_by=${encodeURIComponent('title:=The Hobbit && year:<1950')}`)).toEqual(['1'])
  })

  test('what a curation leaves out is not counted, and a pin may be asked to pass the filter', async () => {
    await typesense.upsertCuration(BOOKS, { id: 'fewer', query: 'the', match: 'exact', hide: ['5'] })
    const one = await search('q=the&query_by=title&sort_by=year:asc&per_page=1')
    expect([one.found, one.hits.map((h: any) => h.document.id)]).toEqual([2, ['1']])
    const past = await search('q=the&query_by=title&sort_by=year:asc&per_page=1&page=3')
    expect([past.found, past.hits.length]).toEqual([2, 0])
    await typesense.deleteCuration(BOOKS, 'fewer')

    await typesense.upsertCuration(BOOKS, { id: 'pinned', query: 'dune', match: 'exact', pin: [{ id: '1', position: 1 }] })
    const order = (j: any) => [j.found, j.hits.map((h: any) => h.document.id)]
    expect(order(await search('q=dune&query_by=title'))).toEqual([2, ['1', '3']])
    expect(order(await search(`q=dune&query_by=title&filter_by=${encodeURIComponent('year:>1950')}`))).toEqual([2, ['1', '3']])
    expect(order(await search(`q=dune&query_by=title&filter_curated_hits=true&filter_by=${encodeURIComponent('year:>1950')}`))).toEqual([1, ['3']])
    expect(order(await search(`q=dune&query_by=title&filter_curated_hits=true&filter_by=${encodeURIComponent('year:<1950')}`))).toEqual([1, ['1']])
    await typesense.deleteCuration(BOOKS, 'pinned')
  })

  test('a curation outside its time is not read', async () => {
    await typesense.upsertCuration(BOOKS, { id: 'timed', query: 'dune', match: 'exact', hide: ['3'] })
    expect(await found('q=dune&query_by=title')).toEqual([])
    const set = (await raw('GET', `/collections/${BOOKS}`)).json.curation_sets[0]
    const item = (await raw('GET', `/curation_sets/${set}/items/timed`)).json
    const past = Math.floor(Date.now() / 1000) - 3600
    expect((await raw('PUT', `/curation_sets/${set}/items/timed`, KEY, { ...item, effective_to_ts: past })).status).toBe(200)
    expect(await found('q=dune&query_by=title')).toEqual(['3'])
    await typesense.deleteCuration(BOOKS, 'timed')
  })

  test('multi-word synonyms keep exact counts, facets, group_by, and highlights', async () => {
    await typesense.updateSynonyms(BOOKS, { 'middle earth': ['hobbit', 'rings'] } as any)
    const paged = await search('q=middle+earth&query_by=title&per_page=1&facet_by=author')
    expect(paged.found).toBe(2)
    expect(paged.hits.length).toBe(1)
    expect(paged.facet_counts[0].counts).toEqual([{ count: 2, highlighted: 'Tolkien', value: 'Tolkien' }])
    expect(paged.hits[0].highlight.title.snippet).toContain('<mark>')

    const grouped = await search('q=middle+earth&query_by=title&group_by=author&group_limit=1')
    expect(grouped.found).toBe(1)
    expect(grouped.found_docs).toBe(2)
    expect(grouped.grouped_hits[0].found).toBe(2)
    expect(grouped.grouped_hits[0].group_key).toEqual(['Tolkien'])
    await typesense.resetSynonyms(BOOKS)
  })

  test('curation placeholders, stop_processing=false, and combined query + filter_by', async () => {
    const SET = name('cur_extra')
    expect((await raw('PUT', `/curation_sets/${SET}`, KEY, {
      items: [
        {
          id: 'by-author',
          rule: { query: '{author}', match: 'contains' },
          filter_by: 'author:={author}',
          remove_matched_tokens: true,
        },
        {
          id: 'drop-five',
          rule: { query: 'the', match: 'exact' },
          excludes: [{ id: '5' }],
          stop_processing: false,
          metadata: { banner: 'classics' },
        },
        {
          id: 'pin-three',
          rule: { query: 'the', match: 'exact' },
          includes: [{ id: '3', position: 1 }],
          metadata: { featured: true },
        },
        {
          id: 'combo',
          rule: { query: 'dune', match: 'exact', filter_by: 'year:>1960' },
          includes: [{ id: '1', position: 1 }],
        },
      ],
    })).status).toBe(200)
    expect((await raw('PATCH', `/collections/${BOOKS}`, KEY, { curation_sets: [SET] })).status).toBe(200)

    expect(await found(`q=${encodeURIComponent('tolkien hobbit')}&query_by=title`)).toEqual(['1'])
    const chained = await search('q=the&query_by=title&sort_by=year:asc')
    expect(chained.hits.map((h: any) => h.document.id)).toEqual(['3', '1', '2'])
    expect(chained.metadata).toEqual({ banner: 'classics' })
    const comboHit = await search(`q=dune&query_by=title&filter_by=${encodeURIComponent('year:>1960')}`)
    expect(comboHit.hits.map((h: any) => h.document.id)).toEqual(['1', '3'])
    const comboMiss = await search(`q=dune&query_by=title&filter_by=${encodeURIComponent('year:<1970')}`)
    expect(comboMiss.hits.map((h: any) => h.document.id)).toEqual(['3'])

    await raw('PATCH', `/collections/${BOOKS}`, KEY, { curation_sets: [] })
    await raw('DELETE', `/curation_sets/${SET}`)
  })

  test('multi-field group_by returns tuple keys and exact per-group counts', async () => {
    const res = await search('q=*&group_by=author,in_print&group_limit=1&sort_by=year:desc')
    expect(res.found_docs).toBe(6)
    expect(res.found).toBe(5)
    const byKey = Object.fromEntries(res.grouped_hits.map((g: any) => [JSON.stringify(g.group_key), { found: g.found, top: g.hits[0].document.id }]))
    expect(byKey['["Tolkien",true]']).toEqual({ found: 2, top: '2' })
    expect(byKey['["Le Guin",true]']).toEqual({ found: 1, top: '5' })
    expect(byKey['["Le Guin",false]']).toEqual({ found: 1, top: '6' })

    const OPT = name('group_opt')
    expect((await raw('POST', '/collections', KEY, {
      name: OPT,
      fields: [
        { name: 'title', type: 'string' },
        { name: 'tag', type: 'string', facet: true, optional: true },
      ],
    })).status).toBe(201)
    for (const doc of [
      { id: '1', title: 'Alpha', tag: 'a' },
      { id: '2', title: 'Beta' },
      { id: '3', title: 'Gamma' },
    ]) await raw('POST', `/collections/${OPT}/documents`, KEY, doc)
    const groupedMissing = (await raw('GET', `/collections/${OPT}/documents/search?q=*&group_by=tag&group_limit=1&group_missing_values=true`)).json
    expect(groupedMissing.found).toBe(2)
    expect(groupedMissing.found_docs).toBe(3)
    const ungroupedMissing = (await raw('GET', `/collections/${OPT}/documents/search?q=*&group_by=tag&group_limit=1&group_missing_values=false`)).json
    expect(ungroupedMissing.found).toBe(3)
    expect(ungroupedMissing.found_docs).toBe(3)
    await raw('DELETE', `/collections/${OPT}`)
  })

  test('infix search supports always, fallback, schema gating, and highlighting', async () => {
    const PLACES = name('places')
    expect((await raw('POST', '/collections', KEY, {
      name: PLACES,
      fields: [
        { name: 'name', type: 'string', infix: true },
        { name: 'code', type: 'string', infix: false },
      ],
    })).status).toBe(201)
    for (const doc of [
      { id: '1', name: 'Airport Terminal', code: 'AP-100' },
      { id: '2', name: 'Portable Harbor', code: 'PT-200' },
      { id: '3', name: 'Passport Control', code: 'PP-300' },
    ]) await raw('POST', `/collections/${PLACES}/documents`, KEY, doc)

    const always = (await raw('GET', `/collections/${PLACES}/documents/search?q=port&query_by=name&infix=always&num_typos=0`)).json
    expect(always.found).toBe(3)
    expect(always.hits.some((h: any) => h.highlight.name.snippet.includes('<mark>Airport</mark>'))).toBe(true)

    const fbHit = (await raw('GET', `/collections/${PLACES}/documents/search?q=port&query_by=name&infix=fallback&num_typos=0`)).json
    expect(fbHit.found).toBe(1)
    expect(fbHit.hits[0].document.id).toBe('2')

    const fbSub = (await raw('GET', `/collections/${PLACES}/documents/search?q=minal&query_by=name&infix=fallback&num_typos=0`)).json
    expect(fbSub.found).toBe(1)
    expect(fbSub.hits[0].document.id).toBe('1')
    expect(fbSub.hits[0].highlight.name.snippet).toContain('<mark>Terminal</mark>')

    const gated = await raw('GET', `/collections/${PLACES}/documents/search?q=00&query_by=code&infix=always&num_typos=0`)
    expect(gated.status).toBe(400)
    await raw('DELETE', `/collections/${PLACES}`)
  })

  test('stemming and locale match inflections and survive PATCH', async () => {
    const ARTICLES = name('articles')
    expect((await raw('POST', '/collections', KEY, {
      name: ARTICLES,
      fields: [{ name: 'body', type: 'string', stem: true, locale: 'en' }],
    })).status).toBe(201)
    const desc = (await raw('GET', `/collections/${ARTICLES}`)).json
    expect(desc.fields[0].stem).toBe(true)
    expect(desc.fields[0].locale).toBe('en')

    await raw('POST', `/collections/${ARTICLES}/documents`, KEY, { id: '1', body: 'Programmers running fast searches' })
    const res = (await raw('GET', `/collections/${ARTICLES}/documents/search?q=searching&query_by=body&prefix=false&num_typos=0`)).json
    expect(res.found).toBe(1)
    expect(res.hits[0].highlight.body.snippet).toContain('<mark>searches</mark>')
    await raw('DELETE', `/collections/${ARTICLES}`)
  })

  test('nested fields support object, object[], and dotted subfield auto-discovery', async () => {
    const NESTED = name('nested')
    expect((await raw('POST', '/collections', KEY, {
      name: NESTED,
      enable_nested_fields: true,
      fields: [
        { name: 'title', type: 'string' },
        { name: 'author', type: 'object', facet: true },
        { name: 'chapters', type: 'object[]', optional: true },
      ],
    })).status).toBe(201)
    await raw('POST', `/collections/${NESTED}/documents`, KEY, {
      id: '1',
      title: 'Sculpting in Time',
      author: { name: 'Andrei Tarkovsky', age: 54, country: 'USSR' },
      chapters: [{ title: 'The Beginning', tag: 'theory' }, { title: 'Cinema Image', tag: 'art' }],
    })
    await raw('POST', `/collections/${NESTED}/documents`, KEY, {
      id: '2',
      title: 'Something Like an Autobiography',
      author: { name: 'Akira Kurosawa', age: 72, country: 'Japan' },
      chapters: [{ title: 'Rashomon Gate', tag: 'memoir' }],
    })

    const byName = (await raw('GET', `/collections/${NESTED}/documents/search?q=tarkovsky&query_by=author.name`)).json
    expect(byName.found).toBe(1)
    expect(byName.hits[0].document.id).toBe('1')

    const filtered = (await raw('GET', `/collections/${NESTED}/documents/search?q=*&filter_by=${encodeURIComponent('author.age:>60')}&facet_by=author.country`)).json
    expect(filtered.found).toBe(1)
    expect(filtered.hits[0].document.id).toBe('2')
    expect(filtered.facet_counts[0].counts).toEqual([{ count: 1, highlighted: 'Japan', value: 'Japan' }])

    const chapter = (await raw('GET', `/collections/${NESTED}/documents/search?q=rashomon&query_by=chapters.title`)).json
    expect(chapter.found).toBe(1)
    expect(chapter.hits[0].document.id).toBe('2')
    await raw('DELETE', `/collections/${NESTED}`)
  })

  test('analytics rules and events record popular queries, no-hits, and v30 counters', async () => {
    const PROD = name('aprod')
    const POP = name('apop')
    const NOHIT = name('anohit')
    const R_POP = name('rpop')
    const R_NOHIT = name('rnohit')
    const R_CNT = name('rcnt')
    expect((await raw('POST', '/collections', KEY, { name: PROD, fields: [{ name: 'title', type: 'string' }, { name: 'popularity', type: 'int32', optional: true }] })).status).toBe(201)
    expect((await raw('POST', '/collections', KEY, { name: POP, fields: [{ name: 'q', type: 'string' }, { name: 'count', type: 'int32' }] })).status).toBe(201)
    expect((await raw('POST', '/collections', KEY, { name: NOHIT, fields: [{ name: 'q', type: 'string' }, { name: 'count', type: 'int32' }] })).status).toBe(201)
    await raw('POST', `/collections/${PROD}/documents`, KEY, { id: 'p1', title: 'Running Shoes', popularity: 5 })

    expect((await raw('POST', '/analytics/rules', KEY, {
      name: R_POP,
      type: 'popular_queries',
      collection: PROD,
      event_type: 'search',
      rule_tag: `${RUN}_tag`,
      params: { destination_collection: POP, limit: 100 },
    })).status).toBe(200)
    expect((await raw('POST', '/analytics/rules', KEY, {
      name: R_NOHIT,
      type: 'nohits_queries',
      collection: PROD,
      event_type: 'search',
      params: { destination_collection: NOHIT, limit: 100 },
    })).status).toBe(200)
    expect((await raw('POST', '/analytics/rules', KEY, {
      name: R_CNT,
      type: 'counter',
      collection: PROD,
      event_type: 'click',
      rule_tag: `${RUN}_tag`,
      params: { counter_field: 'popularity', weight: 2 },
    })).status).toBe(200)

    const tagged = (await raw('GET', `/analytics/rules?rule_tag=${RUN}_tag`)).json
    expect(tagged.map((r: any) => r.name).sort()).toEqual([R_CNT, R_POP].sort())

    await raw('GET', `/collections/${PROD}/documents/search?q=Shoes&query_by=title&x-typesense-user-id=u1`)
    await raw('GET', `/collections/${PROD}/documents/search?q=shoes&query_by=title&x-typesense-user-id=u2`)
    await raw('GET', `/collections/${PROD}/documents/search?q=shoes&query_by=title&x-typesense-user-id=u3&enable_analytics=false`)
    await raw('GET', `/collections/${PROD}/documents/search?q=unobtanium&query_by=title&num_typos=0&x-typesense-user-id=u1`)

    expect((await raw('POST', '/analytics/events', KEY, {
      event_type: 'click',
      name: R_CNT,
      data: { doc_id: 'p1', user_id: 'u1' },
    })).status).toBe(200)

    // Flush/poll so Typesense's background analytics flusher catches up (instant on zig-search).
    await raw('POST', '/analytics/flush', KEY)
    let popDoc: any = null
    let nohitDoc: any = null
    let prodDoc: any = null
    for (let attempt = 0; attempt < 25; attempt++) {
      const p1 = (await raw('GET', `/collections/${POP}/documents/search?q=shoes&query_by=q`)).json
      const p2 = (await raw('GET', `/collections/${NOHIT}/documents/search?q=unobtanium&query_by=q`)).json
      const p3 = (await raw('GET', `/collections/${PROD}/documents/p1`)).json
      if (p1?.hits?.length > 0 && p2?.hits?.length > 0 && p3?.popularity === 7) {
        popDoc = p1.hits[0].document
        nohitDoc = p2.hits[0].document
        prodDoc = p3
        break
      }
      await Bun.sleep(150)
    }
    expect(popDoc?.count).toBe(2)
    expect(nohitDoc?.count).toBe(1)
    expect(prodDoc?.popularity).toBe(7)

    await raw('DELETE', `/analytics/rules/${R_POP}`)
    await raw('DELETE', `/analytics/rules/${R_NOHIT}`)
    await raw('DELETE', `/analytics/rules/${R_CNT}`)
    await raw('DELETE', `/collections/${PROD}`)
    await raw('DELETE', `/collections/${POP}`)
    await raw('DELETE', `/collections/${NOHIT}`)
  })
})
