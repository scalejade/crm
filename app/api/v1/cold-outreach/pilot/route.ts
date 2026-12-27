import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** The latest pilot, both groups over the same 20 working days. Counts only: no names or messages. */
export const GET = route('cold_outreach.pilot', async (req) => {
  requireKinds(await authenticate(req), 'human', 'service')
  const { data, error } = await db().rpc('cold_pilot_report', { p_pilot: new URL(req.url).searchParams.get('pilot_id') || null })
  if (error) throw dbError(error)
  return { body: { data } }
})
