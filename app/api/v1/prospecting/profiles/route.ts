import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { profileServices } from '@/lib/integrations/profile-view'

const FIELDS = 'id, name, status, markets, industries, company_size_min, company_size_max, decision_makers, services, notes, ' +
  'discovery_goal, qualification_goal, schedule_days, schedule_time, time_zone, owner_key, accountable_key, updated_at'

interface Profile { id: string; services: string[] | null; owner_key: string; accountable_key: string }

/**
 * The recurring searches the CRM schedules, to check for overlap before starting another one.
 * Only reads: nothing is queued or claimed (GET /prospecting/assignments/ does queue due work).
 * An agent sees the profiles it owns or is accountable for; an admin sees all.
 */
export const GET = route('prospecting.profiles', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'human' ? !caller.canApprove : !['nadia', 'raka'].includes(caller.actor)) {
    throw new ApiError(403, 'Not allowed for this caller')
  }
  const [profiles, runs] = await Promise.all([
    db().from('prospecting_profiles').select(FIELDS).order('name'),
    db().from('prospecting_runs').select('profile_id, status, created_at, finished_at').order('created_at', { ascending: false }).limit(1000),
  ])
  if (profiles.error) throw dbError(profiles.error)
  if (runs.error) throw dbError(runs.error)
  const data = (profiles.data as unknown as Profile[])
    .filter(p => caller.kind === 'human' || p.owner_key === caller.actor || p.accountable_key === caller.actor)
    .map(p => {
      const own = (runs.data ?? []).filter(r => r.profile_id === p.id)
      return {
        ...p,
        ...profileServices(p.services),
        scheduler: 'crm',
        queued_runs: own.filter(r => r.status === 'queued').length,
        running_runs: own.filter(r => r.status === 'claimed').length,
        last_run: own[0] ? { status: own[0].status, created_at: own[0].created_at, finished_at: own[0].finished_at } : null,
      }
    })
  return { body: { data } }
})
