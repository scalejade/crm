import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, pick, readJson, requireInt, route, ApiError } from '@/lib/api-v1'
import { CLASSIFICATION_FIELDS } from '@/lib/commercial'

/**
 * Convert a lead into a deal; earlier activities, follow-ups and drafts move with it.
 * A person does this in the CRM. Agents recommend it (recommended_action on the lead).
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/leads/[id]/convert'>) {
  const { id } = await ctx.params
  return route('leads.convert', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'human') throw new ApiError(403, 'A person converts leads in the CRM; recommend it on the lead instead')
    const body = await readJson(req)
    const expected = requireInt(body.expected_version, 'expected_version')
    const deal = pick(body, ['title', 'value', 'stage', 'notes', 'owner', 'currency', 'next_action', 'next_review_at',
      'value_status', ...CLASSIFICATION_FIELDS])
    const { data, error } = await db().rpc('convert_lead', {
      p_lead_id: id, p_expected_version: expected, p_actor: caller.actor, p_task_ref: caller.taskRef, p_deal: deal,
    })
    if (error) throw dbError(error)
    return { status: 201, body: { data } }
  })(req)
}
