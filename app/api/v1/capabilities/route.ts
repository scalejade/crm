import { authenticate, db, route } from '@/lib/api-v1'

/**
 * Optional features this CRM supports. A client must see `true` here before using one; a missing
 * or false value means "do not try". Reading it switches nothing on.
 */
export const GET = route('capabilities.get', async (req) => {
  await authenticate(req)
  // The database answers, so an app deployed before the upgrade promises nothing.
  const { data, error } = await db().rpc('capabilities')
  const has = (error ? {} : data ?? {}) as Record<string, unknown>
  return { body: { data: { draft_send_phases: has.draft_send_phases === true, cold_follow_ups: has.cold_follow_ups === true, outreach_gate: has.outreach_gate === true, split_transport: has.split_transport === true, delivery_reports: has.delivery_reports === true, conversation_ownership: has.conversation_ownership === true } } }
})
