import { authenticate, db, dbError, readJson, requireKinds, route, ApiError } from '@/lib/api-v1'

/** Settings, calendars and the open pilot. */
export const GET = route('cold_outreach.settings', async (req) => {
  requireKinds(await authenticate(req), 'human')
  const [settings, calendars, holidays, pilot] = await Promise.all([
    db().from('cold_settings').select('*').single(),
    db().from('cold_calendars').select('*').order('country'),
    db().from('cold_holidays').select('*').order('day'),
    db().from('cold_pilots').select('*').is('ended_at', null).maybeSingle(),
  ])
  for (const r of [settings, calendars, holidays, pilot]) if (r.error) throw dbError(r.error)
  return { body: { data: { settings: settings.data, calendars: calendars.data, holidays: holidays.data, pilot: pilot.data } } }
})

/** Change one thing: `settings` (the switch included), `calendar` of one country, or `pilot` {segment | null}. */
export const PATCH = route('cold_outreach.configure', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'human')
  if (!caller.canApprove) throw new ApiError(403, 'Only an admin changes cold outreach settings')
  const body = await readJson(req)
  const part = (key: string) => (body[key] && typeof body[key] === 'object' && !Array.isArray(body[key]) ? body[key] as Record<string, unknown> : null)
  const [settings, calendar, pilot] = ['settings', 'calendar', 'pilot'].map(part)
  if ([settings, calendar, pilot].filter(Boolean).length !== 1) throw new ApiError(422, 'Send exactly one of settings, calendar or pilot')
  const { data, error } = settings ? await db().rpc('save_cold_settings', { p: settings, p_actor: caller.actor })
    : calendar ? await db().rpc('save_cold_calendar', { p: calendar, p_actor: caller.actor })
    : await db().rpc('set_cold_pilot', { p_segment: pilot!.segment ?? null, p_actor: caller.actor })
  if (error) throw dbError(error)
  return { body: { data } }
})
