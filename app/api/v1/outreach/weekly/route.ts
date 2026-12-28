import { authenticate, db, dbError, requireKinds, route, ApiError } from '@/lib/api-v1'

/** Outreach results between `from` and `to` (at most 400 days). Counts only; test data is counted apart. */
export const GET = route('outreach.weekly', async (req) => {
  requireKinds(await authenticate(req), 'human', 'service')
  const q = new URL(req.url).searchParams
  const to = new Date(q.get('to') ?? Date.now())
  const from = new Date(q.get('from') ?? to.getTime() - 7 * 86_400_000)
  if (Number.isNaN(+from) || Number.isNaN(+to) || from >= to || +to - +from > 400 * 86_400_000) throw new ApiError(422, 'from and to must be dates, at most 400 days apart')
  const { data, error } = await db().rpc('outreach_weekly', { p_from: from.toISOString(), p_to: to.toISOString() })
  if (error) throw dbError(error)
  return { body: { data } }
})
