import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, pick, readJson, requireFields, route, ApiError } from '@/lib/api-v1'

const FIELDS = ['requirements', 'assumptions', 'exclusions', 'risks', 'dependencies', 'open_questions',
  'effort_range', 'feasibility', 'budget_amount', 'budget_currency', 'budget_basis', 'decision_maker',
  'procurement_steps', 'timeline', 'summary'] as const
const ITEM_LISTS = ['requirements', 'assumptions', 'exclusions', 'risks', 'dependencies', 'open_questions'] as const
const BASES = ['buyer_confirmed', 'estimate', 'unknown']

/**
 * Record a technical or commercial assessment as a new immutable revision.
 * List items: { statement, basis: buyer_confirmed | estimate | unknown, source? }.
 * Unknown budget stays null (never 0).
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/deals/[id]/assessments'>) {
  const { id } = await ctx.params
  return route('deals.assessments.create', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    requireFields(body, 'kind')
    if (!['technical', 'commercial'].includes(body.kind as string)) throw new ApiError(422, 'kind must be technical or commercial')
    const fields = pick(body, FIELDS)
    for (const list of ITEM_LISTS) {
      const items = fields[list]
      if (items === undefined) continue
      if (!Array.isArray(items) || items.some(i => !i || typeof i.statement !== 'string' || !BASES.includes(i.basis))) {
        throw new ApiError(422, `${list} items need statement and basis (${BASES.join(' | ')})`)
      }
    }

    const { data: last } = await db().from('deal_assessments').select('revision')
      .eq('deal_id', id).eq('kind', body.kind).order('revision', { ascending: false }).limit(1).maybeSingle()
    const { data, error } = await db().from('deal_assessments').insert({
      ...fields, deal_id: id, kind: body.kind, revision: (last?.revision ?? 0) + 1,
      user_id: caller.userId, created_by: caller.actor, task_ref: caller.taskRef,
    }).select().single()
    if (error) throw dbError(error)
    await audit(caller, 'deal_assessment', data.id, 'create', { deal_id: id, kind: body.kind, revision: data.revision })
    return { status: 201, body: { data } }
  })(req)
}
