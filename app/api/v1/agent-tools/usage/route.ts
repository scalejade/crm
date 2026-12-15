import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { spendSummary } from '@/lib/integrations/admin'

/** Agents allowed to review provider expenses for the whole team (work order §9). */
const EXPENSE_REVIEWERS = ['nadia', 'victoria']

/**
 * Usage and remaining allowance. Nadia and Victoria see every run by provider, period
 * and run (for reconciliation); other agents see only their own runs and tools.
 * Optional ?from=&to= (ISO) bound the period (default: this month, Asia/Jakarta).
 */
export const GET = route('agent_tools.usage', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const url = new URL(req.url)
  const from = url.searchParams.get('from') ?? undefined
  const to = url.searchParams.get('to') ?? undefined
  for (const v of [from, to]) if (v && Number.isNaN(Date.parse(v))) throw new ApiError(422, 'from/to must be ISO dates')

  const full = caller.kind === 'human' ? caller.canApprove : EXPENSE_REVIEWERS.includes(caller.actor)
  const spend = await spendSummary(from, to)
  const { data: tools, error } = await db().from('agent_tools')
    .select('id, name, cost_unit, daily_budget, monthly_budget, account_id, integration_accounts(provider, label)')
  if (error) throw dbError(error)

  const runs = full ? spend.runs : spend.runs.filter(r => r.agent_key === caller.actor)
  const byProvider: Record<string, Record<string, number>> = {}
  for (const r of runs) {
    if (r.simulated) continue
    const t = (tools ?? []).find(x => x.id === r.tool_id)
    const provider = (t?.integration_accounts as unknown as { provider: string } | null)?.provider ?? 'unknown'
    const amount = Number(r.actual_amount ?? r.reserved_amount ?? 0)
    byProvider[provider] ??= {}
    byProvider[provider][r.cost_unit] = (byProvider[provider][r.cost_unit] ?? 0) + amount
  }
  const allowances = (tools ?? []).map(t => {
    const used = spend.by_tool[t.id]?.[t.cost_unit] ?? { today: 0, period: 0 }
    return {
      tool_id: t.id, name: t.name, unit: t.cost_unit,
      spent_today: used.today, spent_period: used.period,
      remaining_today: t.daily_budget == null ? null : Math.max(0, Number(t.daily_budget) - used.today),
      remaining_month: t.monthly_budget == null ? null : Math.max(0, Number(t.monthly_budget) - used.period),
    }
  })
  return {
    body: {
      data: {
        scope: full ? 'team' : 'own',
        period: { from: spend.since, to: to ?? null },
        by_provider: byProvider,
        allowances,
        runs: runs.map(r => ({
          id: r.id, tool_id: r.tool_id, agent_key: r.agent_key, status: r.status, simulated: r.simulated,
          unit: r.cost_unit, reserved: Number(r.reserved_amount), actual: r.actual_amount == null ? null : Number(r.actual_amount),
          results: r.result_count, provider_run_id: r.provider_run_id, created_at: r.created_at, finished_at: r.finished_at,
        })),
      },
    },
  }
})
