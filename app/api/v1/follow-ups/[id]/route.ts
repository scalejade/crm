import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, pick, readJson, requireDeliveryDeal, requireInt, route, ApiError } from '@/lib/api-v1'
import { isDelivery } from '@/lib/agent-scope'

/**
 * Reschedule, reassign, pause, cancel or close a follow-up.
 *  - status "done" requires completion_evidence
 *  - status "cancelled" / "paused" requires status_reason
 *  - a follow-up linked to a draft closes only when the draft is confirmed sent
 */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/follow-ups/[id]'>) {
  const { id } = await ctx.params
  return route('follow_ups.update', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    const expected = requireInt(body.expected_version, 'expected_version')
    const patch = pick(body, ['action', 'owner', 'due_at', 'time_zone', 'status', 'completion_evidence', 'status_reason'])
    if (!Object.keys(patch).length) throw new ApiError(422, 'Nothing to change')

    const { data: cur, error: curErr } = await db().from('follow_ups').select('*').eq('id', id).maybeSingle()
    if (curErr) throw dbError(curErr)
    if (!cur) throw new ApiError(404, 'Follow-up not found')
    if (isDelivery(caller)) {
      if (cur.owner !== 'daniel' || (patch.owner && !['daniel', 'admin'].includes(patch.owner as string))) {
        throw new ApiError(403, 'daniel changes only his own follow-ups')
      }
      await requireDeliveryDeal(caller, cur.deal_id)
    }
    if (patch.status === 'done' && cur.draft_id) {
      const { data: draft } = await db().from('sales_drafts').select('status').eq('id', cur.draft_id).single()
      if (draft?.status !== 'sent') throw new ApiError(422, 'This follow-up closes when its draft is confirmed sent')
    }
    if (patch.status === 'open' && cur.contact_id && cur.kind === 'outreach') {
      const { data: c } = await db().from('contacts').select('do_not_contact').eq('id', cur.contact_id).single()
      if (c?.do_not_contact) throw new ApiError(422, 'Contact has opted out; outreach cannot be reopened')
    }
    if (patch.due_at && !patch.status && cur.escalated_at) patch.escalated_at = null

    const { data, error } = await db().from('follow_ups').update(patch).eq('id', id).eq('version', expected).select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) throw new ApiError(409, `Version conflict: expected ${expected}, current ${cur.version}`, { current_version: cur.version })
    await audit(caller, 'follow_up', id, 'update', { before: pick(cur, Object.keys(patch)), after: patch }, body.reason as string | undefined)
    return { body: { data } }
  })(req)
}
