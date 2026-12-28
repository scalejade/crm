'use client'

import { Suspense, useEffect, useState } from 'react'
import Link from 'next/link'
import { useSearchParams } from 'next/navigation'
import { useLoad, type Row } from '@/lib/crm-db'
import { loadInbox } from '@/lib/inbox-data'
import { agentsSend } from '@/lib/agent-email'
import { INTERACTION_CHANNELS } from '@/lib/commercial'
import { COLD_STEPS, coldViews, type ColdRow } from '@/lib/cold-outreach'
import { useIsAdmin, useMemberKey } from '@/lib/role-context'
import { FormDialog, Spinner, type FormSpec } from '@/components/crm/ui'
import { ColdList, ColdPage, Rationale, designationForm } from '@/components/crm/cold-outreach'
import { DecisionButtons } from '@/components/crm/decision-buttons'
import { ReviewQueue } from '@/components/crm/review-queue'
import { callV1 } from '@/lib/v1-client'
import { Button } from '@/components/ui/button'
import { Tabs, TabsList, TabsTrigger, TabsContent } from '@/components/ui/tabs'
import { toast } from 'sonner'
import { cn } from '@/lib/utils'
import {
  Loader2, CheckCircle2, MessageSquareWarning, Send, AlarmClock,
  MailQuestion, MessageCircle, PauseCircle, CalendarClock, Copy, RefreshCw,
} from 'lucide-react'

const TZ = 'Asia/Jakarta'
function when(iso: string | null | undefined) {
  if (!iso) return '—'
  return new Date(iso).toLocaleString('en-GB', { timeZone: TZ, dateStyle: 'medium', timeStyle: 'short' })
}

function recordLink(r: Row) {
  if (r.deal_id) return { href: `/dashboard/deals?id=${r.deal_id}`, label: r.deals?.title ?? 'Open deal' }
  if (r.lead_id) return { href: `/dashboard/leads?id=${r.lead_id}`, label: 'Open lead' }
  if (r.contact_id) return { href: `/dashboard/contacts/profile?id=${r.contact_id}`, label: r.contacts?.full_name ?? 'Open contact' }
  return null
}

interface Section {
  /** Also the link to it: /dashboard/inbox#overdue */
  id: string
  /** Short name on the tab. The full title is on the section itself. */
  tab: string
  title: string
  icon: React.ElementType
  count: number
  tone: string
  action?: React.ReactNode
  body: React.ReactNode
}

/** One tab per section. Opens the linked one, otherwise the first with something in it. */
function SectionTabs({ sections }: { sections: Section[] }) {
  const [picked, setPicked] = useState(() => {
    const linked = location.hash.slice(1)
    return sections.some(s => s.id === linked) ? linked : sections.find(s => s.count > 0)?.id ?? sections[0].id
  })
  // "Emails to check" disappears with its last item.
  const open = sections.some(s => s.id === picked) ? picked : sections[0].id
  const pick = (id: string) => {
    setPicked(id)
    history.replaceState(null, '', `#${id}`) // a reload or the back button returns to this tab
  }
  return (
    <Tabs value={open} onValueChange={pick}>
      <TabsList className="flex flex-wrap h-auto">
        {sections.map(s => (
          <TabsTrigger key={s.id} value={s.id} className={cn('gap-1.5 px-2.5 text-xs', s.count > 0 && 'text-zinc-100')}>
            <s.icon className={cn('w-3.5 h-3.5', s.count > 0 ? s.tone : 'text-zinc-600')} />
            {s.tab}
            {s.count > 0 && <span className="rounded-full bg-indigo-600 px-1.5 text-[11px] leading-4 text-white">{s.count}</span>}
          </TabsTrigger>
        ))}
      </TabsList>
      {sections.map(s => (
        // Kept mounted, so a half-written comment survives a look at another tab.
        <TabsContent key={s.id} value={s.id} forceMount className="data-[state=inactive]:hidden bg-zinc-900 border border-zinc-800 rounded-xl">
          <header className="flex items-center gap-2 px-4 py-3 border-b border-zinc-800">
            <h2 className="text-sm font-semibold text-zinc-100">{s.title}</h2>
            <span className="ml-auto">{s.action}</span>
          </header>
          <div className="divide-y divide-zinc-800">
            {s.count === 0 ? <p className="px-4 py-8 text-center text-xs text-zinc-500">Nothing here.</p> : s.body}
          </div>
        </TabsContent>
      ))}
    </Tabs>
  )
}

function Item({ title, meta, why, link, children }: {
  title: string; meta?: string; why?: string; link?: { href: string; label: string } | null; children?: React.ReactNode
}) {
  return (
    <div className="px-4 py-3 space-y-1.5">
      <div className="flex items-start gap-2">
        <p className="text-sm text-zinc-100 flex-1">{title}</p>
        {link && <Link href={link.href} className="text-xs text-indigo-400 hover:underline shrink-0">{link.label} →</Link>}
      </div>
      {meta && <p className="text-xs text-zinc-500">{meta}</p>}
      {why && <p className="text-xs text-amber-300/80">{why}</p>}
      {children}
    </div>
  )
}

const recipientsText = (r?: Row) => (r?.recipients ?? []).map((x: Row) => x.address ?? x.name ?? x.contact_id).join(', ')
const termsText = (t?: Row | null) => t ? [t.currency && `${t.currency} ${t.amount ?? '—'}`, t.delivery_date && `delivery ${t.delivery_date}`, t.scope].filter(Boolean).join(' · ') : '—'

/** "Show changes": what differs from the previous revision. */
function RevisionChanges({ rev, prev }: { rev?: Row; prev?: Row }) {
  const [open, setOpen] = useState(false)
  if (!rev || !prev) return null
  const changes: [string, string, string][] = []
  if (recipientsText(prev) !== recipientsText(rev)) changes.push(['Recipients', recipientsText(prev), recipientsText(rev)])
  if (prev.channel !== rev.channel) changes.push(['Channel', prev.channel, rev.channel])
  if ((prev.subject ?? '') !== (rev.subject ?? '')) changes.push(['Subject', prev.subject ?? '—', rev.subject ?? '—'])
  if (JSON.stringify(prev.commercial_terms ?? null) !== JSON.stringify(rev.commercial_terms ?? null)) changes.push(['Terms', termsText(prev.commercial_terms), termsText(rev.commercial_terms)])
  if (JSON.stringify(prev.attachments ?? []) !== JSON.stringify(rev.attachments ?? [])) {
    const names = (a: Row[]) => (a ?? []).map(x => x.name ?? x.url).join(', ') || 'none'
    changes.push(['Attachments', names(prev.attachments), names(rev.attachments)])
  }
  const bodyChanged = prev.body !== rev.body
  if (!changes.length && !bodyChanged) return <p className="text-xs text-zinc-500">No changes from revision {prev.revision}.</p>
  return (
    <div className="rounded-lg border border-amber-800/40 bg-amber-950/20 p-2 text-xs space-y-1">
      <p className="text-amber-300">Changed since revision {prev.revision}: {[...changes.map(c => c[0]), ...(bodyChanged ? ['Body'] : [])].join(', ')}</p>
      {changes.map(([field, from, to]) => (
        <p key={field} className="text-zinc-400"><span className="text-zinc-300">{field}:</span> <s className="text-red-400/80">{from}</s> → <span className="text-emerald-300">{to}</span></p>
      ))}
      {bodyChanged && (
        <>
          <button className="text-indigo-400 hover:underline" onClick={() => setOpen(o => !o)}>{open ? 'Hide' : 'Show'} previous body</button>
          {open && <p className="whitespace-pre-wrap text-zinc-500 line-through decoration-zinc-700 max-h-40 overflow-y-auto">{prev.body}</p>}
        </>
      )}
    </div>
  )
}

function ProposalApprovalCard({ approval, onDone }: { approval: Row; onDone: () => void }) {
  const p = approval.proposals
  return (
    <Item
      title={`Proposal revision ${p?.revision} · ${p?.currency} ${p?.amount ?? 'amount TBD'}`}
      meta={`Requested by ${approval.requested_by} ${when(approval.requested_at)}${p?.delivery_date ? ` · delivery ${p.delivery_date}` : ''}`}
      link={recordLink({ deal_id: p?.deal_id, deals: p?.deals })}
    >
      <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
        <p className="text-zinc-300 whitespace-pre-wrap">{p?.scope}</p>
        {p?.assumptions?.length > 0 && <p className="text-zinc-500">Assumptions: {p.assumptions.join('; ')}</p>}
        {p?.exclusions?.length > 0 && <p className="text-zinc-500">Exclusions: {p.exclusions.join('; ')}</p>}
        {p?.document_url && <a href={p.document_url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Open document</a>}
      </div>
      <DecisionButtons approval={approval as { id: string; revision: number }} onDone={onDone} approveLabel="Approve proposal" />
    </Item>
  )
}

function DuplicateCard({ review, records, onDone }: { review: Row; records: Record<string, Row>; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const a = records[review.record_a]
  const b = records[review.record_b]
  const label = (r?: Row) => r ? (r.full_name ? `${r.full_name} <${r.email}>` : r.name ?? r.title) : 'record no longer exists'
  const decide = async (decision: 'merged' | 'distinct', keep?: string) => {
    if (decision === 'merged' && !confirm(`Keep "${label(records[keep!])}" and merge the other into it? Its original id and fields are kept in the merge history.`)) return
    setBusy(true)
    try {
      await callV1(`/duplicates/${review.id}/decision`, { decision, keep })
      toast.success(decision === 'merged' ? 'Merged' : 'Marked as different records')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item title={`Possible duplicate ${review.entity}`} meta={`Flagged by ${review.flagged_by ?? 'system'} · match: ${(review.match_reasons ?? []).join(', ') || 'unspecified'}`}>
      <div className="text-xs text-zinc-300 space-y-0.5">
        <p>A: {label(a)}</p>
        <p>B: {label(b)}</p>
      </div>
      <div className="flex flex-wrap gap-2">
        <Button size="sm" variant="outline" disabled={busy || !a || !b} onClick={() => decide('merged', review.record_a)}>Keep A, merge B</Button>
        <Button size="sm" variant="outline" disabled={busy || !a || !b} onClick={() => decide('merged', review.record_b)}>Keep B, merge A</Button>
        <Button size="sm" variant="ghost" disabled={busy} onClick={() => decide('distinct')}>Not duplicates</Button>
      </div>
    </Item>
  )
}

function ApprovalCard({ approval, onDone, coldOn, cold, agents }: { approval: Row; onDone: () => void; coldOn: boolean; cold?: ColdRow; agents: string[] }) {
  const [form, setForm] = useState<FormSpec | null>(null)
  const draft = approval.sales_drafts
  const rev = draft?.sales_draft_revisions?.find((r: Row) => r.revision === approval.revision)
  const prev = draft?.sales_draft_revisions?.find((r: Row) => r.revision === approval.revision - 1)

  const terms = rev?.commercial_terms
  return (
    <Item
      title={draft?.purpose ?? 'Draft for approval'}
      meta={`Revision ${approval.revision} · ${rev?.channel ?? ''} · owner ${draft?.owner} · requested by ${approval.requested_by} ${when(approval.requested_at)}`}
      link={cold ? { href: '/dashboard/inbox?view=cold', label: `Cold email · ${COLD_STEPS[draft.cold_step as keyof typeof COLD_STEPS] ?? 'thread'}` } : recordLink({ deal_id: draft?.deal_id, deals: draft?.deals })}
    >
      {rev && (
        <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
          <p className="text-zinc-400">To: {rev.recipients.map((r: Row) => r.address ?? r.name ?? cold?.contact_email ?? r.contact_id).join(', ')}{cold?.company_name && ` · ${cold.company_name}`}</p>
          {rev.subject && <p className="text-zinc-300 font-medium">{rev.subject}</p>}
          <p className="text-zinc-300 whitespace-pre-wrap max-h-48 overflow-y-auto">{rev.body}</p>
          {terms && (
            <p className="text-amber-300">
              Terms: {terms.currency} {terms.amount ?? '—'}{terms.delivery_date ? ` · delivery ${terms.delivery_date}` : ''}{terms.scope ? ` · ${terms.scope}` : ''}
            </p>
          )}
          {rev.attachments?.length > 0 && <p className="text-zinc-500">Attachments: {rev.attachments.map((a: Row) => a.name ?? a.url).join(', ')}</p>}
        </div>
      )}
      <RevisionChanges rev={rev} prev={prev} />
      {draft?.cold_thread_id && rev && <Rationale value={rev.cold_rationale} />}
      <DecisionButtons approval={approval as { id: string; revision: number }} onDone={onDone} approveLabel="Approve draft"
        approved={draft?.cold_thread_id ? 'Approved. It goes out in the recipient\'s working hours.'
          : agentsSend(rev, agents) ? 'Approved. The agents send it within a few minutes.' : undefined} />
      {coldOn && !draft?.cold_thread_id && draft?.owner === 'raka' && rev?.channel === 'email' && (
        <button className="text-xs text-indigo-400 hover:underline" onClick={() => setForm(designationForm(draft))}>This is a first cold email: plan its follow-ups</button>
      )}
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={onDone} />
    </Item>
  )
}

function ReadyToSend({ draft, onDone }: { draft: Row; onDone: () => void }) {
  const rev = draft.sales_draft_revisions?.find((r: Row) => r.revision === draft.current_revision)
  const [busy, setBusy] = useState(false)
  const copy = async () => {
    await navigator.clipboard.writeText([rev?.subject, rev?.body].filter(Boolean).join('\n\n'))
    toast.success('Copied')
  }
  const failed = draft.draft_send_attempts?.some((a: Row) => a.state === 'failed' && a.revision === draft.current_revision)
  const markSent = async () => {
    if (!confirm(draft.send === 'late'
      ? 'Did you already send this exact email yourself, from your own mailbox? After this the agents will not send it.'
      : 'Confirm you have sent this exact revision to the buyer?')) return
    setBusy(true)
    try {
      await callV1(`/drafts/${draft.id}/sent`, { revision: draft.current_revision })
      toast.success('Marked as sent')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item
      title={draft.purpose ?? 'Approved draft'}
      meta={`Revision ${draft.current_revision} · ${rev?.channel ?? ''} to ${rev?.recipients?.map((r: Row) => r.address ?? r.name).join(', ')}`}
      why={draft.send === 'sending'
        ? `The agents are sending this. ${failed ? 'The first try failed and they are trying again. ' : ''}You don't have to do anything. If it hasn't gone out 15 minutes after your approval, you can take over here.`
        : draft.send === 'late' && !failed ? 'The agents have not sent this. Their email may be off or paused, or they refused it: look for a message in Lark. Click “I sent it” only after you have sent it yourself.'
        : failed ? 'The automatic send failed and nothing went out. Send it yourself and confirm here, or ask for a new revision.'
        : 'Approved but not sent yet. The linked follow-up stays open until you confirm the send.'}
      link={recordLink(draft)}
    >
      {draft.send !== 'sending' && (
        <div className="flex gap-2">
          <Button size="sm" variant="outline" onClick={copy}><Copy className="w-3.5 h-3.5" /> Copy text</Button>
          <Button size="sm" onClick={markSent} disabled={busy}>
            {busy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />} I sent it
          </Button>
        </div>
      )}
    </Item>
  )
}

/** An automated email nobody can vouch for. Only a person who looked in the Sent folder may settle it. */
function SendCheck({ attempt, onDone }: { attempt: Row; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const subject = attempt.sales_drafts?.sales_draft_revisions?.find((r: Row) => r.revision === attempt.revision)?.subject
  const settle = async (outcome: 'accepted' | 'failed') => {
    if (!confirm(outcome === 'accepted' ? 'You found this email in the Sent folder or the buyer has it?' : 'You checked, and this email did not go out?')) return
    setBusy(true)
    try {
      await callV1(`/drafts/${attempt.draft_id}/sent`, {
        phase: 'finalize', reservation_id: attempt.id, provider_message_id: attempt.provider_message_id, revision: attempt.revision,
        outcome, occurred_at: outcome === 'accepted' ? attempt.checked_at : new Date().toISOString(),
      })
      toast.success(outcome === 'accepted' ? 'Recorded as sent' : 'Recorded as not sent')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item title={subject || attempt.sales_drafts?.purpose || 'Automated email'}
      meta={`Revision ${attempt.revision} · from ${attempt.provider_account} to ${attempt.recipients.join(', ')} · ${when(attempt.checked_at)}`}
      why={`The mail server gave no clear answer, so nothing was recorded and it will not be sent again. ${attempt.delivery ? `The sending provider reports: ${attempt.delivery}, ${when(attempt.delivery_at)}. That speaks for “It went out”; the decision is yours.` : attempt.transport?.smtp_host ? `Look for the recipient in the dashboard of the sending provider (${attempt.transport.smtp_host}).` : 'Look in the Sent folder of the mailbox first.'}`}
      link={recordLink(attempt.sales_drafts ?? {})}>
      <div className="flex flex-wrap gap-2">
        <Button size="sm" onClick={() => settle('accepted')} disabled={busy}><Send className="w-3.5 h-3.5" /> It went out</Button>
        <Button size="sm" variant="outline" onClick={() => settle('failed')} disabled={busy}>It did not go out</Button>
      </div>
    </Item>
  )
}

function ReadyProposal({ proposal, onDone }: { proposal: Row; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const markSent = async () => {
    if (!confirm(`Confirm you submitted proposal revision ${proposal.revision} to the buyer?`)) return
    setBusy(true)
    try {
      await callV1(`/proposals/${proposal.id}/sent`, {})
      toast.success('Proposal marked as submitted')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item title={`Proposal revision ${proposal.revision} · ${proposal.currency} ${proposal.amount ?? 'TBD'}`}
      why="Approved but not submitted yet. The deal moves to Proposal sent when you confirm."
      link={recordLink({ deal_id: proposal.deal_id, deals: proposal.deals })}>
      <Button size="sm" onClick={markSent} disabled={busy}>
        {busy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />} I submitted it
      </Button>
    </Item>
  )
}

function InboxView() {
  const params = useSearchParams()
  const mine = params.get('owner') === 'me'
  const me = useMemberKey()
  const isAdmin = useIsAdmin()
  const { data: all, error, reload: load } = useLoad(loadInbox)

  // Follow an email the agents are sending until it is gone or a person may take over.
  const waiting = !!all?.ready.some(d => d.send === 'sending')
  useEffect(() => {
    if (!waiting) return
    const t = setInterval(load, 30_000)
    return () => clearInterval(t)
  }, [waiting, load])

  if (error && !all) return <p className="p-6 text-sm text-red-400">The inbox could not be loaded: {error}</p>
  if (!all) return <Spinner />
  if (params.get('view') === 'cold') return <ColdPage data={all.cold} onChange={load} />

  // Approvals, sends and duplicates are always the admin's. Everything else follows its owner.
  const own = (owner: string | null | undefined) => !mine || owner === me
  const admin = <T,>(rows: T[]) => (!mine || isAdmin ? rows : [])
  const data = {
    approvals: admin(all.approvals), propApprovals: admin(all.propApprovals), ready: admin(all.ready), sendChecks: admin(all.sendChecks), readyProps: admin(all.readyProps),
    dupes: admin(all.dupes), overdue: all.overdue.filter(f => own(f.owner)), paused: all.paused.filter(f => own(f.owner)),
    upcoming: all.upcoming.filter(f => own(f.owner)), deadlines: all.deadlines.filter(l => own(l.owner)),
    unanswered: all.unanswered.filter(a => own(a.deals?.owner)), enquiries: all.enquiries.filter(l => own(l.owner)),
    needsNextStep: all.needsNextStep.filter(d => own(d.owner)),
  }
  const dupeRecords = all.dupeRecords
  // Drafts waiting for approval are already under Decisions.
  const cold = admin((all.cold?.threads ?? []).filter(t => coldViews(t).includes('today') && t.draft?.status !== 'pending_approval'))
  const showCold = !!all.cold && (all.cold.settings.enabled || all.cold.threads.length > 0)
  const total = cold.length + data.approvals.length + data.propApprovals.length + data.sendChecks.length + data.ready.length + data.readyProps.length +
    data.overdue.length + data.unanswered.length + data.enquiries.length

  const sections: Section[] = [
    {
      id: 'decisions', tab: 'Decisions', title: 'Decisions', icon: CheckCircle2, tone: 'text-indigo-400', count: data.approvals.length + data.propApprovals.length,
      body: (
        <>
          {data.approvals.map(a => <ApprovalCard key={a.id} approval={a} onDone={load} agents={all.agents} coldOn={!!all.cold?.settings.enabled} cold={all.cold?.threads.find(t => t.id === a.sales_drafts?.cold_thread_id)} />)}
          {data.propApprovals.map(a => <ProposalApprovalCard key={a.id} approval={a} onDone={load} />)}
        </>
      ),
    },
    ...(data.sendChecks.length > 0 ? [{
      id: 'send-checks', tab: 'Emails to check', title: 'Emails to check', icon: MessageSquareWarning, tone: 'text-amber-400', count: data.sendChecks.length,
      body: (
        <>
          {data.sendChecks.map(a => <SendCheck key={a.id} attempt={a} onDone={load} />)}
        </>
      ),
    }] : []),
    ...(showCold ? [{
      id: 'cold', tab: 'Cold email', title: 'Cold email to review', icon: MailQuestion, tone: 'text-cyan-400', count: cold.length,
      action: <Link href="/dashboard/inbox?view=cold" className="text-xs text-indigo-400 hover:underline">All cold email →</Link>,
      body: (
        <>
          <ColdList rows={cold} onChange={load} />
        </>
      ),
    }] : []),
    {
      id: 'unsent', tab: 'Not sent', title: 'Approved, not sent', icon: Send, tone: 'text-emerald-400', count: data.ready.length + data.readyProps.length,
      body: (
        <>
          {data.ready.map(d => <ReadyToSend key={d.id} draft={d} onDone={load} />)}
          {data.readyProps.map(p => <ReadyProposal key={p.id} proposal={p} onDone={load} />)}
        </>
      ),
    },
    {
      id: 'replies', tab: 'Replies', title: 'Unanswered buyer messages', icon: MessageCircle, tone: 'text-sky-400', count: data.unanswered.length + data.enquiries.length,
      body: (
        <>
          {data.unanswered.map(a => (
            <Item key={a.id} title={a.subject || (a.body ?? '').slice(0, 120) || `${a.kind} message`}
              meta={`${a.kind === 'other' && a.channel ? INTERACTION_CHANNELS[a.channel as keyof typeof INTERACTION_CHANNELS] ?? a.channel : a.kind} from ${a.contacts?.full_name ?? 'buyer'} · ${when(a.occurred_at)}`}
              why={a.buyer_signal === 'ambiguous' ? 'Ambiguous reply: outreach is paused until someone reviews it.' : undefined}
              link={recordLink(a)} />
          ))}
          {data.enquiries.map(l => (
            <Item key={l.id} title={`New enquiry: ${l.title}`} meta={`${l.source_name} · owner ${l.owner ?? 'unassigned'} · ${when(l.captured_at)}`}
              link={{ href: `/dashboard/leads?id=${l.id}`, label: 'Open lead' }} />
          ))}
        </>
      ),
    },
    {
      id: 'overdue', tab: 'Overdue', title: 'Overdue actions', icon: AlarmClock, tone: 'text-red-400', count: data.overdue.length,
      body: (
        <>
          {data.overdue.map(f => (
            <Item key={f.id} title={f.action} meta={`Owner ${f.owner} · was due ${when(f.due_at)}`}
              why={f.escalated_at ? `Escalated to Nadia ${when(f.escalated_at)}` : undefined} link={recordLink(f)} />
          ))}
        </>
      ),
    },
    {
      id: 'next-step', tab: 'No next step', title: 'Deals without a next step', icon: MessageSquareWarning, tone: 'text-amber-400', count: data.needsNextStep.length,
      body: (
        <>
          {data.needsNextStep.map(d => (
            <Item key={d.id} title={d.title} meta={`${d.stage} · owner ${d.owner ?? 'unassigned'}`}
              why={d.next_action ? `Review date passed (${when(d.next_review_at)})` : 'No next action or waiting reason recorded'}
              link={{ href: `/dashboard/deals?id=${d.id}`, label: 'Open deal' }} />
          ))}
        </>
      ),
    },
    {
      id: 'blocked', tab: 'Blocked', title: 'Blocked or paused', icon: PauseCircle, tone: 'text-zinc-400', count: data.paused.length + data.dupes.length,
      body: (
        <>
          {data.paused.map(f => (
            <Item key={f.id} title={f.action} meta={`Owner ${f.owner}`} why={f.status_reason} link={recordLink(f)} />
          ))}
          {data.dupes.map(d => <DuplicateCard key={d.id} review={d} records={dupeRecords} onDone={load} />)}
        </>
      ),
    },
    {
      id: 'upcoming', tab: 'Next 7 days', title: 'Next 7 days', icon: CalendarClock, tone: 'text-violet-400', count: data.upcoming.length + data.deadlines.length,
      body: (
        <>
          {data.deadlines.map(l => (
            <Item key={l.id} title={`Deadline: ${l.title}`} meta={when(l.deadline_at)}
              link={l.deal_id ? { href: `/dashboard/deals?id=${l.deal_id}`, label: 'Open deal' } : { href: `/dashboard/leads?id=${l.id}`, label: 'Open lead' }} />
          ))}
          {data.upcoming.map(f => (
            <Item key={f.id} title={f.action} meta={`Owner ${f.owner} · due ${when(f.due_at)}`} link={recordLink(f)} />
          ))}
        </>
      ),
    },
  ]

  return (
    <div className="p-6 max-w-5xl mx-auto space-y-4">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Founder inbox</h1>
          <p className="text-zinc-400 text-sm mt-1">
            {total === 0 ? 'Nothing needs a decision right now.' : `${total} item${total === 1 ? '' : 's'} need you today.`} Times in {TZ}.
          </p>
        </div>
        <div className="flex items-center gap-2">
          <nav aria-label="Whose items" className="flex rounded-lg border border-zinc-700 overflow-hidden text-xs">
            {([['Everyone', false], ['My actions', true]] as const).map(([label, v]) => (
              <Link key={label} href={v ? '/dashboard/inbox?owner=me' : '/dashboard/inbox'} aria-current={mine === v ? 'page' : undefined}
                className={cn('px-3 py-2', mine === v ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-400 hover:text-zinc-200')}>{label}</Link>
            ))}
          </nav>
          <Button variant="ghost" size="sm" onClick={load}><RefreshCw className="w-4 h-4" /> Refresh</Button>
        </div>
      </div>

      {data.approvals.length > 0 && (
        <Link href="/dashboard/inbox?view=review" className="flex items-center justify-between rounded-xl border border-indigo-800 bg-indigo-950/40 px-4 py-3 text-sm text-indigo-100 hover:border-indigo-600">
          <span>Review {data.approvals.length} {data.approvals.length === 1 ? 'draft' : 'drafts'}, one after the other</span><span aria-hidden>→</span>
        </Link>
      )}
      <SectionTabs sections={sections} />
    </div>
  )
}

/** /dashboard/inbox?view=review is what the private daily message links to. */
function InboxRoute() {
  return useSearchParams().get('view') === 'review' ? <ReviewQueue /> : <InboxView />
}

export default function InboxPage() {
  return <Suspense fallback={<Spinner />}><InboxRoute /></Suspense>
}
