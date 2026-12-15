import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { agentToolView, spendSummary } from '@/lib/integrations/admin'

/**
 * Tools the authenticated agent may use right now, plus the ones it is granted but cannot
 * use (paused account, disabled tool, exhausted budget) so it can report blocked coverage.
 */
export const GET = route('agent_tools.list', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
  const { data: grants, error } = await db().from('tool_grants')
    .select('*, agent_tools(*, integration_accounts(id, provider, mode, status, label))').eq('agent_key', caller.actor)
  if (error) throw dbError(error)
  const spend = await spendSummary()
  const available = []
  const unavailable = []
  for (const g of grants ?? []) {
    const t = g.agent_tools
    const account = t?.integration_accounts
    if (!t || !account || account.status === 'removed') continue
    const view = agentToolView(t, account, g, spend.by_tool[t.id])
    const reason = !t.enabled ? 'tool disabled by admin'
      : account.status !== 'active' ? `provider account ${account.status}`
      : view.cost.remaining_today === 0 ? 'daily budget exhausted'
      : view.cost.remaining_month === 0 ? 'monthly budget exhausted' : null
    if (reason) unavailable.push({ id: t.id, name: t.name, category: t.category, provider: account.provider, reason })
    else available.push(view)
  }
  return { body: { data: available, unavailable } }
})
