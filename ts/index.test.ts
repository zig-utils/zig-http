import { describe, expect, it } from 'bun:test'
import { version } from './index'

describe('zig-http binding', () => {
  it('reports the library version', () => {
    expect(version()).toBe(103)
  })
})
