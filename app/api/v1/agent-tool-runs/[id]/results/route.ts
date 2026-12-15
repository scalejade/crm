import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { assertRunAccess, readResults } from '@/lib/integrations/engine'

/**
 * Normalized results with source evidence and how each relates to the CRM
 * (crm_match.status: new | existing_company | existing_contact | existing_lead | suppressed).
 * Fields are limited to the agent's grant. ?cursor=&limit= (max 200).
 */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/agent-tool-runs/[id]/results'>) {
  const { id } = await ctx.params
  return route('agent_tool_runs.results', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const { data: run, error } = await db().from('tool_runs').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!run) throw new ApiError(404, 'Run not found')
    await assertRunAccess(run, caller.actor, caller.kind === 'human' && caller.canApprove)
    const url = new URL(req.url)
    const cursor = Number(url.searchParams.get('cursor') ?? 0) || 0
    const limit = Math.min(Number(url.searchParams.get('limit') ?? 100) || 100, 200)
    const page = await readResults(run, caller.kind === 'service' ? caller.actor : null, cursor, limit)
    return { body: { data: page.items, simulated: page.simulated, status: run.status, partial: run.status === 'partial', next_cursor: page.next_cursor } }
  })(req)
}
