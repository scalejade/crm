import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** Every email waiting for a decision, in the order to decide it. For people: it holds names, addresses and texts. */
export const GET = route('outreach.review', async (req) => {
  requireKinds(await authenticate(req), 'human')
  const { data, error } = await db().rpc('outreach_queue')
  if (error) throw dbError(error)
  return { body: { data } }
})
