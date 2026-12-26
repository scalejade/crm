import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { profileServices } from '@/lib/integrations/profile-view'

/**
 * Prospecting work for the agent service: queues any scheduled window that is due
 * (one run per profile and window, never twice) and returns queued runs with their
 * profile. Claim a run before working on it. To only look, use GET /prospecting/profiles/.
 */
export const GET = route('prospecting.assignments', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind !== 'service') throw new ApiError(403, 'Agent service token required')
  const { error: qErr } = await db().rpc('enqueue_due_prospecting', {})
  if (qErr) throw dbError(qErr)
  const { data, error } = await db().from('prospecting_runs').select('*, prospecting_profiles(*)')
    .eq('status', 'queued').order('window_start')
  if (error) throw dbError(error)
  const mine = (data ?? []).filter(r => {
    const p = r.prospecting_profiles
    return p && (p.owner_key === caller.actor || p.accountable_key === caller.actor)
  })
  return { body: { data: mine.map(r => ({ ...r, prospecting_profiles: { ...r.prospecting_profiles, ...profileServices(r.prospecting_profiles.services) } })) } }
})
