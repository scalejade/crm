// Which approved emails the agents send by themselves, and which wait for a person.
type Row = Record<string, any> // eslint-disable-line @typescript-eslint/no-explicit-any

/** How long an approved email is left to the agents before a person may take it over. Covers their retries. */
export const AGENT_SEND_WINDOW = 15 * 60_000

/** The agents only send an email revision one of them wrote, to an address. Anything a person wrote is sent by hand. */
export const agentsSend = (rev: Row | null | undefined, agents: string[]): boolean =>
  rev?.channel === 'email' && agents.includes(rev.created_by) && (rev.recipients ?? []).some((r: Row) => !!r.address)

/**
 * An approved draft: 'sending' while it is up to the agents, 'late' when they should have sent it by now
 * (their email may be off, paused or refused), 'manual' when a person sends it.
 */
export function sendState(draft: Row, agents: string[], now: number): 'sending' | 'late' | 'manual' {
  const rev = draft.sales_draft_revisions?.find((r: Row) => r.revision === draft.current_revision)
  if (!agentsSend(rev, agents)) return 'manual'
  const approved = (draft.approvals ?? []).filter((a: Row) => a.status === 'approved' && a.revision === draft.current_revision).map((a: Row) => Date.parse(a.decided_at))
  return now - Math.max(...approved) < AGENT_SEND_WINDOW ? 'sending' : 'late'
}
