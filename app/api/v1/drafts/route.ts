import { authenticate, audit, db, dbError, isApprover, pick, readJson, requireFields, route, ApiError } from '@/lib/api-v1'
import { COLD_FIELDS, validateRevision } from '@/lib/drafts'

/**
 * Create a draft with its first revision. Drafts are never sent by the CRM; the admin sends manually.
 * `cold_outreach` marks it as the first email of a cold approach; `cold_thread_id` as the follow-up
 * that is due in one. The database checks both.
 */
export const POST = route('drafts.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'owner')
  if (!body.deal_id && !body.lead_id) throw new ApiError(422, 'Link to deal_id or lead_id')
  if (caller.kind === 'service' && body.owner !== caller.actor) throw new ApiError(403, `${caller.actor} does not write in the name of ${body.owner}`)
  const revision = validateRevision(body)
  // Recorded when an admin asked for this text. It is no approval and opens no way around the send rules.
  const askedBy = caller.kind === 'service' && await isApprover(caller.initiator) ? caller.initiator : null

  const client = db()
  let coldThread = body.cold_thread_id as string | undefined
  if (body.cold_outreach) {
    if (coldThread) throw new ApiError(422, 'Send cold_outreach for a first email or cold_thread_id for a follow-up, not both')
    const first = (revision.recipients as { contact_id?: string; address?: string }[])[0]
    // Proposing twice returns the same record, so a retry after a failed draft adds nothing.
    const { data: t, error } = await client.rpc('propose_cold_outreach', {
      p: { contact_id: first.contact_id, address: first.address, ...pick(body.cold_outreach as Record<string, unknown>, COLD_FIELDS), draft_id: undefined, lead_id: body.lead_id, deal_id: body.deal_id },
      p_actor: caller.actor,
    })
    if (error) throw dbError(error)
    coldThread = (t as unknown as { id: string }).id
  }
  const { data: draft, error } = await client.from('sales_drafts').insert({
    user_id: caller.userId, deal_id: body.deal_id ?? null, lead_id: body.lead_id ?? null,
    owner: body.owner, purpose: body.purpose ?? null, asked_by: askedBy, ...(coldThread && { cold_thread_id: coldThread }),
  }).select().single()
  if (error) throw dbError(error)

  const { data: rev, error: revErr } = await client.from('sales_draft_revisions')
    .insert({ ...revision, draft_id: draft.id, revision: 1, created_by: caller.actor, task_ref: caller.taskRef })
    .select().single()
  if (revErr) {
    await client.from('sales_drafts').delete().eq('id', draft.id)
    throw dbError(revErr)
  }
  if (body.follow_up_id) {
    await client.from('follow_ups').update({ draft_id: draft.id }).eq('id', body.follow_up_id as string)
  }
  await audit(caller, 'sales_draft', draft.id, 'create', { revision: 1 })
  const { data } = await client.from('sales_drafts').select('*').eq('id', draft.id).single()
  return { status: 201, body: { data: { ...data, current: rev } } }
})
