import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, route, ApiError } from '@/lib/api-v1'
import { auditAdmin, requireAdmin } from '@/lib/integrations/admin'
import { profilePatch } from '@/lib/integrations/profile-config'

/** Edit, pause ("paused") or resume ("active") a prospecting profile. */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/admin/prospecting-profiles/[id]'>) {
  const { id } = await ctx.params
  return route('admin.prospecting_profiles.update', async () => {
    const caller = await authenticate(req)
    requireAdmin(caller)
    const patch = profilePatch(await readJson(req))
    const { data, error } = await db().from('prospecting_profiles').update({ ...patch, updated_at: new Date().toISOString() })
      .eq('id', id).select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) throw new ApiError(404, 'Profile not found')
    await auditAdmin(caller, 'prospecting_profile', id, 'update', patch)
    return { body: { data } }
  })(req)
}
