import { createHash } from 'node:crypto'
import { adminUserId } from '@/lib/admin'
import { ApiError, db, route, safeEqual } from '@/lib/api-v1'
import { MAX_BODY_BYTES, validateIntake } from '@/lib/intake'

/** This route has its own token. It opens nothing else, and no other token opens this route. */
function authorize(req: Request) {
  const expected = process.env.CRM_WEBSITE_INTAKE_TOKEN
  const reused = expected && [process.env.CRM_API_TOKEN, process.env.CRM_LARK_GATEWAY_TOKEN].includes(expected)
  if (!expected || reused) throw new ApiError(503, 'Website intake is not configured')
  const header = req.headers.get('authorization') ?? ''
  if (!header.startsWith('Bearer ') || !safeEqual(header.slice(7).trim(), expected)) throw new ApiError(401, 'Invalid token')
}

async function readBody(req: Request): Promise<Record<string, unknown>> {
  const raw = await req.text()
  if (Buffer.byteLength(raw) > MAX_BODY_BYTES) throw new ApiError(413, 'Body is too large')
  try {
    const body = JSON.parse(raw)
    if (body && typeof body === 'object' && !Array.isArray(body)) return body
  } catch { /* below */ }
  throw new ApiError(400, 'Body must be a JSON object')
}

/**
 * Receive one enquiry from the website's server. Stores the enquiry and its lead in one
 * transaction and answers with an opaque receipt. Safe to retry with the same submission_id.
 * Errors name fields, never their contents.
 */
export const POST = route('intake.website', async (req) => {
  authorize(req)
  const checked = validateIntake(await readBody(req))
  if (!checked.ok) throw new ApiError(422, 'Invalid enquiry', checked.errors)
  const { intake } = checked
  if (req.headers.get('idempotency-key')?.trim().toLowerCase() !== `website:${intake.submission_id}`) {
    throw new ApiError(422, 'Invalid enquiry', { 'Idempotency-Key': 'must be website:<submission_id>' })
  }

  const { data, error } = await db().rpc('receive_website_enquiry', { p_user: await adminUserId(), p: intake })
  if (error) {
    if (error.code === '23505') throw new ApiError(409, 'This submission was already received with different content')
    if (error.code === 'PT429') throw new ApiError(429, 'Too many enquiries; try again later')
    // The message can quote the visitor, so only the code and the submission are logged.
    console.error(`[api/v1 intake.website] ${error.code ?? 'unknown'} ${createHash('sha256').update(intake.submission_id).digest('hex').slice(0, 12)}`)
    throw new ApiError(500, 'The enquiry could not be stored')
  }
  const row = (data as { receipt_id: string; created: boolean }[])[0]
  return { status: row.created ? 201 : 200, body: { data: { id: row.receipt_id }, created: row.created } }
}, { replay: false })
