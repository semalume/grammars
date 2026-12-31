// WebAssembly linear-memory probe for the Node benchmark scripts.
//
// Installs transparent wrappers around WebAssembly.Memory, WebAssembly.Instance
// and WebAssembly.instantiate(Streaming) before a highlighter package is
// imported, so a benchmark can report the linear-memory high-water mark of any
// WASM peer without reaching into package internals. The wrappers preserve the
// original constructors' behaviour.

export function installWasmMemoryProbe() {
  if (globalThis.__semalumeWasmProbe) return globalThis.__semalumeWasmProbe

  const memories = new Set()
  const remember = (memory) => {
    if (memory && typeof memory.buffer?.byteLength === 'number') memories.add(memory)
    return memory
  }

  const OriginalMemory = WebAssembly.Memory
  class TrackedMemory extends OriginalMemory {
    constructor(descriptor) {
      super(descriptor)
      remember(this)
    }
  }
  WebAssembly.Memory = TrackedMemory

  const OriginalInstance = WebAssembly.Instance
  class TrackedInstance extends OriginalInstance {
    constructor(module, imports) {
      super(module, imports)
      remember(this.exports?.memory)
    }
  }
  WebAssembly.Instance = TrackedInstance

  const originalInstantiate = WebAssembly.instantiate.bind(WebAssembly)
  WebAssembly.instantiate = async (...args) => {
    const result = await originalInstantiate(...args)
    remember(result?.instance?.exports?.memory ?? result?.exports?.memory)
    return result
  }

  if (typeof WebAssembly.instantiateStreaming === 'function') {
    const originalInstantiateStreaming = WebAssembly.instantiateStreaming.bind(WebAssembly)
    WebAssembly.instantiateStreaming = async (...args) => {
      const result = await originalInstantiateStreaming(...args)
      remember(result?.instance?.exports?.memory ?? result?.exports?.memory)
      return result
    }
  }

  const measure = () => {
    let bytes = 0
    let largest = 0
    for (const memory of memories) {
      try {
        const size = memory.buffer.byteLength
        bytes += size
        if (size > largest) largest = size
      } catch {
        // Detached or garbage-collected memory buffers are ignored.
      }
    }
    if (bytes > probe.peakBytes) probe.peakBytes = bytes
    return { bytes, largest }
  }

  const probe = { memories, peakBytes: 0, measure, stats: null }
  probe.stats = () => {
    const { bytes, largest } = measure()
    return {
      wasm_linear_memory_bytes: bytes,
      wasm_linear_memory_peak_bytes: probe.peakBytes,
      wasm_linear_memory_max_bytes: largest,
      wasm_linear_memory_pages: Math.round(bytes / 65536),
      wasm_memory_count: memories.size,
    }
  }
  globalThis.__semalumeWasmProbe = probe
  return probe
}

export function wasmMemoryStats() {
  const probe = globalThis.__semalumeWasmProbe
  if (!probe) return {}
  return probe.stats()
}

export function sampleWasmMemory() {
  const probe = globalThis.__semalumeWasmProbe
  if (probe) probe.measure()
}

export function processMemoryStats() {
  const usage = typeof process.memoryUsage === 'function' ? process.memoryUsage() : {}
  const stats = {}
  for (const [key, value] of Object.entries(usage)) {
    if (typeof value === 'number') stats[`${key.replace(/[A-Z]/g, (char) => `_${char.toLowerCase()}`)}_bytes`] = value
  }
  if (typeof process.resourceUsage === 'function') {
    stats.peak_rss_bytes = process.resourceUsage().maxRSS * 1024
  }
  return stats
}
