import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'
import { BULKO_ACCOUNT } from '@/lib/bulko'

/** Delivery reports: what arrived, what failed and what is missing. For people: open events hold an address. */
export const GET = route('outreach.events', async (req) => {
  requireKinds(await authenticate(req), 'human')
  const { data, error } = await db().rpc('outreach_reports')
  if (error) throw dbError(error)
  return { body: { data: { ...(data as object), configured: !!process.env.BULKO_WEBHOOK_SECRET, path: '/api/v1/webhooks/bulko/' } } }
})

/** Enter an event that only shows in the provider's dashboard: { type, address, bounce_type?, message_id?, occurred_at? }. */
export const POST = route('outreach.events.enter', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human')
  if (!caller.canApprove) throw new ApiError(403, 'Only an admin enters delivery reports')
  const { data, error } = await db().rpc('enter_provider_event', { p_account: BULKO_ACCOUNT, p: await readJson(req), p_actor: caller.actor })
  if (error) throw dbError(error)
  return { status: 201, body: { data } }
})
