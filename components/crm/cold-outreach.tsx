'use client'

import { useCallback, useState } from 'react'
import Link from 'next/link'
import { useRouter, useSearchParams } from 'next/navigation'
import { ChevronDown, ChevronUp, RefreshCw } from 'lucide-react'
import { toast } from 'sonner'
import { crmDb, useLoad, type Row } from '@/lib/crm-db'
import { callV1 } from '@/lib/v1-client'
import { countryName } from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import {
  COLD_REASONS, COLD_SEGMENTS, COLD_STEPS, COLD_VIEWS, coldNext, coldViews, localTime,
  type ColdOverview, type ColdRationale, type ColdRow, type ColdView,
} from '@/lib/cold-outreach'
import { Empty, FormDialog, Panel, type FormField, type FormSpec } from '@/components/crm/ui'
import { DecisionButtons } from '@/components/crm/decision-buttons'
import { answeredForm } from '@/components/crm/answered-form'
import { COUNTRY_OPTIONS, optionsOf } from '@/components/crm/classification'
import { Button } from '@/components/ui/button'
import { cn } from '@/lib/utils'

const TONE: Record<string, string> = {
  proposed: 'bg-indigo-950 text-indigo-300', active: 'bg-emerald-950 text-emerald-300', paused: 'bg-amber-950 text-amber-300',
  archived: 'bg-zinc-800 text-zinc-300', stopped: 'bg-zinc-800 text-zinc-400',
}
const STATUS: Record<string, string> = { proposed: 'To confirm', active: 'Active', paused: 'Paused', archived: 'Archived', stopped: 'Ended' }

const act = (t: ColdRow, action: string, fields: Row = {}) => callV1(`/cold-outreach/${t.id}/actions`, { action, expected_version: t.version, ...fields })
const reason: FormField = { key: 'reason', label: 'Reason', type: 'textarea', required: true }
const place = (t?: ColdRow): FormField[] => [
  { key: 'country', label: 'Country where the recipient works', type: 'select', options: COUNTRY_OPTIONS, initial: t?.country ?? '', required: true, hint: 'Decides holidays and the market rules' },
  { key: 'time_zone', label: 'Time zone', initial: t?.time_zone ?? '', required: true, hint: 'For example Asia/Singapore' },
]
const route: FormField = {
  key: 'permitted_route', label: 'Permitted contact route', type: 'textarea', required: true,
  hint: 'Why the rules of this institution allow writing to this person', when: v => v.segment === 'public_institution',
}

/** Turns an unsent ordinary draft into the first email of a cold thread. */
export function designationForm(draft: Row): FormSpec {
  return {
    title: 'Plan follow-ups for this cold email', submit: 'Mark as cold email', done: 'Marked. Confirm it under Cold email to review.',
    note: 'Only for a first email to someone who has not been in contact with us. Not for enquiries, referrals, introductions, tenders, marketplaces, proposals or running work.',
    fields: [
      { key: 'segment', label: 'Kind of buyer', type: 'select', options: optionsOf(COLD_SEGMENTS), required: true, wide: true },
      ...place(),
      { key: 'signal', label: 'Verified signal', type: 'textarea', required: true, hint: 'The work-related fact that makes this relevant now' },
      { key: 'signal_url', label: 'Page that shows it', required: true, wide: true },
      route,
    ],
    run: v => callV1('/cold-outreach', { ...v, draft_id: draft.id }),
  }
}

/** Why the email is worth sending. For the approver; the buyer never sees it. */
export function Rationale({ value }: { value?: ColdRationale | null }) {
  if (!value) return null
  return (
    <dl className="rounded-lg border border-cyan-900/50 bg-cyan-950/20 p-3 text-xs grid sm:grid-cols-[7rem_1fr] gap-x-3 gap-y-1">
      <dt className="sm:col-span-2 text-cyan-300 font-medium">Why this email (not part of it)</dt>
      <dt className="text-zinc-500">Signal</dt>
      <dd className="text-zinc-300">{value.signal} {value.signal_url && <a href={value.signal_url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Source</a>}</dd>
      {value.whats_new && <><dt className="text-zinc-500">What is new</dt><dd className="text-zinc-300">{value.whats_new}</dd></>}
      {value.why_now && <><dt className="text-zinc-500">Why now</dt><dd className="text-zinc-300">{value.why_now}</dd></>}
    </dl>
  )
}

function editForm(t: ColdRow): FormSpec {
  const d = t.draft!
  const c = d.current
  const first = d.cold_step === 'first_email'
  const r = c.cold_rationale
  return {
    title: `Edit revision ${d.current_revision}`, submit: 'Save new revision', done: 'Saved. The new revision needs its own approval.',
    note: first ? 'Saving makes a new revision. An approval of the old one no longer counts.'
      : 'Saving makes a new revision. An approval of the old one no longer counts. Subject and thread stay those of the original email.',
    fields: [
      ...(first ? [{ key: 'subject', label: 'Subject', initial: c.subject ?? '', required: true, wide: true }] : []),
      { key: 'body', label: 'Email text', type: 'textarea', initial: c.body, required: true },
      { key: 'whats_new', label: 'What is new', type: 'textarea', initial: r?.whats_new ?? '', required: !first, hint: 'For you, not for the buyer' },
      { key: 'why_now', label: 'Why now', type: 'textarea', initial: r?.why_now ?? '', required: !first },
    ],
    run: async v => {
      const revision = d.current_revision + 1
      await callV1(`/drafts/${d.id}/revisions`, {
        revision, channel: 'email', recipients: c.recipients, subject: v.subject ?? c.subject, body: v.body, change_note: 'Edited in the CRM',
        rationale: { signal: r?.signal ?? t.signal, signal_url: r?.signal_url ?? t.signal_url, whats_new: v.whats_new, why_now: v.why_now },
      })
      await callV1('/approvals', { draft_id: d.id, revision })
    },
  }
}

function forms(t: ColdRow): Record<string, FormSpec> {
  const who = t.contact_name ?? t.contact_email ?? 'this person'
  return {
    confirm: {
      title: `Confirm cold outreach to ${who}`, submit: 'Confirm', done: 'Confirmed',
      note: 'Confirm that this is original cold outreach: no enquiry, referral, introduction, running conversation, proposal, tender or marketplace job. Every email still needs your approval.',
      fields: [
        { key: 'segment', label: 'Kind of buyer', type: 'select', options: optionsOf(COLD_SEGMENTS), initial: t.segment, required: true, wide: true }, ...place(t),
        { ...route, initial: t.permitted_route ?? '' },
      ],
      run: v => act(t, 'confirm', v),
    },
    decline: { title: 'Not a cold email', note: 'The draft stays as an ordinary draft without planned follow-ups.', submit: 'Save', fields: [reason], run: v => act(t, 'decline', v) },
    skip: {
      title: t.next_step === 'first_email' ? 'Drop this first email' : `Skip: ${COLD_STEPS[t.next_step as keyof typeof COLD_STEPS] ?? 'this step'}`, submit: 'Skip', done: 'Skipped',
      note: t.next_step === 'day4' ? 'Without a first follow-up there is no second one. The thread is archived later if nobody answers.' : 'Nothing is sent for this step.', fields: [reason], run: v => act(t, 'skip', v),
    },
    postpone: {
      title: 'Postpone', submit: 'Postpone', note: 'Later steps move with it, so emails never bunch up.',
      fields: [{ key: 'until', label: 'Not before', type: 'date', required: true, hint: 'Moves to the next working day of the recipient' }, reason], run: v => act(t, 'postpone', v),
    },
    pause: { title: 'Pause', submit: 'Pause', note: 'Nothing is prepared, approved or sent until you resume it.', fields: [reason], run: v => act(t, 'pause', v) },
    resume: {
      title: 'Resume', submit: 'Resume',
      note: t.replied_at ? 'The mailbox recorded a message from this person. Resume only if you read it and it was automatic. A real answer is a conversation.' : 'Eligibility is checked again and the next date is worked out afresh.',
      fields: [
        ...(t.replied_at ? [{ key: 'automatic', label: 'I read it: an automatic message, not an answer', type: 'checks' as const, options: [{ value: 'yes', label: 'Yes' }], required: true }] : []),
        ...(t.reason_code === 'location' ? place(t) : []),
        { ...reason, required: false },
      ],
      run: ({ automatic, ...v }) => act(t, 'resume', { ...v, ...(automatic && { not_a_reply: true }) }),
    },
    archive: { title: 'Archive as no response', submit: 'Archive', note: 'No message is sent. The person is not blocked and the opportunity is not lost.', fields: [reason], run: v => act(t, 'archive', v) },
    stop: { title: 'Stop this cold outreach', submit: 'Stop', done: 'Stopped', note: 'Unsent drafts are cancelled. This does not change the deal, and it does not block the person.', fields: [reason], run: v => act(t, 'stop', v) },
    reconsider: {
      title: 'Write again?', submit: 'Start a new first email', done: 'Started. Raka can prepare a first email.',
      note: 'Time passing is not a reason. This needs a new, verified business trigger that was published after the first email.',
      fields: [
        { key: 'signal', label: 'New trigger', type: 'textarea', required: true }, { key: 'signal_url', label: 'Page that shows it', required: true, wide: true },
        { key: 'published_on', label: 'Published on', type: 'date', required: true },
      ],
      run: v => act(t, 'reconsider', v),
    },
    mail: {
      title: 'Record what the mailbox received', submit: 'Record', done: 'Recorded',
      note: 'For anything the system did not notice itself. It takes effect at once. Record a real answer on the lead or deal, with what it means.',
      fields: [
        {
          key: 'kind', label: 'What arrived', type: 'select', required: true, wide: true, options: [
            { value: 'auto_reply', label: 'Out of office' }, { value: 'reply', label: 'An answer that still needs reading' }, { value: 'opt_out', label: '“No”, “stop” or another opt-out' },
            { value: 'bounce', label: 'Address does not exist' }, { value: 'delivery_problem', label: 'Other delivery problem' }, { value: 'complaint', label: 'Spam complaint' },
          ],
        },
        { key: 'return_on', label: 'First day back', type: 'date', hint: 'Leave empty if the message is not clear', when: v => v.kind === 'auto_reply' },
      ],
      run: (v, id) => callV1('/cold-outreach/mail', { kind: v.kind, cold_thread_id: t.id, provider_message_id: `manual-${id}`, ...(v.return_on && { return_on: v.return_on }) }),
    },
  }
}

const BUTTONS: Record<string, string> = {
  confirm: 'Confirm cold email', decline: 'Not a cold email', skip: 'Skip', postpone: 'Postpone', pause: 'Pause', resume: 'Resume',
  archive: 'Archive', stop: 'Stop', reconsider: 'Write again…', mail: 'Record mail…', answered: 'They answered elsewhere',
}
/** Decisions that make sense now. The database checks them again. */
function actionsFor(t: ColdRow): string[] {
  if (t.status === 'proposed') return ['confirm', ...(t.day0_at ? [] : ['decline']), 'stop', ...(t.day0_at ? ['mail'] : [])]
  if (t.status === 'active') return ['skip', ...(t.next_step === 'first_email' ? [] : ['postpone']), 'pause', ...(t.day0_at ? ['archive', 'mail', 'answered'] : []), 'stop'].filter(a => a !== 'skip' || t.next_step !== 'archive')
  if (t.status === 'paused') return [...(t.reason_code === 'send_uncertain' || t.archived_at ? [] : ['resume']), ...(t.day0_at && !t.replied_at ? ['archive'] : []), 'mail', 'stop']
  if (t.status === 'archived') return [...(t.can_reconsider ? ['reconsider'] : []), 'mail']
  return []
}

const EVENT: Record<string, string> = {
  propose: 'Marked as cold email', confirm: 'Confirmed', email_accepted: 'Email accepted by the mail server', assess: 'Second follow-up reviewed', skip: 'Step skipped',
  postpone: 'Postponed', pause: 'Paused', paused: 'Paused', resume: 'Resumed', archived: 'Archived', stopped: 'Ended', reconsider: 'New approach started', pilot_assign: 'Assigned to a pilot group',
}
const MAIL: Record<string, string> = { reply: 'Answer received', opt_out: 'Opt-out received', auto_reply: 'Automatic reply', bounce: 'Bounced', delivery_problem: 'Delivery problem', complaint: 'Spam complaint' }

function History({ t }: { t: ColdRow }) {
  const { data, error } = useLoad(useCallback(async () => {
    const [log, mail] = await Promise.all([
      crmDb().from('audit_log').select('id, occurred_at, actor, action, changes, reason').eq('entity', 'cold_thread').eq('entity_id', t.id).order('occurred_at', { ascending: false }).limit(100),
      crmDb().from('cold_mail_events').select('id, occurred_at, kind, return_on, recorded_by').eq('thread_id', t.id).order('occurred_at', { ascending: false }).limit(50),
    ])
    if (log.error || mail.error) throw new Error((log.error ?? mail.error).message)
    return [
      ...log.data.map((r: Row) => ({ key: `l${r.id}`, at: r.occurred_at, who: r.actor, what: EVENT[r.action] ?? r.action, note: [COLD_STEPS[(r.changes?.email ?? r.changes?.skipped) as keyof typeof COLD_STEPS], r.reason].filter(Boolean).join(' · ') })),
      ...mail.data.map((r: Row) => ({ key: `m${r.id}`, at: r.occurred_at, who: r.recorded_by, what: MAIL[r.kind] ?? r.kind, note: r.return_on ? `Back on ${r.return_on}` : '' })),
    ].sort((a, b) => Date.parse(b.at) - Date.parse(a.at))
    // The version changes with every decision, so the history reloads with it.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [t.id, t.version]))
  if (error) return <p className="text-xs text-red-400">The history could not be loaded: {error}</p>
  return (
    <ol className="space-y-1 text-xs" aria-label="History">
      {data?.map(e => (
        <li key={e.key} className="flex flex-wrap gap-x-2 text-zinc-400">
          <time className="text-zinc-500 w-60">{localTime(e.at, t.time_zone)}</time>
          <span className="text-zinc-200">{e.what}</span>{e.note && <span>{e.note}</span>}<span className="text-zinc-600">{e.who}</span>
        </li>
      ))}
    </ol>
  )
}

function ColdCard({ t, onChange }: { t: ColdRow; onChange: () => void }) {
  const isAdmin = useIsAdmin()
  const [open, setOpen] = useState(false)
  const [form, setForm] = useState<FormSpec | null>(null)
  const all = { ...forms(t), answered: answeredForm(t) } as Record<string, FormSpec>
  const d = t.draft
  const words = d?.current.body.trim().split(/\s+/).length ?? 0
  const when = t.status === 'paused' ? t.resume_at : t.status === 'archived' ? t.reconsider_at : t.next_at
  const askApproval = async () => {
    try { await callV1('/approvals', { draft_id: d!.id, revision: d!.current_revision }); onChange() } catch (e) { toast.error((e as Error).message) }
  }
  const facts: [string, React.ReactNode][] = [
    ['Next', <>{coldNext(t)}{when && ['active', 'paused', 'archived'].includes(t.status) && <span className="text-zinc-400"> · {t.status === 'archived' ? 'from ' : ''}{localTime(when, t.time_zone)}</span>}</>],
    ['Last sent', t.last_email ? <>{COLD_STEPS[t.last_email.step]} · {localTime(t.last_email.sent_at, t.time_zone)}</> : 'Nothing yet'],
    ['Eligible because', <>{t.signal} <a href={t.signal_url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Source</a>{t.permitted_route && <> · Route: {t.permitted_route}</>}</>],
  ]
  if (t.reason) facts.push([t.status === 'paused' ? 'Paused because' : 'Ended because', <>{COLD_REASONS[t.reason_code ?? ''] ?? t.reason_code}: {t.reason}</>])
  if (t.blocked) facts.push(['Not eligible now', <span key="b" className="text-amber-300">{t.blocked}</span>])
  if (t.skip_reason) facts.push(['Skipped', t.skip_reason])
  if (t.late_reply_at) facts.push(['Late answer', <span key="l" className="text-emerald-300">{localTime(t.late_reply_at, t.time_zone)}, after archiving</span>])
  if (t.arm) facts.push(['Pilot group', t.arm === 'A' ? 'A: no second follow-up' : 'B: second follow-up when useful'])
  if (t.assessment) facts.push(['Second follow-up', <>{t.assessment.useful ? 'Reviewed as useful' : 'Reviewed as not useful'}: {t.assessment.reason}{t.assessment.offer && <> · Offer: {t.assessment.offer}</>}</>])
  return (
    <article className="px-4 py-3 space-y-3" aria-label={`Cold email to ${t.contact_name ?? t.contact_email}`}>
      <header className="flex flex-wrap items-center gap-2">
        <h3 className="text-sm text-zinc-100">{t.contact_name ?? t.contact_email} <span className="text-zinc-400">{t.company_name && `· ${t.company_name}`}</span></h3>
        <span className={cn('rounded-full px-2 py-0.5 text-xs', TONE[t.status])}>{STATUS[t.status]}</span>
        {t.status === 'active' && t.next_step && <span className="text-xs text-zinc-400">{COLD_STEPS[t.next_step as keyof typeof COLD_STEPS]}</span>}
        <span className="text-xs text-zinc-500">{COLD_SEGMENTS[t.segment]} · {t.country ? countryName(t.country) : 'country unknown'} · owner {t.owner} · {t.accepted_count} sent</span>
        <Link href={t.deal_id ? `/dashboard/deals?id=${t.deal_id}` : `/dashboard/leads?id=${t.lead_id}`} className="ml-auto text-xs text-indigo-400 hover:underline">{t.deal_id ? 'Open deal' : 'Open lead'} →</Link>
      </header>
      <dl className="grid sm:grid-cols-[8rem_1fr] gap-x-3 gap-y-1 text-xs">
        {facts.map(([k, v]) => <div key={k} className="contents"><dt className="text-zinc-500">{k}</dt><dd className="text-zinc-300">{v}</dd></div>)}
      </dl>

      {d && (
        <div className="space-y-2">
          <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
            <p className="text-zinc-500">Revision {d.current_revision} · {words} words with signature · To: {d.current.recipients.map(r => r.address ?? t.contact_email ?? r.name).join(', ')}</p>
            {d.current.subject && <p className="text-zinc-300 font-medium">{d.current.subject}</p>}
            <p className="text-zinc-300 whitespace-pre-wrap max-h-64 overflow-y-auto">{d.current.body}</p>
          </div>
          <Rationale value={d.current.cold_rationale} />
          {isAdmin && d.approval_id && t.status === 'proposed' && <Link href="/dashboard/inbox?view=review" className="text-xs text-indigo-400 hover:underline">Confirm and approve in one step →</Link>}
          {isAdmin && d.approval_id && t.status !== 'proposed' && <DecisionButtons approval={{ id: d.approval_id, revision: d.current_revision }} onDone={onChange} approveLabel="Approve this text" approved="Approved. It goes out in the recipient's working hours." />}
          {isAdmin && (
            <div className="flex gap-2">
              <Button size="sm" variant="outline" onClick={() => setForm(editForm(t))}>Edit text</Button>
              {d.status === 'draft' && <Button size="sm" variant="outline" onClick={askApproval}>Put up for approval</Button>}
            </div>
          )}
          {d.status === 'approved' && t.due && <p className="text-xs text-zinc-500">If it was approved before a pause and did not go out, save the text again and approve the new revision.</p>}
        </div>
      )}

      {isAdmin && actionsFor(t).length > 0 && (
        <div className="flex flex-wrap gap-2">
          {actionsFor(t).map(a => <Button key={a} size="sm" variant={a === 'confirm' ? 'default' : a === 'stop' ? 'ghost' : 'outline'} onClick={() => setForm(all[a])}>{BUTTONS[a]}</Button>)}
        </div>
      )}
      <button className="flex items-center gap-1 text-xs text-zinc-400 hover:text-zinc-200" aria-expanded={open} onClick={() => setOpen(o => !o)}>
        {open ? <ChevronUp className="w-3.5 h-3.5" /> : <ChevronDown className="w-3.5 h-3.5" />} Last email and history
      </button>
      {open && (
        <div className="space-y-3">
          {t.last_email && (
            <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
              <p className="text-zinc-300 font-medium">{t.last_email.subject}</p>
              <p className="text-zinc-400 whitespace-pre-wrap max-h-48 overflow-y-auto">{t.last_email.body}</p>
            </div>
          )}
          <History t={t} />
        </div>
      )}
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={onChange} />
    </article>
  )
}

export const ColdList = ({ rows, onChange }: { rows: ColdRow[]; onChange: () => void }) => <>{rows.map(t => <ColdCard key={t.id} t={t} onChange={onChange} />)}</>

/** Every cold thread, by what it is waiting for. Opened from the Inbox. */
export function ColdPage({ data, onChange }: { data: ColdOverview | null; onChange: () => void }) {
  const params = useSearchParams()
  const router = useRouter()
  const view = (Object.hasOwn(COLD_VIEWS, params.get('show') ?? '') ? params.get('show') : 'today') as ColdView
  const threads = data?.threads ?? []
  const rows = threads.filter(t => coldViews(t).includes(view))
  return (
    <div className="p-6 max-w-5xl mx-auto space-y-4">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <Link href="/dashboard/inbox" className="text-xs text-indigo-400 hover:underline">← Inbox</Link>
          <h1 className="text-2xl font-bold text-zinc-100">Cold email</h1>
          <p className="text-zinc-400 text-sm mt-1">One next step per person. Nothing is sent without approval of the exact text. Times are local to the recipient.</p>
        </div>
        <Button variant="ghost" size="sm" onClick={onChange}><RefreshCw className="w-4 h-4" /> Refresh</Button>
      </div>
      {!data && <Panel title="Not available"><Empty>This database has no cold email threads yet. Run the upgrade 003-cold-follow-ups.sql first.</Empty></Panel>}
      {data && (
        <>
          <p className={cn('text-xs', data.settings.enabled ? 'text-zinc-400' : 'text-amber-300')}>
            {data.settings.enabled ? `On. ${data.settings.approver_key} approves.` : 'Switched off: nothing is planned, drafted, approved or sent. Settings → Cold email.'}
            {' '}Emails sent to buyers, follow-ups included: {data.volume.day} in 24 hours, {data.volume.month} in 30 days, {data.volume.year} in a year. A check against volume rules, not permission to send.
          </p>
          <nav aria-label="Cold email lists" className="flex flex-wrap rounded-lg border border-zinc-700 overflow-hidden text-xs w-fit">
            {(Object.entries(COLD_VIEWS) as [ColdView, string][]).map(([k, label]) => (
              <button key={k} aria-pressed={view === k} onClick={() => router.replace(`/dashboard/inbox?view=cold&show=${k}`, { scroll: false })}
                className={cn('px-3 py-2', view === k ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-400 hover:text-zinc-200')}>
                {label} <span className="text-zinc-500">{threads.filter(t => coldViews(t).includes(k)).length}</span>
              </button>
            ))}
          </nav>
          <section className="bg-zinc-900 border border-zinc-800 rounded-xl divide-y divide-zinc-800" aria-label={COLD_VIEWS[view]}>
            {rows.length === 0 ? <Empty>Nothing here.</Empty> : <ColdList rows={rows} onChange={onChange} />}
          </section>
        </>
      )}
    </div>
  )
}
