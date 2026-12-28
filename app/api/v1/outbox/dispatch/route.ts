import { createHmac } from 'node:crypto'
import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'

/**
 * Deliver pending outbox events to the agent service (POST AGENT_EVENTS_URL).
 * Call on a schedule (e.g. every minute). Each event is signed with
 * X-Signature: sha256=<hmac(AGENT_EVENTS_SECRET, body)>. The agent service must
 * deduplicate by event_id; failed deliveries retry with exponential backoff.
 */
export const POST = route('outbox.dispatch', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind !== 'service') throw new ApiError(403, 'Service token required')
  const target = process.env.AGENT_EVENTS_URL
  const secret = process.env.AGENT_EVENTS_SECRET
  if (!target || !secret) throw new ApiError(500, 'AGENT_EVENTS_URL and AGENT_EVENTS_SECRET must be set')

  // Delivery reports that failed get another try first, so what they stop is among the events below. A problem
  // here is visible in the readiness page and never keeps the other events back.
  const { error: reportsError } = await db().rpc('run_provider_events')
  if (reportsError) console.error(`[api/v1 outbox.dispatch] delivery reports ${reportsError.code ?? 'unknown'}`)

  const { data: events, error } = await db().from('outbox_events').select('*')
    .is('delivered_at', null).lte('next_attempt_at', new Date().toISOString())
    .order('id').limit(50)
  if (error) throw dbError(error)

  let delivered = 0
  let failed = 0
  for (const e of events ?? []) {
    const envelope = {
      event_id: e.event_id, type: e.type, schema_version: e.schema_version, occurred_at: e.occurred_at,
      deal_id: e.deal_id, lead_id: e.lead_id, record_version: e.record_version, correlation_id: e.correlation_id,
      data: e.data,
    }
    const payload = JSON.stringify(envelope)
    const signature = 'sha256=' + createHmac('sha256', secret).update(payload).digest('hex')
    try {
      const res = await fetch(target, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'x-signature': signature, 'x-event-id': e.event_id },
        body: payload,
        signal: AbortSignal.timeout(10_000),
      })
      if (!res.ok) throw new Error(`HTTP ${res.status}`)
      await db().from('outbox_events').update({ delivered_at: new Date().toISOString(), attempts: e.attempts + 1, last_error: null }).eq('id', e.id)
      delivered++
    } catch (err) {
      const attempts = e.attempts + 1
      const delaySec = Math.min(60 * 2 ** Math.min(attempts, 10), 6 * 3600)
      await db().from('outbox_events').update({
        attempts, last_error: String(err).slice(0, 500),
        next_attempt_at: new Date(Date.now() + delaySec * 1000).toISOString(),
      }).eq('id', e.id)
      failed++
      break // keep order: stop at the first failure and retry later
    }
  }
  return { body: { delivered, failed, remaining: (events?.length ?? 0) - delivered } }
})
