import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/**
 * Archive what stayed silent, resume after absences, and return the work that is due now. The
 * agent service calls this every few minutes. Repeating it changes nothing, so it is never replayed
 * from a stored answer.
 */
export const POST = route('cold_outreach.run', async (req) => {
  requireKinds(await authenticate(req), 'service')
  const { data, error } = await db().rpc('run_cold_outreach')
  if (error) throw dbError(error)
  return { body: { data } }
}, { replay: false })
