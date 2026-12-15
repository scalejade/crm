import { authenticate, db, dbError, pick, readJson, requireFields, route, ApiError } from '@/lib/api-v1'

const FIELDS = ['deal_id', 'lead_id', 'contact_id', 'kind', 'direction', 'visibility', 'buyer_signal', 'occurred_at',
  'subject', 'body', 'provider', 'provider_account', 'provider_message_id', 'reconnect_at'] as const

/**
 * Record an interaction. Deduplicated by (provider_account, provider_message_id).
 * An inbound buyer message pauses open outreach for that buyer on every channel.
 * buyer_signal: positive → handed to Adrian (Raka's follow-ups cancelled); rejection →
 * deal Lost; reconnect_later → reminder at reconnect_at; opt_out → contact suppressed.
 */
export const POST = route('activities.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'kind')
  if (!body.deal_id && !body.lead_id && !body.contact_id) throw new ApiError(422, 'Link to deal_id, lead_id or contact_id')
  if (body.provider_message_id && !body.provider_account) throw new ApiError(422, 'provider_account is required with provider_message_id')

  const row = { ...pick(body, FIELDS), user_id: caller.userId, actor: caller.actor, task_ref: caller.taskRef }

  const { data, error } = await db().from('activities').insert(row).select().single()
  if (error?.code === '23505' && body.provider_message_id) {
    const { data: existing, error: readErr } = await db().from('activities').select('*')
      .eq('provider_account', body.provider_account as string)
      .eq('provider_message_id', body.provider_message_id as string).single()
    if (readErr) throw dbError(readErr)
    return { status: 200, body: { data: existing, created: false } }
  }
  if (error) throw dbError(error)
  return { status: 201, body: { data, created: true } }
})
