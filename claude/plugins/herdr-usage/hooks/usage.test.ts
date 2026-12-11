import { expect, mock, test } from 'claude-code/testing'

import { addTurn, bandText, compact, duration, nearestReset, snapshot } from './usage'

const NOW = 3600000
const iso = (secFrom: number) => new Date(NOW + secFrom * 1000).toISOString()
const agent = (over: object = {}) => ({
  input_tokens: 0, output_tokens: 0, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, turns: 0, ...over,
})
const FACTS = { usedPct: 42, ctxTs: NOW / 1000 - 10, task: null, limits: [] as any[] }

type World = {
  env: Record<string, string>
  runs: string[][]
  runExit: number
  stdout: string
  cost: number
  limits: any[]
  stop: object
}

function newWorld(env: Record<string, string> = { HERDR_ENV: '1' }): World {
  return { env, runs: [], runExit: 0, stdout: '', cost: 1, limits: [], stop: {} }
}

function stub(on: any, w: World) {
  const clock = mock.clock(on)
  on('env.get', (_$: any, e: any) => ({ value: w.env[e.name] }))
  on('session.start', (_$: any, e: any) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'sess-1' }))
  on('session.repo', () => ({ value: { root: '/repo', remote: null } }))
  on('session.usage', () => ({
    value: { startedAt: 0, context: {}, rateLimits: w.limits, cost: { usd: w.cost } },
  }))
  on('process.run', (_$: any, e: any) => {
    w.runs.push([...e.argv])
    return { value: { exitCode: w.runExit, stdout: w.stdout, stderr: '' } }
  })
  on('turn.complete', () => ({ text: '' }))
  on('classic.Stop', () => w.stop)
  on('classic.SessionEnd', () => ({}))
  return clock
}

const turn = (agentId: string | undefined, input: number, output: number) => ({
  answer: '', durationMs: 1, isAborted: false, turnId: 't', ...(agentId ? { agentId } : {}),
  usage: { input_tokens: input, output_tokens: output, cache_read_input_tokens: 5, cache_creation_input_tokens: 2, model: 'm' },
})

async function boot($: any, clock: any) {
  await clock.advance(NOW)
  await $.session.start({ cwd: '/repo', surface: 'terminal', isInteractive: true })
  await clock.settle()
}

async function band($: any, cols = 200): Promise<string | undefined> {
  const ui = await $.ui.mount({
    plugin: 'herdr-usage', surface: 'terminal', component: 'AbovePrompt',
    props: { bodyColumns: cols, hasSurvey: false },
    viewport: { columns: cols, rows: 40, isFullscreen: true },
  })
  const text = (await ui.find({ type: 'Text' }))?.text
  await ui.unmount()
  return text
}

test('compact prints 999, 12.3k and 1.2M', () => {
  expect(compact(0)).toBe('0')
  expect(compact(999)).toBe('999')
  expect(compact(1000)).toBe('1k')
  expect(compact(12345)).toBe('12.3k')
  expect(compact(999960)).toBe('1M')
  expect(compact(1234567)).toBe('1.2M')
})

test('duration prints minutes, hours and days', () => {
  expect(duration(45 * 60000)).toBe('45m')
  expect(duration((2 * 60 + 13) * 60000)).toBe('2h13m')
  expect(duration((3 * 24 + 4) * 3600000)).toBe('3d4h')
})

test('nearestReset picks the earliest future reset and names it', () => {
  const limits = [
    { kind: 'seven_day', percentUsed: 10, resetsAt: iso(86400) },
    { kind: 'five_hour', percentUsed: 23.5, resetsAt: iso(3600) },
    { kind: 'spend_limit', percentUsed: 1, resetsAt: iso(-60) },
    { kind: 'five_hour', percentUsed: 99 },
  ]
  expect(nearestReset(limits, NOW)).toEqual({ label: '5h', percentUsed: 23.5, inMs: 3600000 })
  expect(nearestReset([limits[2], limits[3]], NOW)).toBeNull()
  expect(nearestReset([{ kind: 'weird', percentUsed: 2, resetsAt: iso(60) }], NOW)?.label).toBe('weird')
})

test('bandText joins ctx, reset, task and session segments', () => {
  const facts = {
    ...FACTS,
    limits: [{ kind: 'five_hour', percentUsed: 23.5, resetsAt: iso(2 * 3600 + 13 * 60) }],
    task: {
      input_tokens: 1000, output_tokens: 2500, cache_read_input_tokens: 11000, cache_creation_input_tokens: 345,
      turns: 4, runs: 2, agents: 1, cost_usd_estimate: 1, unknown_cost_runs: 0,
    },
  }
  const agents = { main: agent({ input_tokens: 900, output_tokens: 100 }), sub1: agent({ input_tokens: 99, output_tokens: 900 }) }
  expect(bandText(facts, agents, NOW)).toBe(
    'ctx 42% | 5h 23.5% resets in 2h13m | task 12.3k in 2.5k out, 2 runs | session 999 in 1k out, 1 agents',
  )
})

test('bandText shows task unreadable and omits an absent task', () => {
  const facts = { ...FACTS, task: { error: 'unreadable' as const } }
  expect(bandText(facts, {}, NOW)).toBe('ctx 42% | task unreadable | session 0 in 0 out, 0 agents')
  expect(bandText(FACTS, {}, NOW)).toBe('ctx 42% | session 0 in 0 out, 0 agents')
})

test('ctx drops to - when ctx_ts is over 600 s old', () => {
  const stale = { ...FACTS, ctxTs: NOW / 1000 - 601 }
  expect(bandText(stale, {}, NOW)).toMatch(/^ctx - \|/)
  expect(bandText({ ...FACTS, ctxTs: NOW / 1000 - 600 }, {}, NOW)).toMatch(/^ctx 42% \|/)
  expect(bandText({ ...FACTS, usedPct: null, ctxTs: null }, {}, NOW)).toMatch(/^ctx - \|/)
})

test('addTurn sums main and subagent turns separately', () => {
  const one = addTurn({}, undefined, { input_tokens: 10, output_tokens: 3, cache_read_input_tokens: 4, cache_creation_input_tokens: 1 })
  const two = addTurn(one, undefined, { input_tokens: 5, output_tokens: 1 })
  const three = addTurn(two, 'ag-1', { input_tokens: 7, output_tokens: 2 })
  expect(three.main).toEqual(agent({ input_tokens: 15, output_tokens: 4, cache_read_input_tokens: 4, cache_creation_input_tokens: 1, turns: 2 }))
  expect(three['ag-1']).toEqual(agent({ input_tokens: 7, output_tokens: 2, turns: 1 }))
  expect(one.main.turns).toBe(1)
})

test('snapshot carries the cost delta, floored at 0, or null', () => {
  const run = { id: 'run-12345678', cost_base_usd: 1, seq: 3, agents: {} }
  expect(snapshot(run, 3.5).cost_usd_estimate).toBe(2.5)
  expect(snapshot(run, 0.5).cost_usd_estimate).toBe(0)
  expect(snapshot(run, null).cost_usd_estimate).toBeNull()
  expect(snapshot({ ...run, cost_base_usd: null }, 3).cost_usd_estimate).toBeNull()
  expect(snapshot(run, 3)).toMatchObject({ v: 1, run: 'run-12345678', seq: 3 })
})

test('turn.complete totals reach the band by agent', async ($, on) => {
  const w = newWorld()
  const clock = stub(on, w)
  await boot($, clock)
  await $.turn.complete(turn(undefined, 100, 10))
  await $.turn.complete(turn('ag-1', 50, 5))
  const text = await band($)
  expect(text).toBe('ctx - | session 164 in 15 out, 1 agents')
})

test('a second session.start keeps the run, its seq and its totals', async ($, on) => {
  const w = newWorld({ HERDR_ENV: '1', HERDR_WORKSPACE_ID: 'ws1', HERDR_PANE_ID: 'p1' })
  const clock = stub(on, w)
  await boot($, clock)
  await $.turn.complete(turn(undefined, 1500, 200))
  await $.classic.Stop({})
  await clock.settle()
  await $.session.start({ cwd: '/repo', surface: 'terminal', isInteractive: true })
  await clock.settle()
  expect(await band($)).toBe('ctx - | session 1.5k in 200 out, 0 agents')
  await $.classic.Stop({})
  await clock.settle()
  const records = w.runs.filter(a => a[2] === 'record-usage').map(a => JSON.parse(a[a.length - 1]))
  expect(records.map(r => r.seq)).toEqual([1, 2])
  expect(records[1].run).toBe(records[0].run)
  expect(records[1].agents.main.turns).toBe(1)
})

test('inert without HERDR_ENV: nothing spawned, no band', async ($, on) => {
  const w = newWorld({})
  const clock = stub(on, w)
  await boot($, clock)
  await $.turn.complete(turn(undefined, 100, 10))
  await $.classic.Stop({})
  await clock.advance(120000)
  expect(w.runs).toEqual([])
  expect(await band($)).toBeUndefined()
})

test('Stop runs record-usage with the snapshot, an increasing seq and the cost delta', async ($, on) => {
  const w = newWorld({ HERDR_ENV: '1', HERDR_WORKSPACE_ID: 'ws1', HERDR_PANE_ID: 'p1', HOME: '/h' })
  w.stdout = '{"v":1,"used_pct":10,"ctx_ts":3600,"task_id":"t1","task":null}'
  const clock = stub(on, w)
  await boot($, clock)
  w.cost = 3.5
  await $.turn.complete(turn(undefined, 100, 10))
  await $.classic.Stop({})
  await clock.settle()
  await $.classic.Stop({})
  await clock.settle()
  const records = w.runs.filter(a => a[2] === 'record-usage')
  expect(records.length).toBe(2)
  expect(records[0].slice(0, 3)).toEqual(['python3', '/h/.claude/hooks/herdr_orch_core.py', 'record-usage'])
  expect(records[0].slice(3, 11)).toEqual([
    '--repo-path', '/repo', '--runtime', 'claude', '--session', 'sess-1', '--workspace', 'ws1',
  ])
  expect(records[0].slice(11, 14)).toEqual(['--pane-id', 'p1', '--json'])
  const first = JSON.parse(records[0][14])
  const second = JSON.parse(records[1][14])
  expect(first).toMatchObject({ v: 1, seq: 1, cost_usd_estimate: 2.5 })
  expect(first.agents.main.input_tokens).toBe(100)
  expect(second.seq).toBe(2)
  expect(second.run).toBe(first.run)
})

test('Stop and SessionEnd pass the result through unchanged', async ($, on) => {
  const w = newWorld({ HERDR_ENV: '1', HERDR_WORKSPACE_ID: 'ws1', HERDR_PANE_ID: 'p1' })
  w.runExit = 5
  const clock = stub(on, w)
  w.stop = { stopReason: 'beneath' }
  await boot($, clock)
  expect(await $.classic.Stop({})).toEqual({ stopReason: 'beneath' })
  await $.classic.SessionEnd({})
  await clock.settle()
  expect(w.runs.filter(a => a[2] === 'record-usage').length).toBe(2)
})

test('HERDR_PERSONAL=1 adds --personal once to usage-status and record-usage, otherwise never', async ($, on) => {
  const w = newWorld({ HERDR_ENV: '1', HERDR_WORKSPACE_ID: 'ws1', HERDR_PANE_ID: 'p1', HERDR_PERSONAL: '1' })
  w.stdout = '{"v":1,"used_pct":10,"ctx_ts":3600,"task_id":"t1","task":null}'
  const clock = stub(on, w)
  await boot($, clock)
  await $.turn.complete(turn(undefined, 100, 10))
  await $.classic.Stop({})
  await clock.settle()
  const verbs = w.runs.filter(a => a[2] === 'record-usage' || a[2] === 'usage-status')
  expect(verbs.some(a => a[2] === 'record-usage')).toBe(true)
  expect(verbs.some(a => a[2] === 'usage-status')).toBe(true)
  for (const argv of verbs) expect(argv.filter(a => a === '--personal').length).toBe(1)
})

test('without HERDR_PERSONAL no usage verb gets --personal', async ($, on) => {
  const w = newWorld({ HERDR_ENV: '1', HERDR_WORKSPACE_ID: 'ws1', HERDR_PANE_ID: 'p1' })
  w.stdout = '{"v":1,"used_pct":10,"ctx_ts":3600,"task_id":"t1","task":null}'
  const clock = stub(on, w)
  await boot($, clock)
  await $.turn.complete(turn(undefined, 100, 10))
  await $.classic.Stop({})
  await clock.settle()
  expect(w.runs.length).toBeGreaterThan(0)
  for (const argv of w.runs) expect(argv).not.toContain('--personal')
})
