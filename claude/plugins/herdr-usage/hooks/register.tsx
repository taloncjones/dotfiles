import { atom, read, update } from 'claude-code'
import type { Hook, Register } from 'claude-code'

import type { BandFacts, TaskFold, UsageRun } from '../types'
import { addTurn, bandText, snapshot } from './usage'

type Dollar = Parameters<Hook<'session.start'>>[0]

const TICK_MS = 60000
const VERB_TIMEOUT_MS = 10000

const EMPTY: BandFacts = { usedPct: null, ctxTs: null, task: null, limits: [] }

const runAtom = atom({ plugin: 'herdr-usage', key: 'run' } as const, null as UsageRun | null)
const factsAtom = atom({ plugin: 'herdr-usage', key: 'facts' } as const, EMPTY)

async function isHerdr($: Dollar): Promise<boolean> {
  return (await $.env.get('HERDR_ENV')) === '1'
}

// Core verb argv, or null outside a repository. Workspace and pane are
// added only when both are set; record-usage insists on them.
async function verbArgv($: Dollar, verb: string, isRecord: boolean): Promise<string[] | null> {
  const repo = await $.session.repo()
  if (!repo) return null
  const config = await $.env.get('CLAUDE_CONFIG_DIR')
  const home = (await $.env.get('HOME')) ?? ''
  const argv = [
    'python3', `${config ?? `${home}/.claude`}/hooks/herdr_orch_core.py`, verb,
    '--repo-path', repo.root, '--runtime', 'claude', '--session', await $.session.id(),
  ]
  const workspace = await $.env.get('HERDR_WORKSPACE_ID')
  const pane = await $.env.get('HERDR_PANE_ID')
  if (workspace && pane) argv.push('--workspace', workspace, '--pane-id', pane)
  else if (isRecord) return null
  if ((await $.env.get('HERDR_PERSONAL')) === '1') argv.push('--personal')
  return argv
}

async function runVerb($: Dollar, argv: string[]): Promise<any | null> {
  try {
    const repo = await $.session.repo()
    const ran = await $.process.run(argv, { cwd: repo?.root, timeoutMs: VERB_TIMEOUT_MS })
    return ran.exitCode === 0 ? JSON.parse(ran.stdout) : null
  } catch {
    return null
  }
}

async function refreshLimits($: Dollar) {
  try {
    const usage = await $.session.usage()
    await update($, factsAtom, f => ({ ...f, limits: usage.rateLimits }))
  } catch {
    // Keep the old limits.
  }
}

// A failed run keeps the previous facts.
async function refresh($: Dollar) {
  await refreshLimits($)
  const argv = await verbArgv($, 'usage-status', false)
  const out = argv ? await runVerb($, argv) : null
  if (!out || out.v !== 1) return
  const task: TaskFold | null = out.task && typeof out.task === 'object' ? out.task : null
  const usedPct = typeof out.used_pct === 'number' ? out.used_pct : null
  const ctxTs = typeof out.ctx_ts === 'number' ? out.ctx_ts : null
  await update($, factsAtom, f => ({ ...f, usedPct, ctxTs, task }))
}

async function record($: Dollar) {
  try {
    const run = await update($, runAtom, r => (r ? { ...r, seq: r.seq + 1 } : r))
    const argv = run ? await verbArgv($, 'record-usage', true) : null
    if (!run || !argv) return
    const cost = (await $.session.usage()).cost
    argv.push('--json', JSON.stringify(snapshot(run, cost ? cost.usd : null)))
    const fold = await runVerb($, argv)
    if (fold && typeof fold === 'object') await update($, factsAtom, f => ({ ...f, task: fold }))
  } catch {
    // Recording is telemetry; a failure changes nothing.
  }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    if (!(await isHerdr($))) return next(e)
    if (!(await read($, runAtom))) {
      const now = await $.clock.now()
      const cost = (await $.session.usage()).cost
      const id = `r${now.toString(36)}${Math.random().toString(36).slice(2, 10)}`
      await update($, runAtom, () => ({ id, cost_base_usd: cost ? cost.usd : null, seq: 0, agents: {} }))
    }
    $.clock.every(TICK_MS, () => refresh($))
    void refresh($)

    return next(e)
  })

  on('turn.complete', async ($, e, next) => {
    if (!(await isHerdr($))) return next(e)
    const usage = e.usage
    if (usage) {
      await update($, runAtom, r => (r ? { ...r, agents: addTurn(r.agents, e.agentId, usage) } : r))
    }
    await refreshLimits($)

    return next(e)
  })

  on('classic.Stop', async ($, e, next) => {
    if (await isHerdr($)) void record($)

    return next(e)
  })

  on('classic.SessionEnd', async ($, e, next) => {
    if (await isHerdr($)) void record($)

    return next(e)
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    if (!(await isHerdr($))) return next(e)
    const run = await read($, runAtom)
    if (!run) return next(e)
    const facts = await read($, factsAtom)
    const text = bandText(facts, run.agents, await $.clock.now())
    const width = Math.max(20, e.props.bodyColumns)
    const { Box, Text } = $.ui.resolve(e)

    return (
      <Box>
        <Text dimColor>{text.length > width ? `${text.slice(0, width - 3)}...` : text}</Text>
      </Box>
    )
  })
}
