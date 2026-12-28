import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** Qualified leads for whom one first draft may be prepared now. Empty while preparation is switched off. */
export const GET = route('outreach.candidates', async (req) => {
  requireKinds(await authenticate(req), 'human', 'service')
  const { data, error } = await db().rpc('outreach_candidates')
  if (error) throw dbError(error)
  return { body: { data } }
})
