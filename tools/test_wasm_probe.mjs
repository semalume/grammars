#!/usr/bin/env node
// Self-test for tools/lib/wasm_memory_probe.mjs (no peer packages required).
import assert from 'node:assert/strict'
import {
  installWasmMemoryProbe,
  processMemoryStats,
  sampleWasmMemory,
  wasmMemoryStats,
} from './lib/wasm_memory_probe.mjs'

const probe = installWasmMemoryProbe()
assert.equal(installWasmMemoryProbe(), probe, 'probe installation should be idempotent')
assert.equal(typeof probe.measure, 'function')

const memory = new WebAssembly.Memory({ initial: 2 })
const stats = wasmMemoryStats()
assert.ok(stats.wasm_linear_memory_bytes >= 2 * 65536, 'tracked WebAssembly.Memory bytes missing')
assert.equal(stats.wasm_linear_memory_pages, Math.round(stats.wasm_linear_memory_bytes / 65536))
assert.ok(stats.wasm_memory_count >= 1, 'tracked memory count missing')

const emptyModule = new WebAssembly.Module(new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]))
new WebAssembly.Instance(emptyModule, {})
await WebAssembly.instantiate(emptyModule, {})

memory.grow(1)
sampleWasmMemory()
const grown = wasmMemoryStats()
assert.ok(grown.wasm_linear_memory_bytes >= 3 * 65536, 'grown linear memory not observed')
assert.ok(grown.wasm_linear_memory_peak_bytes >= grown.wasm_linear_memory_bytes, 'peak memory not tracked')

const processStats = processMemoryStats()
assert.ok(typeof processStats.rss_bytes === 'number' && processStats.rss_bytes > 0, 'process memory stats missing')
assert.ok(typeof processStats.peak_rss_bytes === 'number' && processStats.peak_rss_bytes > 0, 'peak RSS missing')

console.log('wasm memory probe ok')
