import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'

/** Settle a report that failed or matched nothing: { action: "replay" } or { action: "dismiss", reason }. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/outreach/events/[id]'>) {
  const { id } = await ctx.params
  return route('outreach.events.settle', async () => {
    const caller = await authenticate(req)
    requireKinds(caller, 'human')
    if (!caller.canApprove) throw new ApiError(403, 'Only an admin settles delivery reports')
    const body = await readJson(req)
    const { data, error } = await db().rpc('settle_provider_event', { p_id: id, p_action: body.action ?? null, p_reason: body.reason ?? null, p_actor: caller.actor })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}
