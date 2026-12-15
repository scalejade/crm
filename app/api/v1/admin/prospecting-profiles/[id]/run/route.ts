import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, requireAdmin } from '@/lib/integrations/admin'

/** Run a profile now: queues a manual run that the agent service picks up. */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/admin/prospecting-profiles/[id]/run'>) {
  const { id } = await ctx.params
  return route('admin.prospecting_profiles.run', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const { data: profile } = await db().from('prospecting_profiles').select('id, name').eq('id', id).maybeSingle()
    if (!profile) throw new ApiError(404, 'Profile not found')
    const { data: open } = await db().from('prospecting_runs').select('id, status').eq('profile_id', id).in('status', ['queued', 'claimed'])
    if (open?.length) throw new ApiError(409, `A run is already ${open[0].status} for this profile`)
    const { data, error } = await db().from('prospecting_runs').insert({
      profile_id: id, window_start: new Date().toISOString(), trigger: 'manual', status: 'queued', requested_by: caller.actor,
    }).select().single()
    if (error) throw dbError(error)
    await db().rpc('emit', { p_type: 'prospecting.requested', p_deal: null, p_lead: null, p_version: null,
      p_data: { prospecting_run_id: data.id, profile_id: id }, p_correlation: null })
    await auditAdmin(caller, 'prospecting_profile', id, 'run_now', { prospecting_run_id: data.id })
    return { status: 201, body: { data } }
  })(req)
}
