import { authenticate, db, dbError, pick, readJson, requireFields, requireKinds, route } from '@/lib/api-v1'

/** Record where a business address was found. Only an admin records a permission or an introduction. */
export const POST = route('outreach.contact', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human', 'service')
  const body = await readJson(req)
  requireFields(body, 'contact_id')
  const { data, error } = await db().rpc('record_outreach_contact', { p: pick(body, ['contact_id', 'address', 'basis', 'source_url', 'permission', 'verified_at']), p_actor: caller.actor })
  if (error) throw dbError(error)
  return { body: { data } }
})
