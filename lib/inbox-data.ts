'use client'

// Everything waiting for a person, loaded once for the Inbox and the Overview.
import { crmDb, type Row } from '@/lib/crm-db'
import { isClosed, type Decision } from '@/lib/commercial'
import { sendState } from '@/lib/agent-email'
import { coldNext, coldViews, type ColdOverview } from '@/lib/cold-outreach'

const DAY = 86400_000

export interface InboxData {
  approvals: Row[]
  propApprovals: Row[]
  /** Approved and not sent. `send` says whether the agents or a person sends it. */
  ready: Row[]
  /** Keys of the AI colleagues: their emails go out by themselves once approved. */
  agents: string[]
  /** Automated emails whose outcome a person has to look up. */
  sendChecks: Row[]
  readyProps: Row[]
  overdue: Row[]
  paused: Row[]
  upcoming: Row[]
  deadlines: Row[]
  unanswered: Row[]
  enquiries: Row[]
  dupes: Row[]
  dupeRecords: Record<string, Row>
  needsNextStep: Row[]
  /** Cold email threads with their settings. Null on a database without them. */
  cold: ColdOverview | null
}

/** A deal, contact or lead: whichever the message or task belongs to. */
const subjectOf = (r: Row) => (r.deal_id ? `d:${r.deal_id}` : r.contact_id ? `c:${r.contact_id}` : `l:${r.lead_id}`)

export async function loadInbox(): Promise<InboxData> {
  const now = new Date()
  const in7 = new Date(now.getTime() + 7 * DAY).toISOString()
  const since = new Date(now.getTime() - 30 * DAY).toISOString()
  const c = crmDb()
  const results = await Promise.all([
    c.from('approvals').select('*, sales_drafts(*, deals(id, title), sales_draft_revisions(*))').eq('status', 'pending').not('draft_id', 'is', null).order('requested_at'),
    c.from('sales_drafts').select('*, deals(id, title), sales_draft_revisions(*), draft_send_attempts(state, revision, detail), approvals(status, revision, decided_at)').eq('status', 'approved'),
    c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'open').lt('due_at', now.toISOString()).order('due_at'),
    c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'paused').order('updated_at', { ascending: false }).limit(50),
    c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'open').gte('due_at', now.toISOString()).lte('due_at', in7).order('due_at'),
    c.from('leads').select('id, title, owner, status, deadline_at, deal_id, companies(name)').in('status', ['new', 'qualifying', 'qualified', 'converted']).gte('deadline_at', now.toISOString()).lte('deadline_at', in7).order('deadline_at'),
    c.from('activities').select('*, deals(id, title, owner, stage), contacts(id, full_name)').eq('direction', 'inbound').gte('occurred_at', since).order('occurred_at', { ascending: false }).limit(200),
    c.from('activities').select('deal_id, contact_id, lead_id, occurred_at').eq('direction', 'outbound').gte('occurred_at', since).order('occurred_at', { ascending: false }).limit(1000),
    c.from('duplicate_reviews').select('*').eq('status', 'open').limit(50),
    c.from('deals').select('id, title, stage, owner, next_action, next_review_at, waiting_reason').not('stage', 'in', '(Won,Lost)').eq('forecast_status', 'active'),
    c.from('approvals').select('*, proposals(*, deals(id, title))').eq('status', 'pending').not('proposal_id', 'is', null).order('requested_at'),
    c.from('proposals').select('*, deals(id, title)').eq('status', 'approved'),
    c.from('leads').select('id, title, owner, source_name, captured_at, contact_id, companies(name)').eq('status', 'new').eq('source_type', 'inbound').gte('captured_at', since).order('captured_at'),
    c.from('draft_send_attempts').select('*, sales_drafts(id, purpose, deal_id, lead_id, deals(id, title), sales_draft_revisions(revision, subject))').in('state', ['reserved', 'uncertain']).order('reserved_at'),
    c.from('team_members').select('key').eq('kind', 'agent'),
  ])
  const cold = await c.rpc('cold_overview').then((r: Row) => (r.error ? null : r.data as ColdOverview))
  const failed = results.find(r => r.error)
  if (failed) throw new Error(failed.error.message)
  const [approvals, ready, overdue, paused, upcoming, deadlines, inbound, outbound, dupes, openDeals, propApprovals, readyProps, enquiries, openSends, members]: Row[][] =
    results.map(r => r.data ?? [])

  // Unanswered: latest inbound per deal, contact or lead with nothing sent to them after it.
  const lastOut = new Map<string, number>()
  for (const o of outbound) {
    const t = Date.parse(o.occurred_at)
    for (const k of [o.deal_id && `d:${o.deal_id}`, o.contact_id && `c:${o.contact_id}`, o.lead_id && `l:${o.lead_id}`]) {
      if (k) lastOut.set(k, Math.max(lastOut.get(k) ?? 0, t))
    }
  }
  const seen = new Set<string>()
  const unanswered = inbound.filter(a => {
    const key = subjectOf(a)
    if (seen.has(key)) return false
    seen.add(key)
    if (a.buyer_signal === 'opt_out' || a.buyer_signal === 'rejection' || (a.deals && isClosed(a.deals as { stage: string }))) return false
    return (lastOut.get(key) ?? 0) < Date.parse(a.occurred_at)
  })

  // A converted lead keeps its deadline until the proposal is in.
  const beforeProposal = new Set(openDeals.filter(d => !['Proposal sent', 'Negotiation'].includes(d.stage)).map(d => d.id))

  const idsFor = (entity: string) => dupes.filter(r => r.entity === entity).flatMap(r => [r.record_a, r.record_b])
  const names = await Promise.all([
    idsFor('contact').length ? c.from('contacts').select('id, full_name, email').in('id', idsFor('contact')) : { data: [] },
    idsFor('company').length ? c.from('companies').select('id, name').in('id', idsFor('company')) : { data: [] },
    idsFor('lead').length ? c.from('leads').select('id, title').in('id', idsFor('lead')) : { data: [] },
  ])

  const agents = members.map(m => m.key as string)
  const sending = new Set(openSends.map(a => a.draft_id))
  // The next step of a cold email thread is shown and changed there.
  const ordinary = (rows: Row[]) => rows.filter(r => !r.cold_thread_id)

  return {
    approvals, propApprovals, readyProps, cold, agents,
    // While an automated send is open, "I sent it" would invite a second copy.
    ready: ordinary(ready).filter(d => !sending.has(d.id)).map(d => ({ ...d, send: sendState(d, agents, now.getTime()) })),
    // A reservation normally closes within seconds. An old one means the sender stopped halfway.
    sendChecks: openSends.filter(a => a.state === 'uncertain' || Date.parse(a.checked_at) < now.getTime() - 15 * 60_000),
    overdue: ordinary(overdue), paused: ordinary(paused), upcoming: ordinary(upcoming), unanswered, dupes,
    deadlines: deadlines.filter(l => l.status !== 'converted' || beforeProposal.has(l.deal_id)),
    enquiries: enquiries.filter(l => !lastOut.has(`l:${l.id}`) && !seen.has(`l:${l.id}`) && !(l.contact_id && lastOut.has(`c:${l.contact_id}`))),
    dupeRecords: Object.fromEntries(names.flatMap(n => (n.data ?? []) as Row[]).map(r => [r.id, r])),
    // Deals without a next action, or whose review date has passed.
    needsNextStep: openDeals.filter(d => (!d.next_action && !d.waiting_reason) || (d.next_review_at && Date.parse(d.next_review_at) < now.getTime())),
  }
}

/** The part of the inbox that needs a decision today, for rankDecisions(). */
export function decisionsFrom(d: InboxData): Decision[] {
  const deal = (id: string) => `/dashboard/deals?id=${id}`
  const lead = (id: string) => `/dashboard/leads?id=${id}`
  const link = (r: Row) => (r.deal_id ? deal(r.deal_id) : r.lead_id ? lead(r.lead_id) : r.contact_id ? `/dashboard/contacts/profile?id=${r.contact_id}` : '/dashboard/inbox')
  const named = (r: Row) => r.contacts?.full_name ?? r.deals?.title ?? 'Buyer'
  return [
    ...d.unanswered.map((a): Decision => ({
      kind: 'reply', id: a.id, subject: subjectOf(a), buyer: named(a), due: a.occurred_at, owner: a.deals?.owner ?? null, href: link(a),
      reason: a.buyer_signal === 'ambiguous' ? 'Replied, and the message needs interpreting' : 'Replied and has had no answer',
      action: a.subject ? `Answer “${a.subject}”` : 'Read the message and answer it',
    })),
    ...d.enquiries.map((l): Decision => ({
      kind: 'reply', id: l.id, subject: `l:${l.id}`, buyer: l.companies?.name ?? l.title, due: l.captured_at, owner: l.owner, href: lead(l.id),
      reason: `New enquiry through ${l.source_name}`, action: 'Qualify the enquiry and answer it',
    })),
    ...d.deadlines.map((l): Decision => ({
      kind: 'deadline', id: l.id, subject: l.deal_id ? `d:${l.deal_id}` : `l:${l.id}`, buyer: l.companies?.name ?? l.title, due: l.deadline_at, owner: l.owner,
      href: l.deal_id ? deal(l.deal_id) : lead(l.id), reason: 'Submission deadline within seven days', action: `Submit or drop “${l.title}”`,
    })),
    ...d.overdue.map((f): Decision => ({
      kind: 'overdue', id: f.id, subject: subjectOf(f), buyer: named(f), due: f.due_at, owner: f.owner, href: link(f),
      reason: 'Follow-up is overdue', action: f.action,
    })),
    ...d.approvals.map((a): Decision => ({
      kind: 'approval', id: a.id, subject: a.sales_drafts?.deal_id ? `d:${a.sales_drafts.deal_id}` : `a:${a.id}`, buyer: a.sales_drafts?.deals?.title ?? 'Buyer',
      due: a.requested_at, owner: 'admin', href: '/dashboard/inbox#decisions',
      reason: `Draft revision ${a.revision} is waiting for approval`, action: `Decide on “${a.sales_drafts?.purpose ?? 'draft'}”`,
    })),
    ...(d.cold?.threads ?? []).filter(t => coldViews(t).includes('today') && t.draft?.status !== 'pending_approval').map((t): Decision => ({
      kind: 'approval', id: t.id, subject: `c:${t.contact_id}`, buyer: t.contact_name ?? t.company_name ?? 'Buyer',
      due: t.next_at ?? t.updated_at, owner: 'admin', href: '/dashboard/inbox?view=cold',
      reason: 'Cold email needs a decision', action: coldNext(t),
    })),
    ...d.propApprovals.map((a): Decision => ({
      kind: 'approval', id: a.id, subject: a.proposals?.deal_id ? `d:${a.proposals.deal_id}` : `a:${a.id}`, buyer: a.proposals?.deals?.title ?? 'Buyer',
      due: a.requested_at, owner: 'admin', href: '/dashboard/inbox#decisions',
      reason: `Proposal revision ${a.revision} is waiting for approval`, action: 'Decide on the proposal',
    })),
  ]
}
