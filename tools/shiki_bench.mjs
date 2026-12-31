#!/usr/bin/env node
// Shiki baseline: warms the highlighter once, then times codeToTokens, and
// optionally measures the Shiki-style restart-per-chunk streaming strategy
// (re-tokenizing every growing prefix) with WASM linear-memory accounting.
// Usage: SHIKI_MODULE=/path/to/shiki/dist/index.mjs \
//   node tools/shiki_bench.mjs INPUT LANG ITERATIONS [WARMUP] \
//   [CHUNK_BYTES] [STREAM_ROUNDS] [STREAM_WARMUP] [MODES]

import { existsSync, readFileSync, statSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { pathToFileURL } from 'node:url'
import {
  installWasmMemoryProbe,
  processMemoryStats,
  sampleWasmMemory,
  wasmMemoryStats,
} from './lib/wasm_memory_probe.mjs'

const [inputPath, language, iterationsValue, warmupValue, chunkValue, roundsValue, streamWarmupValue, modesValue] =
  process.argv.slice(2)
if (!inputPath || !language || !iterationsValue) {
  console.error('usage: shiki_bench.mjs INPUT LANG ITERATIONS [WARMUP] [CHUNK_BYTES] [ROUNDS] [STREAM_WARMUP] [MODES]')
  process.exit(64)
}
const iterations = Number(iterationsValue)
const warmup = Number(warmupValue || 3)
const chunkBytes = Number(chunkValue) > 0 ? Number(chunkValue) : 512
const streamRounds = Number(roundsValue) > 0 ? Number(roundsValue) : 3
const streamWarmup = streamWarmupValue === undefined || streamWarmupValue === "" ? 1 : Math.max(Number(streamWarmupValue) || 0, 0)
const modes = new Set((modesValue || 'tokenize,restart').split(',').map((mode) => mode.trim()).filter(Boolean))

const probe = installWasmMemoryProbe()
const modulePath = process.env.SHIKI_MODULE || 'shiki'
let shikiImport
if (existsSync(modulePath)) {
  const stat = statSync(modulePath)
  shikiImport = stat.isDirectory()
    ? pathToFileURL(join(modulePath, 'dist', 'index.mjs')).href
    : pathToFileURL(modulePath).href
} else {
  shikiImport = modulePath
}
let shiki
try {
  shiki = await import(shikiImport)
} catch (error) {
  console.error(`shiki unavailable: ${error.message}`)
  process.exit(1)
}
const now = () => Number(process.hrtime.bigint()) / 1e6
const input = readFileSync(inputPath, 'utf8')
const inputBytes = Buffer.byteLength(input)

function splitChunks(text, size) {
  const bytes = new TextEncoder().encode(text)
  const chunks = []
  let start = 0
  while (start < bytes.length) {
    let end = Math.min(start + size, bytes.length)
    while (end < bytes.length && (bytes[end] & 0xc0) === 0x80) end -= 1
    if (end === start) end = Math.min(start + size, bytes.length)
    chunks.push(new TextDecoder().decode(bytes.subarray(start, end)))
    start = end
  }
  return chunks
}
const chunks = splitChunks(input, chunkBytes)
const prefixes = []
let accumulated = ''
for (const chunk of chunks) {
  accumulated += chunk
  prefixes.push(accumulated)
}

const initStart = now()
const highlighter = await shiki.createHighlighter({ themes: ['github-dark'], langs: [language] })
const initMs = now() - initStart
const run = (code) => {
  const result = highlighter.codeToTokens(code, { lang: language, theme: 'github-dark' })
  return result.tokens.reduce((count, line) => count + line.length, 0)
}

for (let index = 0; index < warmup; index += 1) run(input)
sampleWasmMemory()
let tokens = 0
const samples = []
const firstStart = now()
run(input)
const firstMs = now() - firstStart
for (let index = 0; index < iterations; index += 1) {
  const start = now()
  tokens = run(input)
  samples.push(now() - start)
}
sampleWasmMemory()

const result = {
  engine: `shiki-${shiki.createHighlighter ? 'bundled' : 'module'}`,
  kind: 'highlighter',
  method: 'in_process_warm',
  runtime: `node ${process.version}`,
  runtime_init_ms: initMs,
  first_tokenize_ms: firstMs,
  warmup,
  samples_ms: samples,
  tokens,
  input_bytes: inputBytes,
  cpu_ms: Number((process.cpuUsage().user + process.cpuUsage().system) / 1000).toFixed(2),
  streaming: [],
}

if (modes.has('restart')) {
  const strategy = {
    strategy: 'restart_per_chunk',
    chunk_bytes: chunkBytes,
    chunks: chunks.length,
    rounds: streamRounds,
    input_bytes: inputBytes,
    chunk_samples_ms: [],
    round_total_ms: [],
    ttft_samples_ms: [],
  }
  const round = (record) => {
    let total = 0
    let ttft = null
    let count = 0
    for (let index = 0; index < prefixes.length; index += 1) {
      const t0 = now()
      count = run(prefixes[index])
      const elapsed = now() - t0
      total += elapsed
      if (record) {
        strategy.chunk_samples_ms.push(elapsed)
        if (ttft === null) ttft = total
      }
    }
    if (record) {
      strategy.round_total_ms.push(total)
      strategy.ttft_samples_ms.push(ttft)
    }
    return count
  }
  for (let index = 0; index < streamWarmup; index += 1) round(false)
  let streamTokens = 0
  for (let index = 0; index < streamRounds; index += 1) streamTokens = round(true)
  strategy.tokens = streamTokens
  result.streaming.push(strategy)
}

sampleWasmMemory()
Object.assign(result, wasmMemoryStats(), processMemoryStats())
console.log(JSON.stringify(result))
