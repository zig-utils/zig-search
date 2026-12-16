import { describe, expect, it } from 'bun:test'
import pkg from '../package.json'
import { version } from './index'

describe('zig-search binding', () => {
  it('reports the version in package.json', () => {
    const [major, minor, patch] = pkg.version.split('.').map(Number)
    expect(version()).toBe(major! * 10_000 + minor! * 100 + patch!)
  })
})
