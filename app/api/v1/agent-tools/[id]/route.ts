import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { agentToolView, spendSummary } from '@/lib/integrations/admin'

/** One tool: operations, description, input schema, limits and remaining allowance. */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/agent-tools/[id]'>) {
  const { id } = await ctx.params
  return route('agent_tools.get', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
    const { data: g, error } = await db().from('tool_grants')
      .select('*, agent_tools(*, integration_accounts(id, provider, mode, status))').eq('agent_key', caller.actor).eq('tool_id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!g?.agent_tools) throw new ApiError(404, 'Tool not found or not granted to you', { code: 'not_granted' })
    const spend = await spendSummary()
    const t = g.agent_tools
    return {
      body: {
        data: {
          ...agentToolView(t, t.integration_accounts, g, spend.by_tool[t.id]),
          enabled: t.enabled && t.integration_accounts.status === 'active',
          account_status: t.integration_accounts.status,
        },
      },
    }
  })(req)
}
