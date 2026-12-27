#!/usr/bin/env node
// Shiki baseline: warms the highlighter once, then times codeToTokens.
// Usage: SHIKI_MODULE=/path/to/shiki/dist/index.mjs node tools/shiki_bench.mjs INPUT LANG ITERATIONS [WARMUP]

import { readFileSync } from 'node:fs'

const [inputPath, language, iterationsValue, warmupValue] = process.argv.slice(2)
if (!inputPath || !language || !iterationsValue) {
  console.error('usage: shiki_bench.mjs INPUT LANG ITERATIONS [WARMUP]')
  process.exit(64)
}
const iterations = Number(iterationsValue)
const warmup = Number(warmupValue || 3)
const modulePath = process.env.SHIKI_MODULE || 'shiki'
let shiki
try {
  shiki = await import(modulePath)
} catch (error) {
  console.error(`shiki unavailable: ${error.message}`)
  process.exit(1)
}
const highlighter = await shiki.createHighlighter({ themes: ['github-dark'], langs: [language] })
const input = readFileSync(inputPath, 'utf8')
const run = () => {
  const result = highlighter.codeToTokens(input, { lang: language, theme: 'github-dark' })
  return result.tokens.reduce((count, line) => count + line.length, 0)
}
for (let index = 0; index < warmup; index += 1) run()
let tokens = 0
const samples = []
for (let index = 0; index < iterations; index += 1) {
  const start = process.hrtime.bigint()
  tokens = run()
  samples.push(Number(process.hrtime.bigint() - start) / 1e6)
}
console.log(JSON.stringify({
  engine: `shiki-${shiki.createHighlighter ? 'bundled' : 'module'}`,
  kind: 'highlighter',
  method: 'in_process_warm',
  warmup,
  samples_ms: samples,
  tokens,
  input_bytes: Buffer.byteLength(input),
  cpu_ms: Number((process.cpuUsage().user + process.cpuUsage().system) / 1000).toFixed(2),
  rss_bytes: process.resourceUsage().maxRSS * 1024,
}))
