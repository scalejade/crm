import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, pick, readJson, requireInt, route, ApiError } from '@/lib/api-v1'

const EDITABLE = [
  'title', 'company_id', 'contact_id', 'owner', 'project', 'geography', 'buyer_role', 'vendor_intent',
  'technical_fit', 'procurement_route', 'eligibility', 'deadline_at', 'unknowns', 'decision', 'decision_reason',
  'company_size', 'decision_maker_name', 'buying_signals', 'inferred_needs', 'relevant_service',
  'qualification_score', 'score_reasoning', 'recommended_action',
] as const

const STATUS_FOR_DECISION: Record<string, string> = {
  pursue: 'qualified', research: 'qualifying', monitor: 'monitor', skip: 'skipped',
}

/** Update qualification. Requires expected_version (optimistic concurrency). */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/leads/[id]'>) {
  const { id } = await ctx.params
  return route('leads.update', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    const expected = requireInt(body.expected_version, 'expected_version')
    const patch: Record<string, unknown> = pick(body, EDITABLE)
    if (!Object.keys(patch).length) throw new ApiError(422, `Provide at least one of ${EDITABLE.join(', ')}`)
    if (typeof patch.decision === 'string') {
      if (!body.decision_reason) throw new ApiError(422, 'decision_reason is required with decision')
      patch.status = STATUS_FOR_DECISION[patch.decision] ?? 'new'
    }

    const { data, error } = await db().from('leads').update(patch).eq('id', id).eq('version', expected).select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) {
      const { data: cur } = await db().from('leads').select('version').eq('id', id).maybeSingle()
      if (!cur) throw new ApiError(404, 'Lead not found')
      throw new ApiError(409, `Version conflict: expected ${expected}, current ${cur.version}`, { current_version: cur.version })
    }
    await audit(caller, 'lead', id, 'update', patch, body.reason as string | undefined)
    return { body: { data } }
  })(req)
}
