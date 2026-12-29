import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'

const PARTS = ['route', 'sender', 'mode', 'check', 'market', 'control'] as const

/**
 * Change one thing: `route` (provider, mailbox, limits), `sender` (the identity of one agent), `mode`
 * {route, mode, reason}, `check` (evidence), `market` (reviewed country) or `control` (draft preparation and the weekly plan).
 */
export const PATCH = route('outreach.configure', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human')
  if (!caller.canApprove) throw new ApiError(403, 'Only an admin changes outreach settings')
  const body = await readJson(req)
  const sent = PARTS.filter(k => body[k] && typeof body[k] === 'object' && !Array.isArray(body[k]))
  if (sent.length !== 1) throw new ApiError(422, `Send exactly one of ${PARTS.join(', ')}`)
  const p = body[sent[0]] as Record<string, unknown>
  const p_actor = caller.actor
  const { data, error } = sent[0] === 'mode'
    ? await db().rpc('set_outreach_mode', { p_route: p.route ?? null, p_mode: p.mode ?? null, p_reason: p.reason ?? null, p_actor })
    : await db().rpc({ route: 'save_outreach_route', sender: 'save_outreach_sender', check: 'record_outreach_check', market: 'save_outreach_market', control: 'save_outreach_control' }[sent[0]], { p, p_actor })
  if (error) throw dbError(error)
  return { body: { data } }
})
