// Deleting a lead: what goes with it, and when it has to stay. Used by the API, which decides,
// and by the dialog, which shows the same answer first. No imports besides the send window, so tests can load it.
import { AGENT_SEND_WINDOW } from './agent-email.ts'

type Row = Record<string, any> // eslint-disable-line @typescript-eslint/no-explicit-any

export interface LeadFacts {
  lead: Row
  /** Deals that came from this lead, also when the lead no longer points at them. */
  deals: Row[]
  /** Cold outreach for this lead. */
  threads: Row[]
}

const SELECT = `id, title, status, source_name, version, deal_id, lead_evidence(count), activities(count), follow_ups(count), website_enquiries(count),
  sales_drafts(id, status, approvals(status, decided_at), draft_send_attempts(state))`

/** Everything the rules need, or null when there is no such lead. */
export async function leadFacts(client: any, id: string): Promise<LeadFacts | null> { // eslint-disable-line @typescript-eslint/no-explicit-any
  const [lead, deals, threads] = await Promise.all([
    client.from('leads').select(SELECT).eq('id', id).maybeSingle(),
    client.from('deals').select('id').eq('lead_id', id),
    client.from('cold_threads').select('id, status').eq('lead_id', id),
  ])
  const error = lead.error ?? deals.error ?? threads.error
  if (error) throw error
  return lead.data ? { lead: lead.data, deals: deals.data, threads: threads.data } : null
}

const USE_SKIP = 'Use Decision → Skip instead.'
export const HAS_MONEY = `This lead has costs or hours recorded, so it has to stay. ${USE_SKIP}`

/** The database refused because of costs or hours. Postgres 18 has a code of its own for this; older versions use 23503. */
export const refusedForMoney = (e: { code?: string; message: string }) =>
  (e.code === '23503' || e.code === '23001') && /(cost|time)_entries/.test(e.message)

/** Why this lead cannot be deleted now, or null. Costs and hours are refused by the database: see HAS_MONEY. */
export function deleteBlocker({ lead, deals, threads }: LeadFacts, now: number): string | null {
  if (lead.deal_id || deals.length) return 'This lead became a deal, so it has to stay with it.'
  if (threads.some(t => ['proposed', 'active', 'paused'].includes(t.status))) return 'This lead is in cold outreach. Stop that first, in Inbox.'
  // An archived thread is the record of an unanswered cold email and may be reconsidered with its lead.
  if (threads.some(t => t.status !== 'stopped')) return `This lead was sent cold emails, and that record has to stay. ${USE_SKIP}`
  const drafts: Row[] = lead.sales_drafts ?? []
  if (drafts.some(d => (d.draft_send_attempts ?? []).some((a: Row) => a.state === 'reserved' || a.state === 'uncertain'))) {
    return 'An email for this lead is being sent, or nobody knows yet if it went out. Settle it in Inbox first.'
  }
  const justApproved = (a: Row) => a.status === 'approved' && now - Date.parse(a.decided_at) < AGENT_SEND_WINDOW
  if (drafts.some(d => d.status === 'approved' && (d.approvals ?? []).some(justApproved))) {
    return 'A message for this lead was just approved and may be going out now. Try again in 15 minutes.'
  }
  return null
}

const count = (rows: Row[] | undefined) => rows?.[0]?.count ?? 0

/** How many records go with the lead. */
export const erasedWith = ({ lead }: LeadFacts) => ({
  evidence: count(lead.lead_evidence),
  activities: count(lead.activities),
  follow_ups: count(lead.follow_ups),
  drafts: (lead.sales_drafts ?? []).length as number,
  sent: (lead.sales_drafts ?? []).filter((d: Row) => d.status === 'sent').length as number,
})
