import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, requireInt, route, ApiError, isApprover } from '@/lib/api-v1'

/**
 * Confirm that the admin sent the approved revision manually. Logs the delivered
 * message on the timeline and closes follow-ups linked to this draft.
 * Re-checks suppression: an opt-out after approval blocks the send.
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/drafts/[id]/sent'>) {
  const { id } = await ctx.params
  return route('drafts.sent', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    if (caller.kind === 'service' && !(await isApprover(caller.initiator))) {
      throw new ApiError(403, 'Only an admin confirms a send (set X-Initiator to the admin\'s team key when relaying their confirmation)')
    }
    const body = await readJson(req)
    const revision = requireInt(body.revision, 'revision')
    const { data, error } = await db().rpc('confirm_draft_sent', {
      p_draft_id: id, p_revision: revision, p_actor: caller.actor,
      p_sent_at: body.sent_at ?? null, p_provider_account: body.provider_account ?? null,
      p_provider_message_id: body.provider_message_id ?? null,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}
