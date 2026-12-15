import { authenticate, audit, db, dbError, readJson, requireInt, route, ApiError } from '@/lib/api-v1'

/** Ask the admin to approve the exact current revision of a draft (or a proposal). */
export const POST = route('approvals.request', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  if (!body.draft_id === !body.proposal_id) throw new ApiError(422, 'Provide exactly one of draft_id or proposal_id')

  let revision: number
  if (body.draft_id) {
    revision = requireInt(body.revision, 'revision')
    const { data: existing } = await db().from('approvals').select('*')
      .eq('draft_id', body.draft_id as string).eq('revision', revision).eq('status', 'pending').maybeSingle()
    if (existing) return { status: 200, body: { data: existing, created: false } }
  } else {
    const { data: p, error } = await db().from('proposals').select('revision').eq('id', body.proposal_id as string).single()
    if (error) throw dbError(error)
    revision = p.revision
    const { data: existing } = await db().from('approvals').select('*')
      .eq('proposal_id', body.proposal_id as string).eq('status', 'pending').maybeSingle()
    if (existing) return { status: 200, body: { data: existing, created: false } }
  }

  const { data, error } = await db().from('approvals').insert({
    user_id: caller.userId, draft_id: body.draft_id ?? null, proposal_id: body.proposal_id ?? null,
    revision, requested_by: caller.actor,
  }).select().single()
  if (error) throw dbError(error)
  await audit(caller, 'approval', data.id, 'request', { draft_id: body.draft_id, proposal_id: body.proposal_id, revision })
  return { status: 201, body: { data, created: true } }
})

/** Pending approvals (for the Lark card and the founder inbox). */
export const GET = route('approvals.list', async (req) => {
  await authenticate(req)
  const status = new URL(req.url).searchParams.get('status') ?? 'pending'
  const { data, error } = await db().from('approvals')
    .select('*, sales_drafts(id, purpose, deal_id, lead_id, owner, current_revision), proposals(id, deal_id, revision, currency, amount)')
    .eq('status', status).order('requested_at').limit(200)
  if (error) throw dbError(error)
  return { body: { data } }
})
