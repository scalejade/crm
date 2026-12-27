// Shared plumbing for the /api/v1 integration API used by the agent service.
//
// Authentication (see docs/api-v1.md):
//   * Agent service:  Authorization: Bearer <CRM_API_TOKEN>
//                     X-Actor: <team member key, e.g. "raka">   (required)
//                     X-Initiator: <who asked, e.g. "admin">    (optional)
//                     X-Task-Ref: <agent-service task id>       (optional)
//   * Lark gateway:   Authorization: Bearer <CRM_LARK_GATEWAY_TOKEN>  (approval decisions only)
//   * Human in CRM:   Authorization: Bearer <Supabase access token>
//   * Website server: Authorization: Bearer <CRM_WEBSITE_INTAKE_TOKEN>, accepted only by
//                     POST /intake/website/ and never by authenticate() below
//
// The service-role Supabase client is used for all v1 writes; permissions are
// enforced here and by database triggers (approvals, suppression, versions).
import { createClient } from '@supabase/supabase-js'
import { createHash, timingSafeEqual } from 'node:crypto'
import { adminUserId } from '@/lib/admin'
import { agentMayCall, isDelivery, larkMayCall } from '@/lib/agent-scope'

export type Caller =
  | { kind: 'service'; actor: string; initiator: string | null; taskRef: string | null; userId: string }
  | { kind: 'lark'; actor: 'lark-gateway'; initiator: null; taskRef: null; userId: string }
  | { kind: 'human'; actor: string; initiator: string; taskRef: null; userId: string; canApprove: boolean }

export class ApiError extends Error {
  constructor(public status: number, message: string, public details?: unknown) {
    super(message)
  }
}

function makeClient(url: string, key: string) {
  return createClient(url, key, { db: { schema: 'crm' }, auth: { persistSession: false } })
}
let cached: ReturnType<typeof makeClient> | null = null

/** Service-role client on the crm schema (untyped: v1 tables are not in types/database.ts). */
export function db() {
  if (cached) return cached
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL
  const key = process.env.SUPABASE_SERVICE_ROLE_KEY
  if (!url || !key) throw new ApiError(500, 'v1 API needs NEXT_PUBLIC_SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY')
  cached = makeClient(url, key)
  return cached
}

export function safeEqual(a: string, b: string) {
  const ha = createHash('sha256').update(a).digest()
  const hb = createHash('sha256').update(b).digest()
  return timingSafeEqual(ha, hb)
}


const KEY_RE = /^[a-z][a-z0-9_-]{1,40}$/

export async function authenticate(req: Request): Promise<Caller> {
  const header = req.headers.get('authorization') ?? ''
  const token = header.startsWith('Bearer ') ? header.slice(7).trim() : ''
  if (!token) throw new ApiError(401, 'Missing bearer token')
  // Make sure the admin account exists and is linked before any permission check.
  const ownerId = await adminUserId()

  const serviceToken = process.env.CRM_API_TOKEN
  if (serviceToken && safeEqual(token, serviceToken)) {
    const actor = req.headers.get('x-actor')?.trim().toLowerCase() ?? ''
    if (!KEY_RE.test(actor)) throw new ApiError(400, 'X-Actor header is required')
    const { data: member } = await db().from('team_members').select('key, kind, active').eq('key', actor).maybeSingle()
    if (!member || member.kind !== 'agent' || !member.active) {
      throw new ApiError(403, `X-Actor "${actor}" is not an active agent`)
    }
    if (!agentMayCall(actor, req.method, req.url)) throw new ApiError(403, `${actor} has no access to this; ask the admin`)
    const initiator = req.headers.get('x-initiator')?.trim().toLowerCase() || null
    const taskRef = req.headers.get('x-task-ref')?.trim().slice(0, 200) || null
    return { kind: 'service', actor, initiator, taskRef, userId: ownerId }
  }

  const larkToken = process.env.CRM_LARK_GATEWAY_TOKEN
  if (larkToken && safeEqual(token, larkToken)) {
    if (!larkMayCall(req.method, req.url)) throw new ApiError(403, 'The Lark gateway can only decide approvals')
    return { kind: 'lark', actor: 'lark-gateway', initiator: null, taskRef: null, userId: ownerId }
  }

  // Otherwise: a signed-in CRM user's Supabase access token.
  const { data, error } = await db().auth.getUser(token)
  if (error || !data.user) throw new ApiError(401, 'Invalid token')
  const { data: member } = await db()
    .from('team_members').select('key, can_approve, active').eq('auth_user_id', data.user.id).maybeSingle()
  if (!member || !member.active) throw new ApiError(403, 'This login is not linked to a team member')
  return {
    kind: 'human', actor: member.key, initiator: member.key, taskRef: null,
    userId: data.user.id, canApprove: !!member.can_approve,
  }
}

export function requireKinds<K extends Caller['kind']>(caller: Caller, ...kinds: K[]): asserts caller is Extract<Caller, { kind: K }> {
  if (!kinds.includes(caller.kind as K)) throw new ApiError(403, 'Not allowed for this caller')
}

export async function readJson<T = Record<string, unknown>>(req: Request): Promise<T> {
  try {
    const body = await req.json()
    if (!body || typeof body !== 'object' || Array.isArray(body)) throw new Error()
    return body as T
  } catch {
    throw new ApiError(400, 'Body must be a JSON object')
  }
}

export function requireFields(body: Record<string, unknown>, ...fields: string[]) {
  const missing = fields.filter(f => body[f] === undefined || body[f] === null || body[f] === '')
  if (missing.length) throw new ApiError(422, `Missing required field(s): ${missing.join(', ')}`)
}

export function requireInt(value: unknown, name: string): number {
  const n = typeof value === 'string' ? Number(value) : value
  if (typeof n !== 'number' || !Number.isInteger(n) || n < 0) throw new ApiError(422, `${name} must be a non-negative integer`)
  return n
}

/** Pick only the listed keys that are present in body. */
export function pick(body: Record<string, unknown>, keys: readonly string[]) {
  const out: Record<string, unknown> = {}
  for (const k of keys) if (k in body) out[k] = body[k]
  return out
}

/** Map a PostgREST / Postgres error to an HTTP error. */
export function dbError(error: { code?: string; message: string; details?: string | null; hint?: string | null }): ApiError {
  const status: Record<string, number> = {
    'PT409': 409, // version / revision conflict
    'PT425': 425, // allowed, but not yet: `details` is the time to try again
    '40001': 409, // serialization_failure
    '23505': 409, // unique_violation
    '23514': 422, // check_violation
    '23502': 422, // not_null_violation
    '23503': 422, // foreign_key_violation
    '22P02': 422, // invalid_text_representation (bad uuid, etc.)
    '22007': 422, // invalid datetime
    '42501': 403, // insufficient_privilege
    'P0002': 404, // no_data_found
    'PGRST116': 404, // .single() found no row
  }
  return new ApiError(status[error.code ?? ''] ?? 500, error.message, error.details ?? undefined)
}

export async function audit(caller: Pick<Caller, 'actor' | 'initiator' | 'taskRef'>, entity: string, entityId: string, action: string, changes?: unknown, reason?: string) {
  const { error } = await db().from('audit_log').insert({
    actor: caller.actor, initiator: caller.initiator, task_ref: caller.taskRef,
    entity, entity_id: entityId, action, changes: changes ?? null, reason: reason ?? null,
  })
  if (error) console.error('audit_log insert failed', error)
}

/**
 * Daniel works on won deals only: the delivery handoff must exist and the deal must still be won.
 * Does nothing for other callers.
 */
export async function requireDeliveryDeal(caller: Caller, dealId: unknown) {
  if (!isDelivery(caller)) return
  const { data } = typeof dealId === 'string' && dealId
    ? await db().from('deals').select('stage, delivery_handoffs(id)').eq('id', dealId).maybeSingle() : { data: null }
  const handoff = data?.delivery_handoffs as unknown
  if (data?.stage !== 'Won' || !(Array.isArray(handoff) ? handoff.length : handoff)) {
    throw new ApiError(403, 'daniel can only work on won deals with a delivery handoff')
  }
}

type Handler = (req: Request) => Promise<Response>

/**
 * Wrap a route handler: error mapping + optional Idempotency-Key replay for writes.
 * `replay: false` is for operations that deduplicate on their own ids and must run every time:
 * a stored answer would hide an opt-out that arrived since.
 */
export function route(name: string, fn: (req: Request) => Promise<{ status?: number; body: unknown }>, { replay = true } = {}): Handler {
  return async (req: Request) => {
    const idemKey = replay ? req.headers.get('idempotency-key')?.trim() : undefined
    let claimed = false
    try {
      if (idemKey && req.method !== 'GET') {
        const raw = await req.clone().text()
        const hash = createHash('sha256').update(req.method + ' ' + new URL(req.url).pathname + '\n' + raw).digest('hex')
        const { data: prior } = await db().from('idempotency_keys').select('*').eq('key', idemKey).maybeSingle()
        if (prior) {
          if (prior.request_hash !== hash) throw new ApiError(422, 'Idempotency-Key was used with a different request')
          if (prior.status_code) return Response.json(prior.response, { status: prior.status_code, headers: { 'Idempotent-Replay': 'true' } })
          throw new ApiError(409, 'A request with this Idempotency-Key is still in progress')
        }
        const { error: claimErr } = await db().from('idempotency_keys').insert({ key: idemKey, route: name, request_hash: hash })
        if (claimErr) throw new ApiError(409, 'A request with this Idempotency-Key is still in progress')
        claimed = true
      }

      const { status = 200, body } = await fn(req)
      if (idemKey && req.method !== 'GET') {
        await db().from('idempotency_keys').update({ status_code: status, response: body }).eq('key', idemKey)
      }
      return Response.json(body, { status })
    } catch (e) {
      // Release the key so the caller can retry after a failure.
      if (claimed && idemKey) {
        await db().from('idempotency_keys').delete().eq('key', idemKey).is('status_code', null)
      }
      if (e instanceof ApiError) {
        return Response.json({ error: e.message, details: e.details }, { status: e.status })
      }
      console.error(`[api/v1 ${name}]`, e)
      return Response.json({ error: 'Internal error' }, { status: 500 })
    }
  }
}

/** True when `key` is an active human team member with the admin role (can approve). */
export async function isApprover(key: string | null | undefined): Promise<boolean> {
  if (!key) return false
  const { data } = await db().from('team_members').select('kind, can_approve, active').eq('key', key).maybeSingle()
  return !!data && data.kind === 'human' && data.can_approve && data.active
}
