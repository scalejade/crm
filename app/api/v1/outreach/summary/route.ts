import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** How much waits for a decision, never who. For the private digest. */
export const GET = route('outreach.summary', async (req) => {
  requireKinds(await authenticate(req), 'human', 'service')
  const { data, error } = await db().rpc('outreach_review_summary')
  if (error) throw dbError(error)
  return { body: { data } }
})
