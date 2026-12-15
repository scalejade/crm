import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, readJson, requireInt, route, ApiError } from '@/lib/api-v1'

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

    const { data, error } = await db().from('approvals').update({
      status: decision, decided_by: approver, decided_via: via, decided_at: new Date().toISOString(),
      comment: (body.comment as string) ?? null,
    }).eq('id', id).eq('status', 'pending').select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) {
      // Lost a race with a concurrent click: return the stored outcome.
      const { data: now } = await db().from('approvals').select('*').eq('id', id).single()
      if (now?.status === decision) return { body: { data: now, replay: true } }
      throw new ApiError(409, `Approval is already ${now?.status}`)
    }
    await audit({ ...caller, actor: approver }, 'approval', id, decision, { revision, via }, data.comment ?? undefined)
    return { body: { data } }
  })(req)
}
