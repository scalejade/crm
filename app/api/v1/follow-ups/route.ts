import { authenticate, audit, db, dbError, pick, readJson, requireDeliveryDeal, requireFields, route, ApiError } from '@/lib/api-v1'
import { isDelivery } from '@/lib/agent-scope'

const FIELDS = ['deal_id', 'lead_id', 'contact_id', 'action', 'kind', 'owner', 'due_at', 'time_zone', 'draft_id'] as const

/** Create a sales follow-up (a buyer-facing commitment, not an agent execution task). */
export const POST = route('follow_ups.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'action', 'owner', 'due_at')
  if (!body.deal_id && !body.lead_id && !body.contact_id) throw new ApiError(422, 'Link to deal_id, lead_id or contact_id')

  await requireDeliveryDeal(caller, body.deal_id)
  if (isDelivery(caller) && (body.kind !== 'internal' || body.draft_id || !['daniel', 'admin'].includes(body.owner as string))) {
    throw new ApiError(403, 'daniel creates internal follow-ups for himself or the admin')
  }
  if (body.contact_id && body.kind === 'outreach') {
    const { data: c } = await db().from('contacts').select('do_not_contact').eq('id', body.contact_id as string).maybeSingle()
    if (c?.do_not_contact) throw new ApiError(422, 'Contact has opted out; outreach is blocked')
  }

  const { data, error } = await db().from('follow_ups')
    .insert({ ...pick(body, FIELDS), user_id: caller.userId, task_ref: caller.taskRef })
    .select().single()
  if (error) throw dbError(error)
  await audit(caller, 'follow_up', data.id, 'create', data)
  return { status: 201, body: { data } }
})

/** Open follow-ups, optionally due before a time (e.g. "who needs a reply today?"). */
export const GET = route('follow_ups.list', async (req) => {
  const caller = await authenticate(req)
  const url = new URL(req.url)
  let q = db().from('follow_ups')
    .select('*, deals(id, title, stage, owner), contacts(id, full_name, email, time_zone)')
    .in('status', (url.searchParams.get('status') ?? 'open').split(','))
    .order('due_at').limit(200)
  const before = url.searchParams.get('due_before')
  if (before) q = q.lte('due_at', before)
  const owner = url.searchParams.get('owner')
  if (isDelivery(caller)) q = q.eq('owner', 'daniel')
  else if (owner) q = q.eq('owner', owner)
  const { data, error } = await q
  if (error) throw dbError(error)
  return { body: { data } }
})
