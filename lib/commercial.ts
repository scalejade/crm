// Commercial vocabulary and rules shared by every screen. Keys are stable and stored in the
// database (supabase/setup.sql, Part 7); labels can change freely. No imports, so tests can
// load this file directly.

export const BUYER_TYPES = {
  institution: 'Institution buying directly',
  agency_integrator: 'Agency or integrator',
  direct_business: 'Other business or founder',
} as const

export const SERVICES = {
  enterprise_systems: 'Enterprise Systems',
  applied_ai: 'Applied AI & Automation',
  data_integration: 'Data & Systems Integration',
  engineering_partnerships: 'Engineering Partnerships',
} as const

/** The agent service's older names for the same offers. */
const LEGACY_SERVICES: Record<string, string> = { software_engineering: 'enterprise_systems', ai: 'applied_ai', data_analytics: 'data_integration' }

/**
 * Service keys from a stored or typed list. Exact labels and the older names become keys;
 * anything else is returned separately for a person to review, never guessed.
 */
export function serviceKeys(list: readonly string[] | null | undefined): { keys: string[]; review: string[] } {
  const byLabel = new Map(Object.entries(SERVICES).map(([key, label]) => [label.toLowerCase(), key]))
  const keys: string[] = []
  const review: string[] = []
  for (const raw of list ?? []) {
    const text = raw.trim()
    const key = Object.hasOwn(SERVICES, text) ? text
      : Object.hasOwn(LEGACY_SERVICES, text) ? LEGACY_SERVICES[text] : byLabel.get(text.toLowerCase())
    if (!key) { if (text) review.push(text) } else if (!keys.includes(key)) keys.push(key)
  }
  return { keys, review }
}

export const ENGAGEMENTS = {
  paid_assessment: 'Paid assessment',
  proof_of_concept: 'Proof of concept',
  fixed_scope: 'Fixed-scope project',
  subcontracted: 'Subcontracted delivery',
  maintenance: 'Maintenance',
  monthly: 'Monthly engineering engagement',
} as const

export const ACQUISITION_CHANNELS = {
  referral: 'Referral', website: 'Website', linkedin: 'LinkedIn', marketplace: 'Marketplace', procurement: 'Procurement',
  event: 'Event', community: 'Community', outbound: 'Outbound', other: 'Other',
} as const

export const INTERACTION_CHANNELS = {
  email: 'Email', whatsapp: 'WhatsApp', linkedin: 'LinkedIn', marketplace: 'Marketplace', phone: 'Phone', meeting: 'Meeting', other: 'Other',
} as const

export const VALUE_STATUSES = {
  unknown: 'Unpriced', internal_estimate: 'Internal estimate', quoted: 'Quoted fee', agreed: 'Agreed fee',
} as const

export const LOSS_CATEGORIES = {
  no_response: 'No response', budget_unavailable: 'Budget unavailable', price: 'Price', no_current_need: 'No current need',
  incumbent: 'Incumbent kept', competitor: 'Competitor chosen', procurement_ineligible: 'Not eligible to bid',
  offshore_restriction: 'Offshore work not allowed', capacity: 'We lacked capacity', payment_risk: 'Payment risk',
  postponed: 'Postponed', other: 'Other',
} as const

export const PARTNER_STATUSES = {
  identified: 'Identified', introduced: 'Introduced', capabilities_discussed: 'Capabilities discussed',
  partnership_established: 'Partnership established', first_paid_engagement: 'First paid engagement', repeat_partner: 'Repeat partner',
} as const

/** Countries offered first in pickers. Any ISO 3166-1 alpha-2 code is accepted. */
export const COMMON_COUNTRIES = ['ID', 'SG', 'MY', 'AU', 'US', 'GB', 'NZ', 'JP', 'HK', 'PH', 'TH', 'VN', 'IN', 'AE', 'NL', 'DE', 'CA']
export const COUNTRIES = ('AD AE AF AG AI AL AM AO AR AS AT AU AW AX AZ BA BB BD BE BF BG BH BI BJ BL BM BN BO BQ BR BS BT BW BY BZ ' +
  'CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CW CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM FO FR GA GB GD ' +
  'GE GF GG GH GI GL GM GN GP GQ GR GT GU GW GY HK HN HR HT HU ID IE IL IM IN IO IQ IR IS IT JE JM JO JP KE KG KH KI KM KN KP ' +
  'KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD ME MF MG MH MK ML MM MN MO MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE ' +
  'NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SK SL SM ' +
  'SN SO SR SS ST SV SX SY SZ TC TD TG TH TJ TK TL TM TN TO TR TT TV TW TZ UA UG US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW').split(' ')
export const OWNERS = ['admin', 'nadia', 'raka', 'maya', 'adrian', 'clara']
export const CURRENCIES = ['IDR', 'SGD', 'USD', 'MYR', 'AUD', 'EUR', 'GBP', 'JPY']

export function countryName(code: string | null | undefined): string {
  if (!code) return 'Unknown country'
  try { return new Intl.DisplayNames(['en'], { type: 'region' }).of(code) ?? code } catch { return code }
}

export const labelOf = (labels: Record<string, string>, key: string | null | undefined, fallback = 'Unknown') =>
  key ? labels[key] ?? key : fallback

export interface BriefField { key: string; label: string; hint?: string }

/** Asked for every opportunity. */
export const CORE_BRIEF: BriefField[] = [
  { key: 'buyer_problem', label: 'Buyer problem' },
  { key: 'proposed_deliverable', label: 'Proposed deliverable' },
  { key: 'acceptance_criteria', label: 'Acceptance criteria', hint: 'For a small task: sample input and expected output' },
  { key: 'buying_route', label: 'Route to the buyer', hint: 'How we may legitimately approach or submit' },
  { key: 'open_questions', label: 'Open questions', hint: 'An unknown budget belongs here' },
]

/** Classification fields accepted wherever a lead or deal is written through the API. */
export const CLASSIFICATION_FIELDS = [
  'buyer_type', 'market_country', 'market_time_zone', 'service', 'secondary_capabilities', 'engagement_type',
  'acquisition_channel', 'commercial_brief',
] as const

export const FUNNEL_GROUPS = {
  acquisition_channel: 'Acquisition source', buyer_type: 'Buyer type', market_country: 'Market', service: 'Service',
  owner: 'Owner', profile: 'Prospecting profile',
} as const

export type SegmentKey = 'domestic' | 'partnerships' | 'international'

export interface Classified { buyer_type?: string | null; market_country?: string | null }

/** The three saved views. One opportunity can be in two of them, so never add their totals together. */
export const SEGMENTS: Record<SegmentKey, { label: string; description: string; includes: (d: Classified) => boolean; prompts: BriefField[] }> = {
  domestic: {
    label: 'Domestic Enterprise',
    description: 'Indonesian institutions buying directly',
    includes: d => d.buyer_type === 'institution' && d.market_country === 'ID',
    prompts: [
      { key: 'sponsor', label: 'Who sponsors the work?' },
      { key: 'budget_owner', label: 'Budget owner' },
      { key: 'funding_status', label: 'Funding status' },
      { key: 'procurement_path', label: 'Procurement path' },
      { key: 'eligibility', label: 'Eligibility' },
      { key: 'existing_relationship', label: 'Existing relationship' },
      { key: 'decision_deadline', label: 'Decision deadline' },
    ],
  },
  partnerships: {
    label: 'Technology Partnerships',
    description: 'Agencies and integrators in any country',
    includes: d => d.buyer_type === 'agency_integrator',
    prompts: [
      { key: 'contracting_partner', label: 'Contracting partner' },
      { key: 'end_customer', label: 'End customer', hint: 'Only what the partner allows us to record' },
      { key: 'work_package', label: 'Work package' },
      { key: 'subcontracting_permission', label: 'Permission to subcontract' },
      { key: 'payment_terms', label: 'Payment terms' },
      { key: 'repeat_potential', label: 'Repeat potential' },
    ],
  },
  international: {
    label: 'International Projects',
    description: 'Buyers in a known country outside Indonesia',
    includes: d => !!d.market_country && d.market_country !== 'ID',
    prompts: [
      { key: 'remote_eligibility', label: 'Remote work allowed?' },
      { key: 'submission_rules', label: 'Submission rules' },
      { key: 'payment_method', label: 'Payment method' },
      { key: 'fees', label: 'Platform or transfer fees' },
      { key: 'expected_hours', label: 'Expected hours' },
      { key: 'follow_on_potential', label: 'Follow-on potential' },
    ],
  },
}
export const SEGMENT_KEYS = Object.keys(SEGMENTS) as SegmentKey[]

export interface PipelineDeal extends Classified {
  id: string
  stage: string
  forecast_status?: string | null
  value_status?: string | null
  value?: number | string | null
  currency?: string | null
  next_action?: string | null
  next_review_at?: string | null
  owner?: string | null
  waiting_reason?: string | null
  stage_changed_at?: string | null
}

export const isClosed = (d: { stage: string }) => d.stage === 'Won' || d.stage === 'Lost'
/** Open and in the forecast: not closed, on monitor, disqualified or do-not-contact. */
export const isActive = (d: PipelineDeal) => !isClosed(d) && (d.forecast_status ?? 'active') === 'active'
export const isPriced = (d: { value_status?: string | null; value?: number | string | null; currency?: string | null }) =>
  !!d.value_status && d.value_status !== 'unknown' && d.value != null && !!d.currency

/** Active deals nobody can act on: no owner, no next action or no review date. */
export function missingSteps(d: PipelineDeal): string[] {
  if (!isActive(d)) return []
  return [!d.owner && 'owner', !d.next_action && 'next action', !d.next_review_at && 'review date'].filter(Boolean) as string[]
}

export const STALLED_DAYS = 14
/** Review date has passed, or there is none and the stage has not changed for 14 days. */
export function isStalled(d: PipelineDeal, now: number): boolean {
  if (!isActive(d)) return false
  if (d.next_review_at) return Date.parse(d.next_review_at) < now
  return !!d.stage_changed_at && now - Date.parse(d.stage_changed_at) > STALLED_DAYS * 86400_000
}

/** Sum per currency. Unpriced deals are counted, never added. Currencies are never mixed. */
export function summarize(deals: PipelineDeal[]) {
  const totals = new Map<string, number>()
  let unpriced = 0
  for (const d of new Map(deals.map(x => [x.id, x])).values()) {
    if (!isPriced(d)) { unpriced++; continue }
    totals.set(d.currency!, addMoney(totals.get(d.currency!) ?? 0, Number(d.value)))
  }
  return { count: new Set(deals.map(d => d.id)).size, unpriced, totals: [...totals.entries()].sort(([a], [b]) => a.localeCompare(b)) }
}

/** Add two amounts in whole cents, so repeated sums do not drift. */
export const addMoney = (a: number, b: number) => (Math.round(a * 100) + Math.round(b * 100)) / 100

export function formatMoney(amount: number | string | null | undefined, currency: string | null | undefined): string {
  if (amount == null || !currency) return '—'
  const n = Number(amount)
  const fraction = Number.isInteger(n) ? 0 : 2
  try {
    return n.toLocaleString('en-US', { style: 'currency', currency, currencyDisplay: 'code', minimumFractionDigits: fraction, maximumFractionDigits: 2 }).replace(/\u00a0/g, ' ')
  } catch {
    return `${currency} ${n.toLocaleString('en-US')}`
  }
}
export const dealValue = (d: { value_status?: string | null; value?: number | string | null; currency?: string | null }) =>
  isPriced(d) ? formatMoney(d.value, d.currency) : 'Unpriced'

// ── Today's decisions ────────────────────────────────────────────────────────

export type DecisionKind = 'reply' | 'deadline' | 'overdue' | 'approval'
export interface Decision {
  kind: DecisionKind
  id: string
  /** Same opportunity, same subject: only its most urgent decision is listed. */
  subject: string
  buyer: string
  reason: string
  /** When it was or is due. For a reply: when the buyer wrote. */
  due: string | null
  owner: string | null
  action: string
  href: string
}
const TIER: Record<DecisionKind, number> = { reply: 0, deadline: 0, overdue: 1, approval: 2 }

/** Replies and deadlines first, then overdue commitments, then approvals. Oldest due date first. */
export function rankDecisions(items: Decision[]): Decision[] {
  const time = (d: Decision) => (d.due ? Date.parse(d.due) : Infinity)
  const byTime = (a: Decision, b: Decision) => (time(a) === time(b) ? 0 : time(a) < time(b) ? -1 : 1)
  const sorted = [...items].sort((a, b) => TIER[a.kind] - TIER[b.kind] || byTime(a, b) || a.id.localeCompare(b.id))
  const seen = new Set<string>()
  return sorted.filter(d => !seen.has(d.subject) && seen.add(d.subject))
}

// ── Dates ────────────────────────────────────────────────────────────────────
// Reports use calendar days in Asia/Jakarta (UTC+7, no daylight saving).

export const REPORT_TZ = 'Asia/Jakarta'
export const jakartaDate = (at: Date | number = Date.now()) => new Intl.DateTimeFormat('en-CA', { timeZone: REPORT_TZ }).format(at)
export const jakartaYear = (at?: Date | number) => Number(jakartaDate(at).slice(0, 4))
/** The UTC instant at which a Jakarta calendar day starts. */
export const jakartaDayStart = (date: string) => new Date(`${date}T00:00:00+07:00`).toISOString()

/** "3 of 8 (38%)", or "—" when nothing is in the denominator. */
export function rate(numerator: number, denominator: number): string {
  return denominator > 0 ? `${Math.round((numerator / denominator) * 100)}%` : '—'
}
