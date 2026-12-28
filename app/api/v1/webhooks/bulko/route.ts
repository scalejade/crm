import { ApiError, db, route } from '@/lib/api-v1'
import { BULKO_ACCOUNT, MAX_EVENT_BYTES, parseEvent, signatureProblem } from '@/lib/bulko'

/** Signed with a secret of its own. It opens nothing else, and no token opens this route. */
function secret() {
  const value = process.env.BULKO_WEBHOOK_SECRET
  const reused = value && [process.env.CRM_API_TOKEN, process.env.CRM_LARK_GATEWAY_TOKEN, process.env.CRM_WEBSITE_INTAKE_TOKEN, process.env.AGENT_EVENTS_SECRET].includes(value)
  if (!value || reused) throw new ApiError(503, 'Delivery reports are not configured')
  return value
}

async function refuse(status: number, code: string): Promise<never> {
  // Counted for the settings page. The request itself is neither logged nor stored.
  await db().rpc('reject_provider_event', { p_account: BULKO_ACCOUNT, p_code: code })
  throw new ApiError(status, 'Not accepted', { code })
}

/** The body as it arrived, given up on as soon as it is too long. */
async function readRaw(req: Request): Promise<Uint8Array> {
  if (Number(req.headers.get('content-length') ?? 0) > MAX_EVENT_BYTES) throw new ApiError(413, 'Body is too large')
  const chunks: Uint8Array[] = []
  let size = 0
  for (const reader = req.body?.getReader(); reader;) {
    const { done, value } = await reader.read()
    if (done) break
    if ((size += value.byteLength) > MAX_EVENT_BYTES) { await reader.cancel(); throw new ApiError(413, 'Body is too large') }
    chunks.push(value)
  }
  return Buffer.concat(chunks)
}

/**
 * Bulko reports what happened to an email: delivered, bounced, complained, unsubscribed. The signature is checked
 * against the exact bytes; then the event is stored once and applied. 200 means stored, also for a repeat and for an
 * event nothing could be done with. Anything not stored answers with an error, so Bulko tries again.
 */
export const POST = route('webhooks.bulko', async (req) => {
  const key = secret()
  const raw = await readRaw(req)
  const bad = signatureProblem(req.headers.get('bulko-signature'), raw, key)
  if (bad) return refuse(401, bad)
  const event = parseEvent(raw, { event: req.headers.get('bulko-event'), id: req.headers.get('bulko-event-id') })
  if (typeof event === 'string') return refuse(422, event)

  const { data, error } = await db().rpc('receive_provider_event', { p_account: BULKO_ACCOUNT, p: event })
  if (error) {
    // The message could quote the address, so only the code is logged.
    console.error(`[api/v1 webhooks.bulko] ${error.code ?? 'unknown'}`)
    throw new ApiError(500, 'The event could not be stored')
  }
  const { duplicate, state } = data as { duplicate: boolean; state: string }
  return { body: { data: { received: true, duplicate, state } } }
}, { replay: false })
