// Vocabulary and small rules of cold email follow-ups, shared by the API and the dashboard. The
// rules that matter are in the database (setup.sql, Part 9). No imports, so tests can load this file.

export const COLD_SEGMENTS = {
  bank_fintech: 'Banks and fintechs',
  integrator_id: 'Indonesian integrators',
  agency_overseas: 'Overseas agencies',
  startup_sme: 'Startups and SMEs',
  public_institution: 'BUMN and public institutions',
} as const

export const COLD_STEPS = {
  first_email: 'First email', day4: 'Day 4: first follow-up', day10: 'Day 10: second follow-up', archive: 'Day 15: archive if silent',
} as const

export const COLD_REASONS: Record<string, string> = {
  location: 'Location unknown', calendar: 'Calendar incomplete', ineligible: 'No longer eligible', manual: 'By hand',
  send_uncertain: 'Send unclear', delivery_uncertain: 'Delivery problem', contacted_elsewhere: 'Contacted elsewhere',
  reply_unclear: 'Reply to read', out_of_office: 'Out of office', absence_unclear: 'Automatic reply, date unclear',
  no_response: 'No response', positive_reply: 'Positive reply', conversation: 'Now a conversation', rejected: 'Declined',
  reconnect_later: 'Later date', opt_out: 'Opted out', hard_bounce: 'Address bounced', complaint: 'Spam complaint',
  provider_refused: 'Provider refused the text', provider_suppressed: 'Provider refuses the address', duplicate: 'Duplicate contact', not_cold: 'Not a cold email', first_email_dropped: 'First email dropped',
}

export const COLD_MAIL_KINDS = ['reply', 'opt_out', 'auto_reply', 'bounce', 'delivery_problem', 'complaint'] as const
export const COLD_ACTIONS = ['confirm', 'decline', 'assess', 'skip', 'postpone', 'pause', 'resume', 'archive', 'stop', 'reconsider'] as const

export interface ColdRationale { signal: string; signal_url?: string; whats_new?: string; why_now?: string }

/** The approver's explanation of a follow-up. Returns a message when it cannot be used. */
export function coldRationale(value: unknown): ColdRationale | null | string {
  if (value === undefined || value === null) return null
  if (typeof value !== 'object' || Array.isArray(value)) return 'rationale must be an object'
  const out: Record<string, string> = {}
  for (const key of ['signal', 'signal_url', 'whats_new', 'why_now']) {
    const v = (value as Record<string, unknown>)[key]
    if (v === undefined || v === null || v === '') continue
    if (typeof v !== 'string' || v.length > 1000) return `rationale.${key} must be text of at most 1000 characters`
    out[key] = v.trim()
  }
  return out.signal ? out as unknown as ColdRationale : 'rationale.signal is required'
}

export type ColdView = 'today' | 'waiting' | 'paused' | 'archived' | 'stopped'
export const COLD_VIEWS: Record<ColdView, string> = {
  today: 'Needs review', waiting: 'Waiting', paused: 'Paused', archived: 'Archived, no response', stopped: 'Ended',
}

export interface ColdRevision {
  revision: number; channel: string; recipients: { address?: string; name?: string; contact_id?: string }[]
  subject: string | null; body: string; cold_rationale?: ColdRationale | null
}
/** What the list rules look at. */
export interface ColdState {
  status: string; due?: boolean; reason_code?: string | null; archived_at?: string | null
  next_step?: string | null; draft?: { status?: string } | null; can_reconsider?: boolean
}
/** One thread as crm.cold_overview() returns it. */
export interface ColdRow extends ColdState {
  id: string; version: number; owner: string; segment: keyof typeof COLD_SEGMENTS; country: string | null; time_zone: string | null
  contact_id: string; contact_name: string | null; contact_email: string | null; company_name: string | null; opportunity: string | null
  lead_id: string | null; deal_id: string | null; signal: string; signal_url: string; permitted_route: string | null
  reason: string | null; skip_reason: string | null; blocked: string | null; next_at: string | null; resume_at: string | null; reconsider_at: string | null
  day0_at: string | null; replied_at: string | null; late_reply_at: string | null; accepted_count: number; day4_outcome: string | null; day10_outcome: string | null
  assessment: { useful: boolean; signal_holds: boolean; reason: string; new_angle?: string; offer?: string } | null
  arm: 'A' | 'B' | null; updated_at: string
  draft?: { id: string; status: string; current_revision: number; cold_step: string; approval_id: string | null; current: ColdRevision } | null
  last_email: { step: keyof typeof COLD_STEPS; subject: string | null; body: string; sent_at: string } | null
}
export interface ColdOverview {
  settings: { enabled: boolean; approver_key: string | null; first_review: number; second_review: number; archive_after: number; reconsider_after: number }
  pilot: { id: string; segment: string; started_at: string } | null
  now: string; volume: { day: number; month: number; year: number }; threads: ColdRow[]
}

/**
 * Which lists a record is in. "Needs review" is what waits for a person: a new designation, a draft
 * to approve and a pause that will not end by itself. Archived records stay under Archived when a
 * late reply arrives.
 */
export function coldViews(t: ColdState): ColdView[] {
  const views: ColdView[] = []
  const automatic = t.reason_code === 'out_of_office'
  if (t.status === 'proposed' || t.draft?.status === 'pending_approval' || (t.status === 'paused' && !automatic) || (t.status === 'active' && t.due)) views.push('today')
  if (t.status === 'active' && !t.due) views.push('waiting')
  if (t.status === 'paused') views.push('paused')
  if (t.archived_at) views.push('archived')
  if (t.status === 'stopped' && !t.archived_at) views.push('stopped')
  return views
}

/** The one next internal action, in words. */
export function coldNext(t: Pick<ColdRow, 'status' | 'due' | 'next_step' | 'reason_code' | 'day0_at' | 'can_reconsider'> & { draft?: { status?: string } | null }): string {
  if (t.status === 'proposed') return t.day0_at ? 'Confirm that this was a cold email, so follow-ups can be planned' : 'Confirm that this is a cold email'
  if (t.status === 'archived') return t.can_reconsider ? 'Optional: look for a new reason to write' : 'Nothing planned'
  if (t.status === 'stopped') return 'Nothing planned'
  if (t.status === 'paused') {
    if (t.reason_code === 'out_of_office') return 'Check again when the recipient is back'
    if (t.reason_code === 'send_uncertain') return 'Find out whether the last email left (Inbox → Emails to check)'
    if (t.reason_code === 'reply_unclear') return 'Read the answer and record what it means'
    if (t.reason_code === 'location') return 'Fill in the country and time zone, then resume'
    if (t.reason_code === 'calendar') return 'Complete the calendar of this country, or stop'
    return 'Resume or stop'
  }
  if (t.draft?.status === 'pending_approval') return 'Decide on the draft'
  if (t.draft?.status === 'approved') return t.due ? 'Approved: goes out in the recipient\'s working hours' : 'Approved'
  if (t.draft) return 'A draft is being prepared'
  if (t.next_step === 'archive') return 'Archive if there is still no answer'
  const what = t.next_step === 'day10' ? 'the second follow-up' : t.next_step === 'day4' ? 'the first follow-up' : 'the first email'
  return t.due ? `Raka prepares ${what}` : `Prepare ${what}`
}

/** "Fri, 8 Jan 2027, 09:00 (Singapore)". Falls back to Jakarta time when the zone is unknown. */
export function localTime(iso: string | null, zone: string | null): string {
  if (!iso) return '—'
  let timeZone = zone || 'Asia/Jakarta'
  try { new Intl.DateTimeFormat('en', { timeZone }) } catch { timeZone = 'Asia/Jakarta' }
  const text = new Date(iso).toLocaleString('en-GB', { timeZone, weekday: 'short', day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit' })
  return `${text} (${timeZone.split('/').pop()!.replace(/_/g, ' ')})`
}

/** "2027-01-01 New Year" per line. Returns a message for the first line that is not a real date. */
export function parseHolidays(text: string): { day: string; name: string }[] | string {
  const out: { day: string; name: string }[] = []
  for (const line of text.split('\n').map(l => l.trim()).filter(Boolean)) {
    const [, day, name] = /^(\d{4}-\d{2}-\d{2})\s*(.*)$/.exec(line) ?? []
    const t = day ? new Date(`${day}T00:00:00Z`) : null
    if (!t || Number.isNaN(t.getTime()) || t.toISOString().slice(0, 10) !== day) return `“${line}” does not start with a date such as 2027-01-01`
    out.push({ day, name: name || 'Holiday' })
  }
  return out
}
