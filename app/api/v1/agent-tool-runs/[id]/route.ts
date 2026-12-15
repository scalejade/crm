import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { advanceRun, assertRunAccess, publicRun } from '@/lib/integrations/engine'

/** State, timestamps, usage and sanitized errors. Reading an active run also advances it. */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/agent-tool-runs/[id]'>) {
  const { id } = await ctx.params
  return route('agent_tool_runs.get', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const { data: run, error } = await db().from('tool_runs').select('*').eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!run) throw new ApiError(404, 'Run not found')
    await assertRunAccess(run, caller.actor, caller.kind === 'human' && caller.canApprove)
    return { body: { data: publicRun(await advanceRun(id)) } }
  })(req)
}
