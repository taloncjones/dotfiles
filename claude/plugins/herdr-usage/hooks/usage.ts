import type { BandFacts, TaskFold, UsageAgent, UsageAgents, UsageLimit, UsageRun } from '../types'

export const CTX_FRESH_SECS = 600

type TurnTokens = {
  input_tokens?: number
  output_tokens?: number
  cache_read_input_tokens?: number
  cache_creation_input_tokens?: number
}

const num = (n: number | undefined) => (typeof n === 'number' && n > 0 ? Math.floor(n) : 0)

const EMPTY_AGENT: UsageAgent = {
  input_tokens: 0,
  output_tokens: 0,
  cache_read_input_tokens: 0,
  cache_creation_input_tokens: 0,
  turns: 0,
}

// Adds one turn to the entry for the agent, or `main` for the main loop.
export function addTurn(agents: UsageAgents, agentId: string | undefined, usage: TurnTokens): UsageAgents {
  const key = agentId || 'main'
  const old = agents[key] ?? EMPTY_AGENT
  return {
    ...agents,
    [key]: {
      input_tokens: old.input_tokens + num(usage.input_tokens),
      output_tokens: old.output_tokens + num(usage.output_tokens),
      cache_read_input_tokens: old.cache_read_input_tokens + num(usage.cache_read_input_tokens),
      cache_creation_input_tokens: old.cache_creation_input_tokens + num(usage.cache_creation_input_tokens),
      turns: old.turns + 1,
    },
  }
}

const LABELS: Record<string, string> = { five_hour: '5h', seven_day: '7d', spend_limit: 'spend' }

// The window with the earliest reset still in the future.
export function nearestReset(limits: UsageLimit[], nowMs: number) {
  let best: { label: string; percentUsed: number; inMs: number } | null = null
  for (const limit of limits) {
    const at = limit.resetsAt ? Date.parse(limit.resetsAt) : NaN
    if (!(at > nowMs)) continue
    if (best === null || at - nowMs < best.inMs) {
      best = { label: LABELS[limit.kind] ?? limit.kind, percentUsed: limit.percentUsed, inMs: at - nowMs }
    }
  }
  return best
}

// 999, 12.3k, 1.2M; one decimal, a trailing .0 dropped.
export function compact(n: number): string {
  if (n < 1000) return String(Math.max(0, Math.floor(n)))
  const k = Math.round(n / 100) / 10
  if (k < 1000) return `${k}k`
  return `${Math.round(n / 100000) / 10}M`
}

// 45m, 2h13m, 3d4h.
export function duration(ms: number): string {
  const mins = Math.max(0, Math.floor(ms / 60000))
  if (mins < 60) return `${mins}m`
  const hours = Math.floor(mins / 60)
  if (hours < 24) return `${hours}h${mins % 60}m`
  return `${Math.floor(hours / 24)}d${hours % 24}h`
}

const inTokens = (a: UsageAgent) => a.input_tokens + a.cache_creation_input_tokens + a.cache_read_input_tokens

function tokens(inp: number, out: number): string {
  return `${compact(inp)} in ${compact(out)} out`
}

function taskSegment(task: TaskFold): string {
  if ('error' in task) return 'task unreadable'
  const inp = task.input_tokens + task.cache_creation_input_tokens + task.cache_read_input_tokens
  return `task ${tokens(inp, task.output_tokens)}, ${task.runs} runs`
}

// One band line; ctx shows `-` once the statusline record is over 600 s old.
export function bandText(facts: BandFacts, agents: UsageAgents, nowMs: number): string {
  const fresh = facts.ctxTs !== null && nowMs / 1000 - facts.ctxTs <= CTX_FRESH_SECS
  const ctx = fresh && facts.usedPct !== null ? `${facts.usedPct}%` : '-'
  const parts = [`ctx ${ctx}`]
  const reset = nearestReset(facts.limits, nowMs)
  if (reset) parts.push(`${reset.label} ${reset.percentUsed}% resets in ${duration(reset.inMs)}`)
  if (facts.task) parts.push(taskSegment(facts.task))
  let inp = 0
  let out = 0
  for (const a of Object.values(agents)) {
    inp += inTokens(a)
    out += a.output_tokens
  }
  const subagents = Object.keys(agents).filter(k => k !== 'main').length
  parts.push(`session ${tokens(inp, out)}, ${subagents} agents`)
  return parts.join(' | ')
}

// The record-usage payload; the cost is the run's own delta, never below 0.
export function snapshot(run: UsageRun, costNowUsd: number | null) {
  const hasCost = costNowUsd !== null && run.cost_base_usd !== null
  return {
    v: 1,
    run: run.id,
    seq: run.seq,
    cost_usd_estimate: hasCost ? Math.max(0, costNowUsd - (run.cost_base_usd as number)) : null,
    agents: run.agents,
  }
}
