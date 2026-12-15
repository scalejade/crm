import { authenticate, audit, db, dbError, readJson, requireFields, route, ApiError } from '@/lib/api-v1'
import { validateRevision } from '@/lib/drafts'

/** Create a draft with its first revision. Drafts are never sent by the CRM; the admin sends manually. */
export const POST = route('drafts.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'owner')
  if (!body.deal_id && !body.lead_id) throw new ApiError(422, 'Link to deal_id or lead_id')
  const revision = validateRevision(body)

  const client = db()
  const { data: draft, error } = await client.from('sales_drafts').insert({
    user_id: caller.userId, deal_id: body.deal_id ?? null, lead_id: body.lead_id ?? null,
    owner: body.owner, purpose: body.purpose ?? null,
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
