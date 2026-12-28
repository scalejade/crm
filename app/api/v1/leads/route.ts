import { authenticate, db, dbError, readJson, requireFields, route, ApiError } from '@/lib/api-v1'

const SOURCE_TYPES = ['manual', 'event', 'forwarded_brief', 'import', 'inbound', 'marketplace', 'procurement', 'community', 'referral', 'discovery', 'other']

/** Capture a lead with evidence. Deduplicated by source + external id (or source URL). */
export const POST = route('leads.create', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'title', 'source_type', 'source_name')
  if (!SOURCE_TYPES.includes(body.source_type as string)) {
    throw new ApiError(422, `source_type must be one of ${SOURCE_TYPES.join(', ')}`)
  }
  const { evidence, ...lead } = body
  if (evidence !== undefined && !Array.isArray(evidence)) throw new ApiError(422, 'evidence must be an array')

  const { data, error } = await db().rpc('capture_lead', {
    p_user: caller.userId, p_actor: caller.actor, p_lead: lead, p_evidence: evidence ?? [],
  })
  if (error) throw dbError(error)
  const row = (data as { lead_id: string; created: boolean }[])[0]
  const { data: full, error: readErr } = await db()
    .from('leads').select('*, lead_evidence(*)').eq('id', row.lead_id).single()
  if (readErr) throw dbError(readErr)
  // The page the address was found on. Without it a cold email to this person is held, so a failure is not hidden.
  const contact = body.contact as { email?: string; source_url?: string } | undefined
  if (full.contact_id && contact?.email && contact.source_url) {
    const { error: srcErr } = await db().rpc('record_outreach_contact', { p: { contact_id: full.contact_id, address: contact.email, source_url: contact.source_url }, p_actor: caller.actor })
    if (srcErr) console.error('[api/v1 leads.create] contact source not recorded', srcErr.code)
  }
  return { status: row.created ? 201 : 200, body: { data: full, created: row.created } }
})

export const GET = route('leads.list', async (req) => {
  await authenticate(req)
  const url = new URL(req.url)
  const limit = Math.min(Number(url.searchParams.get('limit') ?? 50) || 50, 200)
  let q = db().from('leads').select('*, companies(id, name), lead_evidence(*)').order('captured_at', { ascending: false }).limit(limit)
  const status = url.searchParams.get('status')
  if (status) q = q.eq('status', status)
  const owner = url.searchParams.get('owner')
  if (owner) q = q.eq('owner', owner)
  const { data, error } = await q
  if (error) throw dbError(error)
  return { body: { data } }
})
