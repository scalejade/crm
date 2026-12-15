import { authenticate, db, dbError, readJson, requireFields, route } from '@/lib/api-v1'
import { auditAdmin, requireAdmin } from '@/lib/integrations/admin'
import { profilePatch } from '@/lib/integrations/profile-config'

/** Create a standing prospecting objective. Paid tools still need admin budgets before they spend. */
export const POST = route('admin.prospecting_profiles.create', async (req) => {
  const caller = await authenticate(req)
  requireAdmin(caller)
  const body = await readJson(req)
  requireFields(body, 'name')
  const { data, error } = await db().from('prospecting_profiles').insert({ ...profilePatch(body), created_by: caller.actor }).select().single()
  if (error) throw dbError(error)
  await auditAdmin(caller, 'prospecting_profile', data.id, 'create', profilePatch(body))
  return { status: 201, body: { data } }
})
