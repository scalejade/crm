import { authenticate, db, dbError, pick, readJson, requireFields, requireKinds, route, ApiError } from '@/lib/api-v1'
import { COLD_MAIL_KINDS } from '@/lib/cold-outreach'

/**
 * What a mailbox received about a cold email: a reply, an opt-out, an automatic reply, a bounce, a
 * delivery problem or a complaint. Send ids and kinds only, never the text. The thread is paused or
 * ended before anyone reads the message. Deduplicates on kind + provider_message_id.
 */
export const POST = route('cold_outreach.mail', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'service', 'human')
  const body = await readJson(req)
  requireFields(body, 'kind', 'provider_message_id')
  if (!COLD_MAIL_KINDS.includes(body.kind as never)) throw new ApiError(422, `kind must be one of ${COLD_MAIL_KINDS.join(', ')}`)
  if (body.references !== undefined && (!Array.isArray(body.references) || body.references.length > 100 || body.references.some(r => typeof r !== 'string'))) {
    throw new ApiError(422, 'references must be a list of at most 100 message ids')
  }
  const p = pick(body, ['kind', 'provider_message_id', 'references', 'address', 'needs_thread', 'occurred_at', 'return_on', 'cold_thread_id'])
  const { data, error } = await db().rpc('record_cold_mail', { p, p_actor: caller.actor })
  if (error) throw dbError(error)
  return { body: { data } }
}, { replay: false })
