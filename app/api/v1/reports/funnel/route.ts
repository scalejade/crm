import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { FUNNEL_GROUPS } from '@/lib/commercial'

/**
 * Sales funnel by opportunity. The cohort is every opportunity first approached (or, for
 * inbound, first heard from) between ?from= and ?to=, with outcomes counted up to ?cutoff=.
 * Contains no contract, cost or collection data.
 */
export const GET = route('reports.funnel', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const params = new URL(req.url).searchParams
  const groupBy = params.get('group_by') ?? 'acquisition_channel'
  if (!Object.hasOwn(FUNNEL_GROUPS, groupBy)) throw new ApiError(422, `group_by must be one of ${Object.keys(FUNNEL_GROUPS).join(', ')}`)
  const [from, to, cutoff] = ['from', 'to', 'cutoff'].map(k => {
    const v = params.get(k)
    if (v && Number.isNaN(Date.parse(v))) throw new ApiError(422, `${k} must be an ISO date`)
    return v || null
  })
  const { data, error } = await db().rpc('sales_funnel', { p_from: from, p_to: to, p_group_by: groupBy, p_cutoff: cutoff })
  if (error) throw dbError(error)
  return { body: { data } }
})
