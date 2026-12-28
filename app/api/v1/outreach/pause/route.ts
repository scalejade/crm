import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'

/**
 * Stop or resume sending, everywhere or on one route. Anyone in the team and every agent may stop it; the
 * database lets only an admin resume. Receiving, opt-outs and settling of sends continue.
 */
export const POST = route('outreach.pause', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human', 'service')
  const body = await readJson(req)
  if (typeof body.paused !== 'boolean') throw new ApiError(422, 'paused must be true or false')
  if (body.route != null && typeof body.route !== 'string') throw new ApiError(422, 'route must be the key of a route')
  if (!body.paused && caller.kind !== 'human') throw new ApiError(403, 'Only an admin resumes sending, in the CRM')
  const reason = typeof body.reason === 'string' ? body.reason.trim().slice(0, 500) || null : null
  const { data, error } = await db().rpc('set_outreach_pause', { p_route: body.route ?? null, p_paused: body.paused, p_reason: reason, p_actor: caller.actor })
  if (error) throw dbError(error)
  return { body: { data } }
}, { replay: false })
