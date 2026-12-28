import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, pick, readJson, requireInt, route, ApiError } from '@/lib/api-v1'

const DECISIONS = ['approved', 'changes_requested', 'rejected'] as const

/**
 * Decide an approval. Accepted only from:
 *  - the admin signed in to the CRM (Supabase token), or
 *  - the Lark gateway token, with the Lark user id that clicked the card
 *    (the gateway has already verified the Lark callback signature).
 * The revision must still be current. Repeating the same decision returns the
 * stored result; a different decision on a decided approval is a conflict.
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/approvals/[id]/decision'>) {
  const { id } = await ctx.params
  return route('approvals.decide', async () => {
    const caller = await authenticate(req)
    const body = await readJson(req)
    const decision = body.decision as (typeof DECISIONS)[number]
    if (!DECISIONS.includes(decision)) throw new ApiError(422, `decision must be one of ${DECISIONS.join(', ')}`)
    const revision = requireInt(body.revision, 'revision')

    let approver: string
    let via: 'crm' | 'lark'
    if (caller.kind === 'human') {
      if (!caller.canApprove) throw new ApiError(403, 'You cannot approve')
      approver = caller.actor
      via = 'crm'
    } else if (caller.kind === 'lark') {
      const larkUser = typeof body.lark_user_id === 'string' ? body.lark_user_id : ''
      const { data: m } = await db().from('team_members').select('key, can_approve, active').eq('lark_user_id', larkUser).maybeSingle()
      if (!larkUser || !m || !m.can_approve || !m.active) throw new ApiError(403, 'Lark user is not an approver')
      approver = m.key
      via = 'lark'
    } else {
      throw new ApiError(403, 'Agents cannot decide approvals')
    }

    const { data: cur, error: curErr } = await db().from('approvals').select('*').eq('id', id).maybeSingle()
    if (curErr) throw dbError(curErr)
    if (!cur) throw new ApiError(404, 'Approval not found')
    if (cur.revision !== revision) throw new ApiError(409, `Approval is for revision ${cur.revision}, not ${revision}`)
    if (cur.status !== 'pending') {
      if (cur.status === decision) return { body: { data: cur, replay: true } }
      throw new ApiError(409, `Approval is already ${cur.status}`, { status: cur.status })
    }

    // `confirm_cold` also confirms the thread as a cold email. The database does both or neither.
    const cold = body.confirm_cold
    if (cold != null && (typeof cold !== 'object' || Array.isArray(cold))) throw new ApiError(422, 'confirm_cold must be an object')
    const { data, error } = await db().rpc('decide_draft', {
      p_approval: id, p_revision: revision, p_decision: decision, p_actor: approver, p_via: via,
      p_comment: typeof body.comment === 'string' ? body.comment : null,
      p_cold: cold && decision === 'approved' ? pick(cold as Record<string, unknown>, ['country', 'time_zone']) : null,
    })
    if (error) throw dbError(error)
    await audit({ ...caller, actor: approver }, 'approval', id, decision, { revision, via, ...(cold ? { confirmed_cold: true } : {}) }, (data as { comment: string | null }).comment ?? undefined)
    return { body: { data } }
  })(req)
}
