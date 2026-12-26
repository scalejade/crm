import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, pick, readJson, requireInt, route, ApiError } from '@/lib/api-v1'
import { CLASSIFICATION_FIELDS } from '@/lib/commercial'

const FIELDS = ['stage', 'owner', 'next_action', 'next_review_at', 'waiting_reason', 'forecast_status',
  'closed_reason', 'value', 'currency', 'title', 'company_id', 'source',
  'value_status', 'loss_category', 'scope_confirmed_activity_id', 'repeat_of_deal_id', ...CLASSIFICATION_FIELDS] as const

/**
 * Change stage, owner or next action. Requires expected_version. Set
 * cancel_previous_owner_outreach to cancel the old owner's outreach in the same
 * transaction (e.g. a positive reply moves the deal from Raka to Adrian).
 * Marking Won or reopening a closed deal requires an approver (the admin).
 */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/deals/[id]'>) {
  const { id } = await ctx.params
  return route('deals.update', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    const expected = requireInt(body.expected_version, 'expected_version')
    const patch = pick(body, FIELDS)
    if (!Object.keys(patch).length) throw new ApiError(422, `Provide at least one of ${FIELDS.join(', ')}`)

    const { data, error } = await db().rpc('change_deal', {
      p_deal_id: id,
      p_expected_version: expected,
      p_actor: caller.actor,
      p_initiator: caller.initiator,
      p_task_ref: caller.taskRef,
      p_reason: (body.reason as string) ?? null,
      p_patch: patch,
      p_cancel_previous_owner_outreach: body.cancel_previous_owner_outreach === true,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}
