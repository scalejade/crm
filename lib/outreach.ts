// The single review queue and outreach readiness, for the pages and the API. The rules that matter are in the
// database (setup.sql, Part 10). No imports, so tests can load this file.

export interface ReviewItem {
  approval_id: string; draft_id: string; revision: number; requested_at: string; rank: 1 | 2 | 3; hold: string | null
  channel: string; owner: string; about: string | null; step: string | null; thread_id: string | null; thread_version: number | null; thread_status: string | null
  deal_id: string | null; lead_id: string | null; contact_id: string | null; contact_name: string | null; contact_role: string | null; company_name: string | null
  to: string[] | null; from: string | null; reply_to: string | null; route: string | null; country: string | null; time_zone: string | null
  segment: string | null; permitted_route: string | null; signal: string | null; signal_url: string | null
  rationale: { signal: string; signal_url?: string; whats_new?: string; why_now?: string } | null
  stage: string | null; source: { basis: string; url: string | null; verified_at: string } | null
  evidence: { note: string | null; url: string; published_at: string | null; strength: string }[]
  subject: string | null; body: string; attachments: { name?: string; url?: string }[] | null
  commercial_terms: { currency?: string; amount?: string; delivery_date?: string; scope?: string } | null
  last_reviewed: { revision: number; subject: string | null; body: string; comment: string | null } | null
  previous: { direction: string; at: string; subject: string | null; body: string | null }[]
  send_from_at: string | null
  /** The name the recipient sees and the server that sends, on a route that names one. */
  from_name?: string | null; send_via?: string | null; purpose?: string | null; route_version?: number | null
}

/** Which side of the route a requirement is about, to show what is unhealthy. */
export const SIDES: [string, string, readonly string[]][] = [
  ['outbound', 'Sending', ['route', 'setup', 'sender_identity', 'spf', 'dkim', 'dmarc', 'outbound', 'provider_terms', 'auth_received']],
  ['inbound', 'Receiving answers', ['inbox', 'receiving_terms', 'reply_test', 'direct_reply', 'optout_test']],
  ['webhook', 'Delivery reports', ['webhook', 'bounce_test']],
  ['decision', 'Decisions', ['approver', 'cold_switch', 'test_inboxes', 'lark_approval', 'market']],
]
/** Per side: how much is open and the one thing to do next. */
export function sides(requirements: { key: string; problem: string | null; fix: string; owner: string; last?: { checked_at: string } | null }[]) {
  return SIDES.map(([key, label, keys]) => {
    const mine = requirements.filter(r => keys.includes(r.key))
    const open = mine.filter(r => r.problem)
    return { key, label, total: mine.length, open: open.length, next: open[0] ?? null, checked_at: mine.map(r => r.last?.checked_at).filter(Boolean).sort().at(-1) ?? null }
  }).filter(s => s.total)
}

/** The agents under their full names and roles. A signature always says that it is an AI. */
const AGENTS: Record<string, [name: string, role: string]> = {
  nadia: ['Nadia Tan', 'AI Head of Sales'], raka: ['Raka Wijaya', 'AI Business Development Representative'], maya: ['Maya Santoso', 'AI Solutions Consultant'],
  adrian: ['Adrian Lim', 'AI Account Executive'], clara: ['Clara Setiawan', 'AI Sales Operations Manager'], victoria: ['Victoria Chen', 'AI Finance & Operations Manager'],
  daniel: ['Daniel Hartono', 'AI Project Management Officer'],
}
const SIGNED_OFF = 'ScaleJade\n\nscalejade.com\nJakarta · Singapore'

/** What to propose for an agent without an identity. The database starts it switched off. */
export function proposedSender(agent: { owner: string; name: string }, route: { sender_domain: string | null }) {
  const [display_name, role] = AGENTS[agent.owner] ?? [agent.name, 'AI assistant']
  return { owner: agent.owner, address: route.sender_domain ? `${agent.owner}@${route.sender_domain}` : '', display_name, signature: `${display_name}\n${role}\n${SIGNED_OFF}` }
}

/** What an agent may write, in words. The rules themselves are in the database (crm.agent_purposes). */
export const PURPOSES: Record<string, string> = { cold_outreach: 'first contact and its follow-ups', correspondence: 'people we are in touch with', commercial_terms: 'prices and terms', strategic: 'partnerships, executives and escalations' }

/** Why a conversation went to somebody else (crm.transfer_conversation). */
export const HANDOVER_KINDS: Record<string, string> = { routine: 'ordinary work', partnership: 'strategic partnership', executive: 'their executive', high_value: 'high value', escalation: 'escalation', requested: 'asked for' }

export const RANKS: Record<number, string> = { 1: 'Conversation', 2: 'First contact', 3: 'Follow-up' }

/**
 * The order on screen: ready items as the database ranked them, those put aside for now last. `done` holds what
 * was decided in this sitting, so the next email shows at once and a slow reload cannot bring one back.
 */
export function reviewOrder<T extends { approval_id: string; revision: number; hold: string | null }>(items: T[], done: ReadonlySet<string>, later: readonly string[]) {
  const open = items.filter(i => !done.has(`${i.approval_id}:${i.revision}`))
  const ready = open.filter(i => !i.hold)
  return {
    ready: [...ready.filter(i => !later.includes(i.approval_id)), ...later.flatMap(id => ready.filter(i => i.approval_id === id))],
    held: open.filter(i => i.hold),
  }
}

export interface DiffLine { kind: 'same' | 'added' | 'removed'; text: string }
/** Line by line, what changed between two texts. */
export function diffLines(before: string, after: string): DiffLine[] {
  const [a, b] = [before.split('\n'), after.split('\n')]
  const n = Array.from({ length: a.length + 1 }, () => new Array<number>(b.length + 1).fill(0))
  for (let i = a.length - 1; i >= 0; i--) for (let j = b.length - 1; j >= 0; j--) n[i][j] = a[i] === b[j] ? n[i + 1][j + 1] + 1 : Math.max(n[i + 1][j], n[i][j + 1])
  const out: DiffLine[] = []
  let [i, j] = [0, 0]
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] === b[j]) { out.push({ kind: 'same', text: a[i++] }); j++ }
    else if (i < a.length && (j >= b.length || n[i + 1][j] >= n[i][j + 1])) out.push({ kind: 'removed', text: a[i++] })
    else out.push({ kind: 'added', text: b[j++] })
  }
  return out
}

export interface PlanLine { label: string; segment: string; countries: string[]; per_week: number }
/** "Label | segment | ID, SG | 5" per line. Returns a message for the first line that cannot be read. */
export function parsePlan(text: string, segments: readonly string[]): PlanLine[] | string {
  const out: PlanLine[] = []
  for (const line of text.split('\n').map(l => l.trim()).filter(Boolean)) {
    const [label, segment, where, number] = line.split('|').map(x => x.trim())
    const countries = (where ?? '').split(/[\s,]+/).filter(Boolean).map(c => c.toUpperCase())
    if (!label || !segments.includes(segment) || !countries.length || countries.some(c => !/^[A-Z]{2}$/.test(c)) || !/^\d{1,2}$/.test(number ?? '')) {
      return `“${line}” should look like: Indonesian integrators | ${segments[1] ?? segments[0]} | ID | 5`
    }
    out.push({ label, segment, countries, per_week: Number(number) })
  }
  return out
}
export const planText = (plan: PlanLine[]) => plan.map(p => [p.label, p.segment, p.countries.join(', '), p.per_week].join(' | ')).join('\n')

/** Rate with its denominator. Nothing to divide by is unknown, not zero. */
export const rate = (n: number | undefined, of: number | undefined) => (of ? `${n ?? 0} of ${of} (${Math.round(((n ?? 0) / of) * 100)}%)` : 'Unknown: nobody contacted')
