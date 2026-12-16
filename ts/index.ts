/**
 * Bun binding for the zig-search C ABI.
 *
 * The library is looked up in the local build first (`zig build lib` writes zig-out/), then in the
 * prebuilt/<platform>/ directory a release ships, so repository tests exercise the current Zig
 * source while published packages need no Zig toolchain.
 */
import { existsSync } from 'node:fs'
import { arch, platform } from 'node:os'
import { join } from 'node:path'
import { dlopen, FFIType, suffix } from 'bun:ffi'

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
} as const

function load() {
  const paths = candidatePaths()
  const found = paths.find(path => existsSync(path))
  if (!found) {
    throw new Error(`zig-search: no native library for ${platform()}-${arch()}. Looked in:\n${paths.map(path => `  ${path}`).join('\n')}\nRun \`zig build lib\` or install a release that ships prebuilt/${platformSlug() ?? '<unsupported>'}.`)
  }
  return dlopen(found, symbols)
}

const lib = load()

export const Status = { ok: 0, invalidArgument: 1 } as const

export class SearchError extends Error {
  constructor(public readonly status: number) {
    super(`zig-search call failed with status ${status}`)
  }
}

/** Library version as major * 10000 + minor * 100 + patch. */
export function version(): number {
  return lib.symbols.zig_search_version_v1()
}
