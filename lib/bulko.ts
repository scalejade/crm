// The delivery reports Bulko posts to /api/v1/webhooks/bulko (https://bulko.io/en/kb/api/webhooks/, read 2026-12-28).
// Checking only: what an event means is decided in the database (setup.sql, Part 11). No app imports, so tests can load it.
import { createHmac, timingSafeEqual } from 'node:crypto'

export const BULKO_ACCOUNT = 'bulko'
export const MAX_EVENT_BYTES = 64 * 1024
/** Seconds a signature stays valid, as documented. */
export const FRESH_SECONDS = 300
/** Events this CRM acts on; anything else with a valid signature is stored and ignored. */
export const BULKO_EVENTS = ['delivered', 'bounced', 'complained', 'unsubscribed'] as const
const BOUNCES = ['hard', 'soft', 'block', 'expired']
const SOURCES = ['campaign', 'smtp', 'link']

/** `Bulko-Signature: t=<unix seconds>,v1=<hex>` over `<t>.<raw body>`. Returns a code, or null when it is genuine. */
export function signatureProblem(header: string | null, raw: Uint8Array, secret: string, now = Date.now()): string | null {
  const parts = new Map((header ?? '').split(',').map(p => p.trim().split('=', 2) as [string, string]))
  const [t, v1] = [parts.get('t') ?? '', parts.get('v1') ?? '']
  if (!/^\d{9,12}$/.test(t) || !/^[0-9a-f]{64}$/.test(v1)) return 'signature_missing'
  const expected = createHmac('sha256', secret).update(`${t}.`).update(raw).digest()
  // The comparison comes first, so an old but genuine request can be told apart from a forged one.
  if (!timingSafeEqual(expected, Buffer.from(v1, 'hex'))) return 'signature_wrong'
  return Math.abs(now / 1000 - Number(t)) > FRESH_SECONDS ? 'signature_stale' : null
}

export interface ProviderEvent {
  event_id: string; type: string; source: string | null; message_id: string | null; address: string | null; bounce_type: string | null
  suppressed: boolean; code: string | null; is_test: boolean; occurred_at: string
}

const text = (v: unknown, max: number) => (typeof v === 'string' && v.length > 0 && v.length <= max ? v : null)
const iso = (v: unknown) => {
  const ms = typeof v === 'number' ? v * (v < 1e11 ? 1000 : 1) : typeof v === 'string' ? Date.parse(v) : NaN
  return Number.isNaN(ms) ? null : new Date(ms).toISOString()
}

/** The few fields that are kept, or a code saying what is wrong. The server's own words are dropped: they can quote an address. */
export function parseEvent(raw: Uint8Array, headers: { event: string | null; id: string | null }): ProviderEvent | string {
  let body: Record<string, unknown>
  try { body = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(raw)) } catch { return 'body_not_json' }
  const data = body?.data as Record<string, unknown> | undefined
  if (!body || typeof body !== 'object' || !data || typeof data !== 'object' || Array.isArray(data)) return 'body_shape'
  const [id, type] = [text(body.id, 200), text(body.type, 60)]
  if (!id || !type) return 'body_shape'
  if (headers.id !== id || headers.event !== type) return 'headers_differ'
  const known = (BULKO_EVENTS as readonly string[]).includes(type)
  const address = text(data.email, 320)
  const occurred_at = iso(data.timestamp) ?? iso(body.created_at)
  if (known) {
    if (!address || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(address)) return 'address_invalid'
    if (!SOURCES.includes(data.source as string)) return 'source_unknown'
    if (type === 'bounced' && !BOUNCES.includes(data.bounce_type as string)) return 'bounce_type_unknown'
    if (data.message_id != null && !/^<[^<>\s]{1,500}>$/.test(String(data.message_id))) return 'message_id_invalid'
    if (!occurred_at) return 'time_invalid'
  }
  const code = [data.smtp_code, data.enhanced_code].filter(c => /^[\d.]{3,12}$/.test(String(c ?? ''))).join(' ')
  return {
    event_id: id, type, source: text(data.source, 40), message_id: known ? text(data.message_id, 510) : null, address: known ? address!.toLowerCase() : null,
    bounce_type: type === 'bounced' ? data.bounce_type as string : null, suppressed: data.suppressed === true, code: code || null,
    is_test: data.test === true, occurred_at: occurred_at ?? new Date().toISOString(),
  }
}
