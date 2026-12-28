import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, readJson, pick, requireFields, requireInt, route, ApiError, isApprover, type Caller } from '@/lib/api-v1'

type Body = Record<string, unknown>
const SEND_CODES = ['recipient_suppressed', 'policy_rejected']
interface Attempt {
  id: string; state: string; draft_id: string; revision: number; provider_message_id: string
  recipients: string[]; activity_id: string | null; reserved_at: string; finalized_at: string | null
}

const view = (a: Attempt) => ({
  reservation_id: a.id, state: a.state, draft_id: a.draft_id, revision: a.revision, provider_message_id: a.provider_message_id,
  recipients: a.recipients, activity_id: a.activity_id, reserved_at: a.reserved_at, finalized_at: a.finalized_at,
})

/** Before SMTP: check everything and hold the send. Repeat it before every retry. */
async function reserve(id: string, caller: Caller, body: Body) {
  if (caller.kind !== 'service') throw new ApiError(403, 'Only the agent service reserves a send')
  requireFields(body, 'provider_account', 'provider_message_id')
  const p = {
    p_draft_id: id, p_revision: requireInt(body.revision, 'revision'), p_actor: caller.actor, p_initiator: caller.initiator,
    p_provider_account: String(body.provider_account), p_provider_message_id: String(body.provider_message_id),
  }
  // How the email is about to leave. A route that names its sending server compares every field.
  const t = body.transport
  if (t !== undefined && (!t || typeof t !== 'object' || Array.isArray(t))) throw new ApiError(422, 'transport must be an object')
  const { data, error } = t
    ? await db().rpc('reserve_split_send', { ...p, p_transport: pick(t as Body, ['smtp_host', 'mailbox', 'inbox_mode', 'from_name', 'reply_to', 'route_version']) })
    : await db().rpc('reserve_draft_send', p)
  if (error) throw dbError(error)
  return { body: { data: view(data as unknown as Attempt) } }
}

/** After SMTP: what happened. Only a person can settle an uncertain attempt. */
async function finalize(id: string, caller: Caller, body: Body) {
  requireFields(body, 'reservation_id', 'provider_message_id', 'outcome', 'occurred_at')
  if (Number.isNaN(Date.parse(String(body.occurred_at)))) throw new ApiError(422, 'occurred_at must be an ISO time')
  // Two refusals of the sending server mean something for the recipient or the text (setup.sql, 11.3).
  if (body.code !== undefined && (body.outcome !== 'failed' || !SEND_CODES.includes(body.code as string))) throw new ApiError(422, `code goes with outcome failed and is one of ${SEND_CODES.join(', ')}`)
  const detail = body.code ? `[${body.code}] ${body.detail ?? ''}`.trim() : typeof body.detail === 'string' ? body.detail.replace(/^\[/, '(') : null
  const { data, error } = await db().rpc('finalize_draft_send', {
    p_reservation: body.reservation_id, p_draft_id: id, p_revision: requireInt(body.revision, 'revision'),
    p_provider_message_id: body.provider_message_id, p_actor: caller.actor, p_outcome: body.outcome,
    p_at: body.occurred_at, p_detail: detail, p_person: caller.kind === 'human',
  })
  if (error) throw dbError(error)
  return { body: { data: view(data as unknown as Attempt) } }
}

/**
 * Without `phase`: a person confirms they sent the approved revision by hand. Logs the delivered
 * message and closes follow-ups linked to this draft; an opt-out after approval blocks it.
 * With `phase` "reserve" or "finalize": the coordinator's automated email (docs/api-v1.md).
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/drafts/[id]/sent'>) {
  const { id } = await ctx.params
  const phase = await req.clone().json().then(b => (b as Body | null)?.phase, () => undefined)
  return route('drafts.sent', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    if (caller.kind === 'human' ? !caller.canApprove && phase !== undefined : !(await isApprover(caller.initiator))) {
      throw new ApiError(403, 'Only an admin confirms a send (set X-Initiator to the admin\'s team key when relaying their confirmation)')
    }
    const body = await readJson(req)
    if (phase === 'reserve') return reserve(id, caller, body)
    if (phase === 'finalize') return finalize(id, caller, body)
    if (phase !== undefined) throw new ApiError(422, 'phase must be reserve or finalize')

    const revision = requireInt(body.revision, 'revision')
    if (caller.kind === 'service') {
      // The older one-step sender recorded an email before sending it. Once the two-step sender is
      // in use, or has started on this draft, that would report mail that may never leave.
      const { data: started, error } = await db().from('draft_send_attempts').select('id').eq('draft_id', id).limit(1)
      if (error && error.code !== 'PGRST205' && error.code !== '42P01') throw dbError(error)
      if (process.env.CRM_REQUIRE_DRAFT_SEND_PHASES === 'true' || started?.length) {
        throw new ApiError(422, 'Automated sends need phase reserve and finalize; see GET /capabilities/')
      }
    }
    const { data, error } = await db().rpc('confirm_draft_sent', {
      p_draft_id: id, p_revision: revision, p_actor: caller.actor,
      p_sent_at: body.sent_at ?? null, p_provider_account: body.provider_account ?? null,
      p_provider_message_id: body.provider_message_id ?? null,
    })
    if (error) throw dbError(error)
    return { body: { data } }
  }, { replay: phase === undefined })(req)
}
