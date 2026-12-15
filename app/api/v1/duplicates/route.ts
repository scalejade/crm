import { authenticate, db, dbError, readJson, requireFields, route, ApiError } from '@/lib/api-v1'

/** Flag two records that may be the same. Never merges; the admin or Clara decides in review. */
export const POST = route('duplicates.flag', async (req) => {
  const caller = await authenticate(req)
  if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
  const body = await readJson(req)
  requireFields(body, 'entity', 'record_a', 'record_b')
  if (!Array.isArray(body.match_reasons ?? [])) throw new ApiError(422, 'match_reasons must be an array')
  const [a, b] = [String(body.record_a), String(body.record_b)].sort()
  const { data, error } = await db().from('duplicate_reviews').upsert({
    entity: body.entity, record_a: a, record_b: b, match_reasons: body.match_reasons ?? [], flagged_by: caller.actor,
  }, { onConflict: 'entity,record_a,record_b', ignoreDuplicates: true }).select().maybeSingle()
  if (error && error.code !== '23505') throw dbError(error)
  return { status: 201, body: { data, created: !!data } }
})
