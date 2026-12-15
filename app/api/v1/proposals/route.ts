import { authenticate, audit, db, dbError, pick, readJson, requireFields, route, ApiError } from '@/lib/api-v1'

/** Save a new proposal revision for a deal. Earlier unsent revisions become superseded. */
export const POST = route('proposals.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'deal_id', 'currency', 'scope')
  if (!/^[A-Z]{3}$/.test(String(body.currency))) throw new ApiError(422, 'currency must be an ISO 4217 code')
  if (body.amount != null && (typeof body.amount !== 'string' || !/^\d+(\.\d{1,2})?$/.test(body.amount))) {
    throw new ApiError(422, 'amount must be a decimal string, e.g. "12000.00"')
  }
  const client = db()
  const { data: last } = await client.from('proposals').select('revision')
    .eq('deal_id', body.deal_id as string).order('revision', { ascending: false }).limit(1).maybeSingle()
  const revision = (last?.revision ?? 0) + 1

  const { data, error } = await client.from('proposals').insert({
    ...pick(body, ['deal_id', 'currency', 'amount', 'scope', 'assumptions', 'exclusions', 'milestones', 'delivery_date', 'document_url']),
    revision, user_id: caller.userId, created_by: caller.actor,
  }).select().single()
  if (error) throw dbError(error)

  // Older revisions that were never sent are superseded; their pending approvals expire.
  const { data: older } = await client.from('proposals').select('id')
    .eq('deal_id', body.deal_id as string).lt('revision', revision).in('status', ['draft', 'pending_approval', 'approved'])
  const olderIds = (older ?? []).map(p => p.id)
  if (olderIds.length) {
    await client.from('approvals').update({ status: 'expired', expired_reason: `superseded by proposal revision ${revision}` })
      .in('proposal_id', olderIds).in('status', ['pending', 'approved'])
    await client.from('proposals').update({ status: 'superseded' }).in('id', olderIds)
  }
  await audit(caller, 'proposal', data.id, 'create', { deal_id: body.deal_id, revision })
  return { status: 201, body: { data } }
})
