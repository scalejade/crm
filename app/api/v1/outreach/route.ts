import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** Whether sending is on, paused or off, per route. Holds no buyer data, so the agent service reads it too. */
export const GET = route('outreach.state', async (req) => {
  requireKinds(await authenticate(req), 'human', 'service')
  const { data, error } = await db().rpc('outreach_state')
  if (error) throw dbError(error)
  return { body: { data } }
})
