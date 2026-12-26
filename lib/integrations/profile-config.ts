import { ApiError } from '@/lib/api-v1'
import { serviceKeys } from '@/lib/commercial'

const LISTS = ['markets', 'industries', 'decision_makers', 'services'] as const
const INTS = ['company_size_min', 'company_size_max', 'discovery_goal', 'qualification_goal'] as const

export function profilePatch(body: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {}
  if ('name' in body) out.name = String(body.name).slice(0, 120)
  if ('notes' in body) out.notes = body.notes == null ? null : String(body.notes).slice(0, 2000)
  for (const k of LISTS) {
    if (!(k in body)) continue
    if (!Array.isArray(body[k])) throw new ApiError(422, `${k} must be a list`)
    out[k] = (body[k] as unknown[]).map(v => String(v).trim()).filter(Boolean).slice(0, 50)
  }
  // Known labels are stored as keys. Other text is kept as written and shown for review.
  if (out.services) {
    const { keys, review } = serviceKeys(out.services as string[])
    out.services = [...keys, ...review]
  }
  for (const k of INTS) {
    if (!(k in body)) continue
    if (body[k] === null || body[k] === '') { out[k] = null; continue }
    const n = Number(body[k])
    if (!Number.isInteger(n) || n < 0) throw new ApiError(422, `${k} must be a whole number`)
    out[k] = n
  }
  if ('schedule_days' in body) {
    const d = body.schedule_days
    if (!Array.isArray(d) || d.some(x => !Number.isInteger(x) || (x as number) < 1 || (x as number) > 7)) {
      throw new ApiError(422, 'schedule_days must be ISO weekdays 1 (Mon) … 7 (Sun)')
    }
    out.schedule_days = d
  }
  if ('schedule_time' in body) {
    if (!/^([01]\d|2[0-3]):[0-5]\d$/.test(String(body.schedule_time))) throw new ApiError(422, 'schedule_time must be HH:MM')
    out.schedule_time = body.schedule_time
  }
  if ('time_zone' in body) {
    try { new Intl.DateTimeFormat('en', { timeZone: String(body.time_zone) }) } catch { throw new ApiError(422, 'unknown time zone') }
    out.time_zone = body.time_zone
  }
  if ('status' in body) {
    if (!['active', 'paused'].includes(String(body.status))) throw new ApiError(422, 'status must be active or paused')
    out.status = body.status
  }
  for (const k of ['owner_key', 'accountable_key'] as const) if (k in body) out[k] = String(body[k])
  return out
}
