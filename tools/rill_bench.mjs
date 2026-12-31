#!/usr/bin/env node
// @2018kguo/rill-highlight baseline: Shiki-compatible whole-input tokenize
// (codeToTokens), the Streamdown incremental streaming plugin
// (createCodePlugin.highlightSync on a growing prefix) and the Shiki-style
// restart-per-chunk strategy, with WASM linear-memory accounting.
//
// Usage: RILL_MODULE=/path/to/@2018kguo/rill-highlight \
//   node tools/rill_bench.mjs INPUT LANG ITERATIONS WARMUP \
//   [CHUNK_BYTES] [STREAM_ROUNDS] [STREAM_WARMUP] [MODES]
//
// RILL_MODULE may be a package directory or a module specifier; defaults to
// "@2018kguo/rill-highlight" when installed. MODES is a comma-separated subset
// of "tokenize,incremental,restart" (default all).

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
  console.error('usage: rill_bench.mjs INPUT LANG ITERATIONS WARMUP [CHUNK_BYTES] [ROUNDS] [STREAM_WARMUP] [MODES]')
  process.exit(64)
}
const iterations = Number(iterationsValue)
const warmup = Number(warmupValue || 2)
const chunkBytes = Number(chunkValue) > 0 ? Number(chunkValue) : 512
const streamRounds = Number(roundsValue) > 0 ? Number(roundsValue) : 3
const streamWarmup = streamWarmupValue === undefined || streamWarmupValue === "" ? 1 : Math.max(Number(streamWarmupValue) || 0, 0)
const modes = new Set((modesValue || 'tokenize,incremental,restart').split(',').map((mode) => mode.trim()).filter(Boolean))

const spec = process.env.RILL_MODULE || '@2018kguo/rill-highlight'
function resolveExport(exportPath) {
  if (existsSync(spec)) {
    const stat = statSync(spec)
    const root = stat.isDirectory() ? spec : dirname(spec)
    const candidate = exportPath ? join(root, 'src', `${exportPath}.js`) : join(root, 'src', 'index.js')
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

const probe = installWasmMemoryProbe()
const importStart = now()
const rill = await import(resolveExport(null))
const importMs = now() - importStart
const pkgRoot = existsSync(spec) ? (statSync(spec).isDirectory() ? spec : dirname(spec)) : spec
const version = process.env.RILL_VERSION || readPackageVersion(pkgRoot)
const theme = 'github-dark'

const result = {
  engine: `rill-highlight${version ? `-${version}` : ''}`,
  kind: 'highlighter',
  runtime: `node ${process.version}`,
  load_ms: importMs,
  input_bytes: inputBytes,
  streaming: [],
}

const countTokens = (lines) => lines.reduce((total, line) => total + line.length, 0)

if (modes.has('tokenize')) {
  const initStart = now()
  const highlighter = await rill.createHighlighter({ themes: [theme], langs: [language] })
  const initMs = now() - initStart
  const start = now()
  const first = highlighter.codeToTokens(input, { lang: language, theme })
  const firstMs = now() - start
  for (let index = 0; index < warmup; index += 1) {
    highlighter.codeToTokens(input, { lang: language, theme })
  }
  sampleWasmMemory()
  const samples = []
  for (let index = 0; index < iterations; index += 1) {
    const t0 = now()
    const highlighted = highlighter.codeToTokens(input, { lang: language, theme })
    samples.push(now() - t0)
    if (highlighted.tokens.length === 0) throw new Error('rill-highlight returned no tokens')
  }
  sampleWasmMemory()
  Object.assign(result, {
    runtime_init_ms: initMs,
    first_tokenize_ms: firstMs,
    samples_ms: samples,
    tokens: countTokens(first.tokens),
  })
}

if (modes.has('incremental')) {
  const streamdown = await import(resolveExport('streamdown'))
  const strategy = {
    strategy: 'incremental_prefix_reuse',
    chunk_bytes: chunkBytes,
    chunks: chunks.length,
    rounds: streamRounds,
    input_bytes: inputBytes,
    chunk_samples_ms: [],
    round_total_ms: [],
    ttft_samples_ms: [],
  }
  const round = async (record) => {
    const plugin = streamdown.createCodePlugin({ themes: ['github-light', theme] })
    await plugin.load({ language, themes: ['github-light', theme] })
    let total = 0
    let ttft = null
    let tokens = 0
    for (let index = 0; index < prefixes.length; index += 1) {
      const t0 = now()
      const highlighted = plugin.highlightSync({
        code: prefixes[index],
        language,
        themes: ['github-light', theme],
        isIncomplete: true,
      })
      const elapsed = now() - t0
      total += elapsed
      if (record) {
        strategy.chunk_samples_ms.push(elapsed)
        if (ttft === null) ttft = total
      }
      if (highlighted) tokens = countTokens(highlighted.tokens)
    }
    if (record) {
      strategy.round_total_ms.push(total)
      strategy.ttft_samples_ms.push(ttft)
    }
    return tokens
  }
  for (let index = 0; index < streamWarmup; index += 1) await round(false)
  let tokens = 0
  for (let index = 0; index < streamRounds; index += 1) tokens = await round(true)
  strategy.tokens = tokens
  result.streaming.push(strategy)
}

if (modes.has('restart')) {
  const highlighter = await rill.createHighlighter({ themes: [theme], langs: [language] })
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
    let tokens = 0
    for (let index = 0; index < prefixes.length; index += 1) {
      const t0 = now()
      const highlighted = highlighter.codeToTokens(prefixes[index], { lang: language, theme })
      const elapsed = now() - t0
      total += elapsed
      if (record) {
        strategy.chunk_samples_ms.push(elapsed)
        if (ttft === null) ttft = total
      }
      tokens = countTokens(highlighted.tokens)
    }
    if (record) {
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

sampleWasmMemory()
Object.assign(result, wasmMemoryStats(), processMemoryStats())
result.cpu_ms = Number(((process.cpuUsage().user + process.cpuUsage().system) / 1000).toFixed(2))
console.log(JSON.stringify(result))
