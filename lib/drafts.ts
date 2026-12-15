import { ApiError } from '@/lib/api-v1'

const CHANNELS = ['email', 'whatsapp', 'linkedin', 'marketplace', 'other']

/** Validate and normalise the content of one draft revision. */
export function validateRevision(body: Record<string, unknown>) {
  const { channel, recipients, subject, attachments, commercial_terms, change_note } = body
  const text = body.body
  if (!CHANNELS.includes(channel as string)) throw new ApiError(422, `channel must be one of ${CHANNELS.join(', ')}`)
  if (!Array.isArray(recipients) || recipients.length === 0) throw new ApiError(422, 'recipients must be a non-empty array')
  for (const r of recipients) {
    if (!r || typeof r !== 'object' || (!r.contact_id && !r.address)) {
      throw new ApiError(422, 'each recipient needs contact_id or address')
    }
  }
  if (typeof text !== 'string' || !text.trim()) throw new ApiError(422, 'body is required')
  if (attachments !== undefined && !Array.isArray(attachments)) throw new ApiError(422, 'attachments must be an array')
  if (commercial_terms != null) {
    const t = commercial_terms as Record<string, unknown>
    if (typeof t !== 'object') throw new ApiError(422, 'commercial_terms must be an object')
    if (t.amount !== undefined && (typeof t.amount !== 'string' || !/^\d+(\.\d{1,2})?$/.test(t.amount))) {
      throw new ApiError(422, 'commercial_terms.amount must be a decimal string, e.g. "12000.00"')
    }
    if (t.amount !== undefined && !/^[A-Z]{3}$/.test(String(t.currency ?? ''))) {
      throw new ApiError(422, 'commercial_terms.currency must be an ISO 4217 code')
    }
  }
  return {
    channel, recipients, subject: (subject as string) ?? null, body: text,
    attachments: attachments ?? [], commercial_terms: commercial_terms ?? null, change_note: (change_note as string) ?? null,
  }
}
