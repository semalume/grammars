#!/usr/bin/env node
// @pierre/highlights baseline: warm whole-input tokenize (codeToTokens), plus
// the stateful chunk stream (StreamTokenizer) and live append (LiveTokenizer)
// streaming workloads, with WASM linear-memory accounting.
//
// Usage: PIERRE_MODULE=/path/to/@pierre/highlights \
//   node tools/pierre_bench.mjs INPUT LANG ITERATIONS WARMUP \
//   [CHUNK_BYTES] [STREAM_ROUNDS] [STREAM_WARMUP] [MODES]
//
// PIERRE_MODULE may be a package directory or a module specifier; defaults to
// "@pierre/highlights" when installed. MODES is a comma-separated subset of
// "tokenize,stream,live" (default all).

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
  console.error('usage: pierre_bench.mjs INPUT LANG ITERATIONS WARMUP [CHUNK_BYTES] [ROUNDS] [STREAM_WARMUP] [MODES]')
  process.exit(64)
}
const iterations = Number(iterationsValue)
const warmup = Number(warmupValue || 2)
const chunkBytes = Number(chunkValue) > 0 ? Number(chunkValue) : 512
const streamRounds = Number(roundsValue) > 0 ? Number(roundsValue) : 3
const streamWarmup = streamWarmupValue === undefined || streamWarmupValue === "" ? 1 : Math.max(Number(streamWarmupValue) || 0, 0)
const modes = new Set((modesValue || 'tokenize,stream,live').split(',').map((mode) => mode.trim()).filter(Boolean))

const spec = process.env.PIERRE_MODULE || '@pierre/highlights'
function resolveExport(exportPath) {
  if (existsSync(spec)) {
    const stat = statSync(spec)
    const root = stat.isDirectory() ? spec : dirname(spec)
    const candidate = exportPath ? join(root, 'dist', `${exportPath}.js`) : join(root, 'dist', 'index.js')
    return pathToFileURL(candidate).href
  }
  return exportPath ? `${spec}/${exportPath}` : spec
}

function readPackageVersion(root) {
  try {
    return JSON.parse(readFileSync(join(root, 'package.json'), 'utf8')).version
  } catch {
    return null
  }
}

const clock = () => Number(process.hrtime.bigint()) / 1e6
const now = () => clock()
const input = readFileSync(inputPath, 'utf8')
const inputBytes = Buffer.byteLength(input)

function splitChunks(text, size) {
  const encoder = new TextEncoder()
  const bytes = encoder.encode(text)
  const chunks = []
  let start = 0
  while (start < bytes.length) {
    let end = Math.min(start + size, bytes.length)
    // Do not split a UTF-8 sequence: back up to a leading byte.
    while (end < bytes.length && (bytes[end] & 0xc0) === 0x80) end -= 1
    if (end === start) end = Math.min(start + size, bytes.length)
    chunks.push(new TextDecoder().decode(bytes.subarray(start, end)))
    start = end
  }
  return chunks
}
const chunks = splitChunks(input, chunkBytes)

const probe = installWasmMemoryProbe()
const importStart = now()
const pierre = await import(resolveExport(null))
const themes = await import(resolveExport('themes'))
const importMs = now() - importStart
const theme = themes.pierreDark
if (!theme) throw new Error('pierre theme "pierreDark" is unavailable')
const pkgRoot = existsSync(spec) ? (statSync(spec).isDirectory() ? spec : dirname(spec)) : spec
const version = process.env.PIERRE_VERSION || readPackageVersion(pkgRoot)

const result = {
  engine: `pierre-highlights${version ? `-${version}` : ''}`,
  kind: 'highlighter',
  runtime: `node ${process.version}`,
  load_ms: importMs,
  input_bytes: inputBytes,
  streaming: [],
}

const countTokens = (tokens) => tokens.reduce((total, line) => total + line.length, 0)

if (modes.has('tokenize')) {
  const start = now()
  const first = pierre.codeToTokens(input, { lang: language, theme })
  const firstMs = now() - start
  const tokens = countTokens(first.tokens)
  for (let index = 0; index < warmup; index += 1) {
    pierre.codeToTokens(input, { lang: language, theme })
  }
  sampleWasmMemory()
  const samples = []
  for (let index = 0; index < iterations; index += 1) {
    const t0 = now()
    const highlighted = pierre.codeToTokens(input, { lang: language, theme })
    samples.push(now() - t0)
    if (highlighted.tokens.length === 0) throw new Error('pierre returned no tokens')
  }
  sampleWasmMemory()
  Object.assign(result, {
    first_tokenize_ms: firstMs,
    samples_ms: samples,
    tokens,
  })
}

if (modes.has('stream')) {
  const strategy = {
    strategy: 'stateful_chunk_stream',
    chunk_bytes: chunkBytes,
    chunks: chunks.length,
    rounds: streamRounds,
    input_bytes: inputBytes,
    chunk_samples_ms: [],
    round_total_ms: [],
    ttft_samples_ms: [],
  }
  const round = (record) => {
    const tokenizer = new pierre.StreamTokenizer({ lang: language, theme })
    let total = 0
    let tokens = 0
    let ttft = null
    for (let index = 0; index < chunks.length; index += 1) {
      const t0 = now()
      const lines = tokenizer.pushCode(chunks[index])
      const elapsed = now() - t0
      total += elapsed
      if (record) {
        strategy.chunk_samples_ms.push(elapsed)
        if (ttft === null) ttft = total
      }
      tokens += lines.reduce((count, line) => count + line.length, 0)
    }
    const t0 = now()
    const tail = tokenizer.end()
    const elapsed = now() - t0
    total += elapsed
    tokens += tail.reduce((count, line) => count + line.length, 0)
    if (record) {
      strategy.chunk_samples_ms.push(elapsed)
      strategy.round_total_ms.push(total)
      strategy.ttft_samples_ms.push(ttft)
    }
    return tokens
  }
  for (let index = 0; index < streamWarmup; index += 1) round(false)
  let tokens = 0
  for (let index = 0; index < streamRounds; index += 1) tokens = round(true)
  strategy.tokens = tokens
  result.streaming.push(strategy)
}

if (modes.has('live')) {
  const strategy = {
    strategy: 'live_append',
    chunk_bytes: chunkBytes,
    chunks: chunks.length,
    rounds: streamRounds,
    input_bytes: inputBytes,
    chunk_samples_ms: [],
    round_total_ms: [],
    ttft_samples_ms: [],
  }
  const round = (record) => {
    const live = new pierre.LiveTokenizer({ lang: language, theme, code: '' })
    let total = 0
    let ttft = null
    let lastLine = 0
    let lastCharacter = 0
    for (let index = 0; index < chunks.length; index += 1) {
      const chunk = chunks[index]
      const t0 = now()
      live.applyEdits([{ range: { start: { line: lastLine, character: lastCharacter }, end: { line: lastLine, character: lastCharacter } }, newText: chunk }])
      const elapsed = now() - t0
      total += elapsed
      if (record) {
        strategy.chunk_samples_ms.push(elapsed)
        if (ttft === null) ttft = total
      }
      const lines = chunk.split('\n')
      lastLine += lines.length - 1
      lastCharacter = lines.length > 1 ? lines[lines.length - 1].length : lastCharacter + chunk.length
      live.getLineTokens(lastLine)
    }
    let tokens = 0
    for (let line = 0; line < live.lineCount; line += 1) tokens += live.getLineTokens(line).tokens.length
    if (record) {
      strategy.round_total_ms.push(total)
      strategy.ttft_samples_ms.push(ttft)
    }
    live.dispose()
    return tokens
  }
  for (let index = 0; index < streamWarmup; index += 1) round(false)
  let tokens = 0
  for (let index = 0; index < streamRounds; index += 1) tokens = round(true)
  strategy.tokens = tokens
  result.streaming.push(strategy)
}

sampleWasmMemory()
Object.assign(result, wasmMemoryStats(), processMemoryStats())
result.cpu_ms = Number(((process.cpuUsage().user + process.cpuUsage().system) / 1000).toFixed(2))
console.log(JSON.stringify(result))
