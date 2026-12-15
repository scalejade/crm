import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'

/**
 * Resolve a duplicate review. "distinct" keeps both records. "merged" keeps `keep`,
 * moves all history to it and stores the other record's original id and fields in
 * record_aliases. Allowed for the admin and for Clara (enforced in the database).
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/duplicates/[id]/decision'>) {
  const { id } = await ctx.params
  return route('duplicates.decide', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    if (body.decision !== 'merged' && body.decision !== 'distinct') throw new ApiError(422, 'decision must be merged or distinct')
    if (body.decision === 'merged' && !body.keep) throw new ApiError(422, 'keep (record id to keep) is required to merge')
    const { data, error } = await db().rpc('resolve_duplicate', {
      p_review_id: id, p_decision: body.decision, p_keep: body.keep ?? null, p_actor: caller.actor,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  })(req)
}
