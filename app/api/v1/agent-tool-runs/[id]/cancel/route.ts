import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { assertRunAccess, cancelRun, publicRun } from '@/lib/integrations/engine'

/** Request cancellation. The response reports any cost already incurred. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/agent-tool-runs/[id]/cancel'>) {
  const { id } = await ctx.params
  return route('agent_tool_runs.cancel', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const { data: run, error } = await db().from('tool_runs').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!run) throw new ApiError(404, 'Run not found')
    if (caller.kind === 'service' && run.agent_key !== caller.actor) throw new ApiError(403, 'Only the agent that started a run can cancel it')
    await assertRunAccess(run, caller.actor, caller.kind === 'human' && caller.canApprove)
    return { body: { data: publicRun(await cancelRun(id)) } }
  })(req)
}
