import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'

/** The agent service reports, per route, whether it could read the mailbox. Runs every time: an old answer is no reading. */
export const POST = route('outreach.health', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'service')
  const body = await readJson(req)
  const list = body.mailboxes
  if (!Array.isArray(list) || list.length > 10 || list.some(m => !m || typeof m !== 'object' || typeof m.route_key !== 'string' || typeof m.ok !== 'boolean')) {
    throw new ApiError(422, 'mailboxes must be a list of { route_key, ok }')
  }
  const bad = (v: unknown) => v !== undefined && (!v || typeof v !== 'object' || Array.isArray(v))
  if (list.some(m => bad(m.setup) || bad(m.outbound) || (m.outbound && typeof m.outbound.ok !== 'boolean') || (m.setup && !Array.isArray(m.setup.senders)))) {
    throw new ApiError(422, 'outbound needs ok, and setup needs senders')
  }
  const { data, error } = await db().rpc('report_outreach_health', { p: { mailboxes: list }, p_actor: caller.actor })
  if (error) throw dbError(error)
  return { body: { data } }
}, { replay: false })
