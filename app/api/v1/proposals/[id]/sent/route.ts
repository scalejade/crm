import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'

/**
 * Confirm the admin submitted the approved proposal revision. Logs the submission on
 * the timeline and moves an earlier-stage deal to "Proposal sent".
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/proposals/[id]/sent'>) {
  const { id } = await ctx.params
  return route('proposals.sent', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    if (caller.kind === 'service' && caller.initiator !== 'admin') {
      throw new ApiError(403, 'Only the admin confirms a submission (set X-Initiator: admin when relaying it)')
    }
    const body = await readJson(req).catch(() => ({} as Record<string, unknown>))
    const { data, error } = await db().rpc('confirm_proposal_sent', {
      p_proposal_id: id, p_actor: caller.actor, p_sent_at: body.sent_at ?? null,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}
