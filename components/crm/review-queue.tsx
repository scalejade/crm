'use client'

import { useCallback, useState } from 'react'
import Link from 'next/link'
import { CheckCircle2, Loader2, PauseCircle, RefreshCw } from 'lucide-react'
import { toast } from 'sonner'
import { rpc, useLoad, type Row } from '@/lib/crm-db'
import { callV1 } from '@/lib/v1-client'
import { countryName } from '@/lib/commercial'
import { COLD_SEGMENTS, COLD_STEPS, localTime } from '@/lib/cold-outreach'
import { RANKS, diffLines, reviewOrder, type ReviewItem } from '@/lib/outreach'
import { useIsAdmin } from '@/lib/role-context'
import { Empty, FormDialog, Panel, Spinner, type FormField, type FormSpec } from '@/components/crm/ui'
import { COUNTRY_OPTIONS } from '@/components/crm/classification'
import { Rationale, designationForm } from '@/components/crm/cold-outreach'
import { answeredForm } from '@/components/crm/answered-form'
import { Button } from '@/components/ui/button'
import { cn } from '@/lib/utils'

const when = (iso: string) => new Date(iso).toLocaleString('en-GB', { timeZone: 'Asia/Jakarta', dateStyle: 'medium', timeStyle: 'short' })
const BASIS: Record<string, string> = { published_business: 'published by the company', permission: 'gave permission', introduced: 'introduced' }
const why: FormField = { key: 'reason', label: 'Reason', type: 'textarea', required: true }

function Fact({ label, children }: { label: string; children: React.ReactNode }) {
  return <div className="contents"><dt className="text-zinc-500">{label}</dt><dd className="text-zinc-300 break-words min-w-0">{children}</dd></div>
}

/** Changing the text is a new revision with its own approval, so the edited text comes back to this queue. */
function editForm(i: ReviewItem): FormSpec {
  const cold = !!i.thread_id
  const first = i.step === 'first_email' || !cold
  return {
    title: 'Edit this email', submit: 'Save and review again', done: 'Saved. The new text is in the queue for approval.',
    note: first ? 'The new text needs its own approval.' : 'The new text needs its own approval. Subject and thread stay those of the first email.',
    fields: [
      ...(first ? [{ key: 'subject', label: 'Subject', initial: i.subject ?? '', required: true, wide: true }] : []),
      { key: 'body', label: 'Email text', type: 'textarea', rows: 12, initial: i.body, required: true },
    ],
    run: async v => {
      const revision = i.revision + 1
      const { data: current } = await callV1<{ data: { current: Row } }>(`/drafts/${i.draft_id}/`, undefined, 'GET')
      await callV1(`/drafts/${i.draft_id}/revisions`, {
        revision, channel: i.channel, recipients: current.current.recipients, subject: v.subject ?? i.subject, body: v.body,
        attachments: i.attachments ?? [], commercial_terms: i.commercial_terms, change_note: 'Edited in the review queue', ...(i.rationale && { rationale: i.rationale }),
      })
      await callV1('/approvals', { draft_id: i.draft_id, revision })
    },
  }
}

const decide = (i: ReviewItem, decision: string, extra: Row = {}) => callV1(`/approvals/${i.approval_id}/decision`, { decision, revision: i.revision, ...extra })
const act = (i: ReviewItem, action: string, v: Row) => callV1(`/cold-outreach/${i.thread_id}/actions`, { action, expected_version: i.thread_version, ...v })

function forms(i: ReviewItem): Record<string, FormSpec> {
  const proposed = i.thread_status === 'proposed'
  return {
    edit: editForm(i),
    return: { title: 'Send back for another version', submit: 'Send back', done: 'Sent back', fields: [{ key: 'comment', label: 'What should change', type: 'textarea', required: true }], run: v => decide(i, 'changes_requested', v) },
    reject: { title: 'Reject this email', submit: 'Reject', done: 'Rejected', note: 'Nothing is sent.', fields: [{ key: 'comment', label: 'Reason', type: 'textarea', required: true }], run: v => decide(i, 'rejected', v) },
    skip: { title: 'Skip this step', submit: 'Skip', done: 'Skipped', note: i.step === 'day4' ? 'Without a first follow-up there is no second one.' : 'Nothing is sent for this step.', fields: [why], run: v => act(i, 'skip', v) },
    postpone: { title: 'Postpone', submit: 'Postpone', done: 'Postponed', note: 'Later steps move with it.', fields: [{ key: 'until', label: 'Not before', type: 'date', required: true }, why], run: v => act(i, 'postpone', v) },
    stop: { title: 'Stop writing to this person', submit: 'Stop', done: 'Stopped', note: 'Unsent drafts are cancelled. This does not block the person or change the deal.', fields: [why], run: v => act(i, 'stop', v) },
    ...(proposed && { decline: { title: 'Not a cold email', submit: 'Save', note: 'It stays an ordinary draft without follow-ups. Say how this person knows us.', fields: [why], run: (v: Record<string, string>) => act(i, 'decline', v) } }),
    basis: {
      title: 'How does this person know us?', submit: 'Save', done: 'Saved. The email can be approved now.',
      fields: [{ key: 'basis', label: 'For example: we met at a fair in Jakarta in March', type: 'textarea', required: true }], run: v => callV1(`/drafts/${i.draft_id}/basis`, v),
    },
    cold: designationForm({ id: i.draft_id }),
    answered: answeredForm(i),
    // Only when the place is missing. Confirming and approving stay one step.
    place: {
      title: 'Where does this person work?', submit: 'Confirm as cold email and approve', done: 'Approved', note: 'Decides holidays, sending hours and which market rules apply.',
      fields: [
        { key: 'country', label: 'Country', type: 'select', options: COUNTRY_OPTIONS, initial: i.country ?? '', required: true },
        { key: 'time_zone', label: 'Time zone', initial: i.time_zone ?? '', required: true, hint: 'For example Asia/Singapore' },
      ],
      run: v => decide(i, 'approved', { confirm_cold: v }),
    },
  }
}

function ReviewCard({ item: i, onDecided, onLater, onChange }: { item: ReviewItem; onDecided: () => void; onLater?: () => void; onChange: () => void }) {
  const admin = useIsAdmin()
  const [form, setForm] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const all = forms(i)
  const cold = !!i.thread_id
  const proposed = i.thread_status === 'proposed'
  const unknown = cold && !i.hold && (!i.country || !i.time_zone)
  const approve = async () => {
    if (proposed && unknown) { setForm('place'); return }
    setBusy(true)
    try {
      await decide(i, 'approved', proposed ? { confirm_cold: {} } : {})
      toast.success(cold ? 'Approved. It goes out in the recipient\'s working hours.' : 'Approved')
      onDecided()
    } catch (e) { toast.error((e as Error).message); onChange() } finally { setBusy(false) }
  }
  const before = i.last_reviewed
  const button = (key: string, label: string) => <Button key={key} size="sm" variant="outline" onClick={() => setForm(key)}>{label}</Button>
  return (
    <article className="bg-zinc-900 border border-zinc-800 rounded-xl" aria-label={`Email to ${i.contact_name ?? i.to?.join(', ') ?? 'unknown recipient'}`}>
      <header className="px-4 py-3 border-b border-zinc-800 space-y-1">
        <div className="flex flex-wrap items-center gap-2">
          <span className="rounded-full bg-indigo-950 text-indigo-300 px-2 py-0.5 text-xs">{i.step ? COLD_STEPS[i.step as keyof typeof COLD_STEPS] ?? RANKS[i.rank] : RANKS[i.rank]}</span>
          <h2 className="text-base font-semibold text-zinc-100">{i.company_name ?? 'Company unknown'}</h2>
        </div>
        <p className="text-sm text-zinc-300">{i.contact_name ?? 'Name unknown'}{i.contact_role && <span className="text-zinc-400">, {i.contact_role}</span>}</p>
      </header>
      <div className="p-4 space-y-4">
        {i.hold && <p role="status" className="rounded-lg border border-amber-800/50 bg-amber-950/30 p-3 text-xs text-amber-200">Cannot be approved yet: {i.hold}.</p>}
        <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-4 space-y-2">
          <dl className="grid grid-cols-[4.5rem_1fr] gap-x-2 gap-y-0.5 text-xs">
            <Fact label="To">{i.to?.join(', ') || 'No address'}</Fact>
            <Fact label="From">{i.from_name && <span className="text-zinc-100">{i.from_name} </span>}{i.from ?? 'The address of the agent service'}{i.reply_to && i.reply_to !== i.from && <span className="text-zinc-500"> · answers go to {i.reply_to}</span>}</Fact>
            {i.subject && <Fact label="Subject"><span className="text-zinc-100 font-medium">{i.subject}</span></Fact>}
          </dl>
          {/* The whole text, footer included: it is what gets approved. */}
          <p className="text-sm text-zinc-200 whitespace-pre-wrap break-words border-t border-zinc-800 pt-2">{i.body}</p>
          {i.commercial_terms && <p className="text-xs text-amber-300">Terms: {[i.commercial_terms.currency && `${i.commercial_terms.currency} ${i.commercial_terms.amount ?? '—'}`, i.commercial_terms.delivery_date && `delivery ${i.commercial_terms.delivery_date}`, i.commercial_terms.scope].filter(Boolean).join(' · ')}</p>}
          {!!i.attachments?.length && <p className="text-xs text-zinc-400">Attachments: {i.attachments.map(a => a.name ?? a.url).join(', ')}</p>}
        </div>

        {before && (
          <details className="rounded-lg border border-amber-800/40 bg-amber-950/20 p-3 text-xs" open>
            <summary className="cursor-pointer text-amber-300">Changed since you last looked (revision {before.revision}{before.comment ? `: “${before.comment}”` : ''})</summary>
            {before.subject !== i.subject && <p className="mt-2 text-zinc-300">Subject was “{before.subject ?? '—'}”</p>}
            <div className="mt-2 space-y-0.5 text-zinc-400">
              {diffLines(before.body, i.body).filter(l => l.kind !== 'same').map((l, n) => (
                <p key={n} className={cn('whitespace-pre-wrap', l.kind === 'added' ? 'text-emerald-300' : 'text-red-300 line-through')}><span className="sr-only">{l.kind === 'added' ? 'Added: ' : 'Removed: '}</span>{l.text || ' '}</p>
              ))}
              {before.body === i.body && <p>The text is the same.</p>}
            </div>
          </details>
        )}

        <dl className="grid grid-cols-[4.5rem_1fr] sm:grid-cols-[8rem_1fr] gap-x-3 gap-y-1 text-xs">
          {i.signal && <Fact label="Why them">{i.signal} {i.signal_url && <a href={i.signal_url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Source</a>}</Fact>}
          <Fact label="Market">{[i.country ? countryName(i.country) : 'Country unknown', i.segment && COLD_SEGMENTS[i.segment as keyof typeof COLD_SEGMENTS], i.stage && `deal: ${i.stage}`].filter(Boolean).join(' · ')}</Fact>
          <Fact label="Address">{i.source ? <>{BASIS[i.source.basis] ?? i.source.basis}, checked {i.source.verified_at.slice(0, 10)} {i.source.url && <a href={i.source.url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Source</a>}</> : 'Source not recorded'}</Fact>
          <Fact label="Kind">{cold || i.purpose === 'prospecting' ? 'Cold outreach' : 'Conversation'}{i.send_via && `, sent through ${i.send_via}`}</Fact>
          {i.permitted_route && <Fact label="Route">{i.permitted_route}</Fact>}
          {cold && <Fact label="Goes out">{i.send_from_at ? `Not before ${localTime(i.send_from_at, i.time_zone)}` : 'Unknown until the place is filled in'}</Fact>}
        </dl>
        {i.rationale && i.step !== 'first_email' && <Rationale value={i.rationale} />}
        {i.evidence.length > 0 && (
          <details className="text-xs"><summary className="cursor-pointer text-zinc-400">Evidence ({i.evidence.length})</summary>
            <ul className="mt-2 space-y-1">{i.evidence.map(e => <li key={e.url + e.note} className="text-zinc-300"><a href={e.url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">{e.note || e.url}</a> <span className="text-zinc-500">{e.published_at ? e.published_at.slice(0, 10) : 'undated'} · {e.strength}</span></li>)}</ul>
          </details>
        )}
        {i.previous.length > 0 && (
          <details className="text-xs" open={i.rank !== 2}><summary className="cursor-pointer text-zinc-400">Previous messages ({i.previous.length})</summary>
            <ul className="mt-2 space-y-2">{i.previous.map((m, n) => (
              <li key={n} className="border-l-2 border-zinc-700 pl-3"><p className="text-zinc-500">{m.direction === 'inbound' ? 'From them' : 'From us'} · {when(m.at)}</p>{m.subject && <p className="text-zinc-300">{m.subject}</p>}<p className="text-zinc-400 whitespace-pre-wrap break-words max-h-40 overflow-y-auto">{m.body}</p></li>
            ))}</ul>
          </details>
        )}

        {admin && (
          <div className="flex flex-wrap gap-2 border-t border-zinc-800 pt-3">
            {!i.hold && <Button onClick={approve} disabled={busy} className="w-full sm:w-auto">{busy ? <Loader2 className="w-4 h-4 animate-spin" /> : <CheckCircle2 className="w-4 h-4" />} {proposed ? 'Confirm as cold email and approve' : 'Approve this email'}</Button>}
            {i.hold && !cold && [button('cold', 'Mark as cold email'), button('basis', 'They know us')]}
            {button('edit', 'Edit')}
            {button('return', 'Send back')}
            {cold && !proposed && button('skip', 'Skip')}
            {cold && !proposed && i.step !== 'first_email' && button('postpone', 'Postpone')}
            {proposed && button('decline', 'Not a cold email')}
            {cold ? button('stop', 'Stop') : button('reject', 'Reject')}
            {button('answered', 'They answered elsewhere')}
            {onLater && <Button size="sm" variant="ghost" onClick={onLater}>Decide later</Button>}
          </div>
        )}
        <p className="text-xs text-zinc-500">
          Revision {i.revision} · prepared by {i.owner} · waiting since {when(i.requested_at)}{' '}
          {(i.deal_id || i.lead_id) && <Link className="text-indigo-400 hover:underline" href={i.deal_id ? `/dashboard/deals?id=${i.deal_id}` : `/dashboard/leads?id=${i.lead_id}`}>Open record →</Link>}
        </p>
      </div>
      <FormDialog spec={form ? all[form] : null} onClose={() => setForm(null)} onDone={['basis', 'cold'].includes(form ?? '') ? onChange : onDecided} />
    </article>
  )
}

/** Shows on every page about sending while it is paused, and in which system it was paused. */
export function PauseNotice({ state, onChange }: { state: Row; onChange: () => void }) {
  const admin = useIsAdmin()
  const paused = [...(state.paused ? [{ key: null, by: state.paused_by, reason: state.pause_reason }] : []), ...(state.routes ?? []).filter((r: Row) => r.paused).map((r: Row) => ({ key: r.key, by: r.paused_by, reason: r.pause_reason }))]
  const set = async (route: string | null, on: boolean) => {
    if (!on && !confirm('Resume sending? Approved emails go out again, spaced as usual, in the working hours of each recipient.')) return
    try { await callV1('/outreach/pause', { route, paused: on, ...(on && { reason: 'Paused in the CRM' }) }); toast.success(on ? 'Paused. Nothing is sent.' : 'Sending resumed'); onChange() } catch (e) { toast.error((e as Error).message) }
  }
  if (!paused.length) return <Button size="sm" variant="outline" onClick={() => set(null, true)}><PauseCircle className="w-4 h-4" /> Pause all sending</Button>
  return (
    <div role="status" className="w-full rounded-lg border border-amber-800/50 bg-amber-950/30 px-3 py-2 text-xs text-amber-200 space-y-1">
      {paused.map(p => (
        <p key={p.key ?? 'all'} className="flex flex-wrap items-center gap-2">
          <PauseCircle className="w-4 h-4" /> {p.key ? `Route “${p.key}” is paused` : 'All automated sending is paused'} by {p.by}{p.reason && `: ${p.reason}`}. Answers and opt-outs are still processed.
          {admin && <Button size="sm" variant="outline" onClick={() => set(p.key, false)}>Resume</Button>}
        </p>
      ))}
    </div>
  )
}

/** One email at a time, in the order the database ranks them. There is no way to approve several at once. */
export function ReviewQueue() {
  const { data, error, reload } = useLoad(useCallback(async () => {
    const [items, state] = await Promise.all([rpc<ReviewItem[]>('outreach_queue'), rpc('outreach_state')])
    return { items, state }
  }, []))
  const [done, setDone] = useState<ReadonlySet<string>>(new Set())
  const [later, setLater] = useState<string[]>([])
  if (error && !data) return <p className="p-6 text-sm text-red-400">The review queue could not be loaded: {error}</p>
  if (!data) return <Spinner />
  const { ready, held } = reviewOrder(data.items, done, later)
  const decided = (i: ReviewItem) => { setDone(d => new Set(d).add(`${i.approval_id}:${i.revision}`)); reload(); window.scrollTo({ top: 0 }) }
  const now = ready[0]
  return (
    <div className="p-4 sm:p-6 max-w-3xl mx-auto space-y-4">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <Link href="/dashboard/inbox" className="text-xs text-indigo-400 hover:underline">← Inbox</Link>
          <h1 className="text-2xl font-bold text-zinc-100">Review emails</h1>
          <p className="text-zinc-400 text-sm mt-1" aria-live="polite">{ready.length ? `${ready.length} to decide.` : 'Nothing to decide.'} {done.size > 0 && `${done.size} done.`}</p>
        </div>
        <Button variant="ghost" size="sm" onClick={reload}><RefreshCw className="w-4 h-4" /> Refresh</Button>
      </div>
      <PauseNotice state={data.state} onChange={reload} />
      {now
        ? <ReviewCard key={`${now.approval_id}:${now.revision}`} item={now} onDecided={() => decided(now)} onChange={reload}
            onLater={ready.length > 1 ? () => setLater(l => [...l.filter(x => x !== now.approval_id), now.approval_id]) : undefined} />
        : <Panel title="All done"><Empty>No email is waiting for you. New ones appear here, and the daily message in Lark tells you how many.</Empty></Panel>}
      {held.length > 0 && (
        <section className="space-y-3" aria-label="On hold">
          <h2 className="text-sm font-semibold text-zinc-300">On hold: {held.length}</h2>
          {held.map(i => (
            <details key={i.approval_id} className="rounded-xl border border-zinc-800">
              <summary className="cursor-pointer px-4 py-3 text-sm text-zinc-300">{i.company_name ?? i.contact_name ?? 'Unknown'} <span className="text-xs text-amber-300">{i.hold}</span></summary>
              <ReviewCard item={i} onDecided={() => decided(i)} onChange={reload} />
            </details>
          ))}
        </section>
      )}
    </div>
  )
}
