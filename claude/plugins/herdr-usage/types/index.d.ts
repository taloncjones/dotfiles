export type UsageAgent = {
  input_tokens: number
  output_tokens: number
  cache_read_input_tokens: number
  cache_creation_input_tokens: number
  turns: number
}
export type UsageAgents = Record<string, UsageAgent>
export type UsageRun = {
  id: string
  cost_base_usd: number | null
  seq: number
  agents: UsageAgents
}
export type UsageLimit = { kind: string; percentUsed: number; resetsAt?: string }
export type TaskFold =
  | { error: 'unreadable' }
  | {
      input_tokens: number
      output_tokens: number
      cache_read_input_tokens: number
      cache_creation_input_tokens: number
      turns: number
      runs: number
      agents: number
      cost_usd_estimate: number
      unknown_cost_runs: number
    }
export type BandFacts = {
  usedPct: number | null
  ctxTs: number | null
  task: TaskFold | null
  limits: UsageLimit[]
}

declare module 'claude-code' {
  interface PluginState {
    'herdr-usage': {
      run: UsageRun | null
      facts: BandFacts
    }
  }
}
