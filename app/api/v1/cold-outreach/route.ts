import { authenticate, db, dbError, pick, readJson, requireFields, requireKinds, route } from '@/lib/api-v1'
import { COLD_FIELDS } from '@/lib/drafts'

/** Everything the cold outreach list shows. For people: it holds names, addresses and drafts. */
export const GET = route('cold_outreach.list', async (req) => {
  requireKinds(await authenticate(req), 'human')
  const { data, error } = await db().rpc('cold_overview')
  if (error) throw dbError(error)
  return { body: { data } }
})

/** Mark an approach as a cold email before its first email is sent. The approver confirms it. */
export const POST = route('cold_outreach.propose', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human', 'service')
  const body = await readJson(req)
  requireFields(body, 'segment', 'signal', 'signal_url')
  const { data, error } = await db().rpc('propose_cold_outreach', { p: pick(body, COLD_FIELDS), p_actor: caller.actor })
  if (error) throw dbError(error)
  return { status: 201, body: { data } }
})
