'use client'

import { useCallback, useState } from 'react'
import { AlertTriangle, CheckCircle2 } from 'lucide-react'
import { useLoad, type Row } from '@/lib/crm-db'
import { callV1 } from '@/lib/v1-client'
import { countryName } from '@/lib/commercial'
import { COLD_SEGMENTS } from '@/lib/cold-outreach'
import { parsePlan, planText, rate, sides } from '@/lib/outreach'
import { FormDialog, Panel, Spinner, type FormSpec } from '@/components/crm/ui'
import { PauseNotice } from '@/components/crm/review-queue'
import { SenderIdentities } from '@/components/crm/sender-identities'
import { COUNTRY_OPTIONS } from '@/components/crm/classification'
import { Button } from '@/components/ui/button'
import { cn } from '@/lib/utils'

const patch = (body: Row) => callV1('/outreach/settings', body, 'PATCH')
const when = (iso?: string | null) => (iso ? new Date(iso).toLocaleString('en-GB', { timeZone: 'Asia/Jakarta', dateStyle: 'medium', timeStyle: 'short' }) : 'never')
const words = (text: string) => text.split(/[\s,]+/).filter(Boolean)
const MODES: Record<string, string> = { off: 'Off', controlled_test: 'Controlled test: only our own inboxes', live: 'Live: real prospects' }
const STAGES: [string, string][] = [['local', 'Set up'], ['controlled_test', 'Controlled test'], ['live', 'Live outreach']]
const BASIS = [
  { value: 'dns', label: 'Looked up in public DNS' }, { value: 'document', label: 'A written answer or published page' }, { value: 'received_message', label: 'Headers of a message that arrived' },
  { value: 'observed', label: 'Seen working in a controlled test' }, { value: 'simulated', label: 'Only simulated (does not count)' },
]
// Evidence about one sender address. On a route that names its server it is recorded per address.
const PER_SENDER = ['sender_identity', 'direct_reply']
const CHECKED = ['receiving_terms', 'provider_terms', 'spf', 'dkim', 'dmarc', 'auth_received', 'reply_test', 'bounce_test', 'optout_test', 'lark_approval']

/** Settings → Cold email, on top: what is ready, what is missing and who fixes it. */
export function OutreachSettings() {
  const [form, setForm] = useState<FormSpec | null>(null)
  const { data, error, reload } = useLoad(useCallback(() => callV1<{ data: Row }>('/outreach/readiness', undefined, 'GET').then(r => r.data), []))
  if (error && !data) return <p className="text-sm text-red-400 py-4">Outreach readiness could not be loaded: {error}</p>
  if (!data) return <Spinner />
  const { routes, markets, control, plan, work, health, senders } = data
  const out: Row = routes.find((r: Row) => r.purpose === 'prospecting')
  const yes = [{ value: 'yes', label: 'Yes' }]

  const routeForm = (r: Row): FormSpec => ({
    title: r.purpose === 'prospecting' ? 'Outreach route' : 'Ordinary correspondence', submit: 'Save',
    note: r.purpose === 'prospecting' ? 'A different provider, server, domain or mailbox switches the route off, withdraws open approvals and needs new evidence. Passwords do not belong here: they stay in the agent service.' : 'Leave the senders empty to keep using the addresses of the agent service.',
    fields: [
      { key: 'provider', label: r.purpose === 'prospecting' ? 'Provider that sends' : 'Provider', initial: r.provider ?? '', hint: r.purpose === 'prospecting' ? 'Not Hostinger: it may receive answers, not send outreach' : undefined },
      ...(r.purpose === 'prospecting' ? [
        { key: 'smtp_host', label: 'Sending server', initial: r.smtp_host ?? '', hint: 'For example smtp.bulko.io' },
        { key: 'sender_domain', label: 'Verified sending domain', initial: r.sender_domain ?? '' },
        { key: 'inbound_provider', label: 'Provider that receives answers', initial: r.inbound_provider ?? '' },
        { key: 'inbox_mode', label: 'Inbox for answers', type: 'select' as const, options: [{ value: 'dedicated', label: 'A mailbox for outreach only' }, { value: 'shared', label: 'The shared mailbox of ordinary mail' }], initial: r.inbox_mode ?? 'dedicated', required: true },
      ] : []),
      { key: 'mailbox', label: 'Mailbox that receives answers', initial: r.mailbox ?? '' },
      ...(r.purpose === 'prospecting' ? [
        { key: 'reserved_addresses', label: 'Reserved addresses', type: 'textarea' as const, initial: r.reserved_addresses.join('\n'), hint: 'No agent can send from these, for example the founder’s and the general address. One per line.' },
      ] : [
        { key: 'senders', label: 'Sender addresses', type: 'textarea' as const, initial: r.senders.map((s: Row) => [s.owner, s.address, s.reply_to].join(' | ')).join('\n'), hint: 'One per line: raka | raka@example.com | replies@example.com (owner, sender, reply address)' },
      ]),
      ...(r.purpose === 'prospecting' ? [
        { key: 'test_recipients', label: 'Our own test inboxes', type: 'textarea' as const, initial: r.test_recipients.join('\n'), hint: 'In controlled test, nothing reaches any other address' },
        { key: 'daily_limit', label: 'Most emails in 24 hours', type: 'number' as const, initial: String(r.daily_limit), required: true },
        { key: 'min_gap_minutes', label: 'Minutes between emails', type: 'number' as const, initial: String(r.min_gap_minutes), required: true },
        { key: 'approval_days', label: 'An approval is valid for days', type: 'number' as const, initial: String(r.approval_days), required: true },
      ] : []),
    ],
    run: async v => {
      if (r.purpose === 'prospecting') return patch({ route: { ...v, key: r.key, reserved_addresses: words(v.reserved_addresses), test_recipients: words(v.test_recipients) } })
      const senders = v.senders.split('\n').map(l => l.trim()).filter(Boolean).map(l => (l.includes('|') ? l.split('|').map(x => x.trim()) : words(l)))
      const bad = senders.find(s => s.length < 2 || !s[1].includes('@'))
      if (bad) throw new Error(`“${bad.join(' ')}” needs an owner and an address`)
      await patch({ route: { ...v, key: r.key, senders: senders.map(([owner, address, reply_to]) => ({ owner, address, reply_to })) } })
    },
  })
  const checkForm = (q: Row, sender?: string): FormSpec => ({
    title: sender ? `${q.label}: ${sender}` : q.label, submit: 'Record evidence', note: `${q.fix}. Evidence counts for this provider and ${sender ? 'address' : 'domain'} only, and expires.`,
    fields: [
      { key: 'status', label: 'Result', type: 'select', options: [{ value: 'pass', label: 'In order' }, { value: 'fail', label: 'Not in order' }], required: true },
      { key: 'basis', label: 'How you know', type: 'select', options: BASIS, required: true },
      { key: 'evidence', label: 'What you saw', type: 'textarea', required: true, hint: 'No passwords and no addresses of buyers' },
      { key: 'source_url', label: 'Link', wide: true },
    ],
    run: v => patch({ check: { ...v, route_key: out.key, key: q.key, ...(sender && { sender }) } }),
  })
  const modeForm = (mode: string): FormSpec => ({
    title: mode === 'live' ? 'Launch outreach to real prospects' : mode === 'off' ? 'Switch outreach off' : 'Start the controlled test', submit: mode === 'live' ? 'Launch' : mode === 'off' ? 'Switch off' : 'Start',
    note: mode === 'live' ? 'From now on, emails approved one by one reach real people. This is your decision; no passed test makes it for you.' : mode === 'off' ? 'Nothing leaves this route. Answers are still read.' : 'Approved emails leave only to our own test inboxes.',
    fields: [
      ...(mode === 'live' ? [{ key: 'sure', label: 'I read the evidence and decide to launch', type: 'checks' as const, options: yes, required: true }] : []),
      { key: 'reason', label: mode === 'live' ? 'Launch decision' : 'Reason', type: 'textarea', required: mode === 'live' },
    ],
    run: v => patch({ mode: { route: out.key, mode, reason: v.reason } }),
  })
  const marketForm = (m?: Row): FormSpec => ({
    title: m ? `Email rules: ${countryName(m.country)}` : 'Review a country', submit: 'Save review',
    note: 'Read the official sources, or ask a lawyer. A public address is not a permission. Nobody in a country without a review is written to.',
    fields: [
      ...(m ? [] : [{ key: 'country', label: 'Country', type: 'select' as const, options: COUNTRY_OPTIONS, required: true }]),
      { key: 'status', label: 'Decision', type: 'select', options: [{ value: 'allowed', label: 'Allowed under the conditions below' }, { value: 'blocked', label: 'Blocked' }], initial: m?.status === 'unreviewed' ? '' : m?.status ?? '', required: true },
      { key: 'requires_permission', label: 'Who may be written to', type: 'select', options: [{ value: 'true', label: 'Only people with recorded permission' }, { value: 'false', label: 'Also published business addresses' }], initial: String(m?.requires_permission ?? true), required: true },
      { key: 'conditions', label: 'Conclusion and conditions', type: 'textarea', initial: m?.conditions ?? '', required: true },
      { key: 'sources', label: 'Official sources', type: 'textarea', initial: (m?.sources ?? []).join('\n'), required: true, hint: 'One link per line' },
      { key: 'expires_at', label: 'Review again on', type: 'date', initial: m?.expires_at?.slice(0, 10) ?? '', required: true },
    ],
    run: v => patch({ market: { ...v, country: m?.country ?? v.country, requires_permission: v.requires_permission === 'true', sources: words(v.sources) } }),
  })
  const controlForm: FormSpec = {
    title: 'Draft preparation and weekly plan', submit: 'Save',
    note: 'When on, Raka prepares one first email for each qualified prospect and puts it into the review queue. Nothing is sent without your approval. The plan is only a comparison: saving it starts no search.',
    fields: [
      { key: 'draft_preparation', label: 'Prepare first emails', type: 'select', options: [{ value: 'false', label: 'Off' }, { value: 'true', label: 'On' }], initial: String(control.draft_preparation), required: true, wide: true },
      { key: 'drafts_per_day', label: 'New companies per day', type: 'number', initial: String(control.drafts_per_day), required: true },
      { key: 'max_waiting', label: 'Stop preparing when this many wait', type: 'number', initial: String(control.max_waiting), required: true },
      { key: 'plan', label: 'Companies per week', type: 'textarea', initial: planText(control.pilot_plan), required: true, hint: `Name | ${Object.keys(COLD_SEGMENTS).join(', ')} | countries | number` },
    ],
    run: async v => {
      const pilot_plan = parsePlan(v.plan, Object.keys(COLD_SEGMENTS))
      if (typeof pilot_plan === 'string') throw new Error(pilot_plan)
      await patch({ control: { draft_preparation: v.draft_preparation === 'true', drafts_per_day: Number(v.drafts_per_day), max_waiting: Number(v.max_waiting), pilot_plan } })
    },
  }
  const attention: [string, number, string | null][] = [
    ['Emails waiting for approval', work.pending_approvals, work.oldest_approval_at], ['Sends without a clear outcome', work.uncertain_sends, null], ['Sends that stopped halfway', work.stuck_reservations, null],
    ['Events not delivered to the agent service', work.undelivered_events, work.oldest_event_at], ['Settled by hand in 7 days', work.settled_by_hand, null],
  ]
  return (
    <div className="space-y-4 pt-2">
      <PauseNotice state={data.state} onChange={reload} />
      <Panel title="Outreach readiness" hint={`${MODES[out.mode]}. ${out.used_today} of ${out.daily_limit} emails in the last 24 hours.`}
        action={(
          <div className="flex flex-wrap gap-2">
            <Button size="sm" variant="outline" onClick={() => setForm(routeForm(out))}>Provider and addresses</Button>
            {out.mode === 'off' && <Button size="sm" disabled={!out.ready.controlled_test} onClick={() => setForm(modeForm('controlled_test'))}>Start controlled test</Button>}
            {out.mode === 'controlled_test' && <Button size="sm" disabled={!out.ready.live} onClick={() => setForm(modeForm('live'))}>Launch…</Button>}
            {out.mode !== 'off' && <Button size="sm" variant="outline" onClick={() => setForm(modeForm('off'))}>Switch off</Button>}
          </div>
        )}>
        <dl className="px-4 pt-3 grid sm:grid-cols-[11rem_1fr] gap-x-3 gap-y-1 text-xs">
          {sides(out.requirements).map(s => (
            <div key={s.key} className="contents"><dt className="text-zinc-500">{s.label}</dt>
              <dd className={s.open ? 'text-amber-300' : 'text-emerald-300'}>{s.open ? `${s.open} of ${s.total} open. Next: ${s.next?.fix} (${s.next?.owner}).` : 'In order'}{s.checked_at && <span className="text-zinc-500"> Last evidence {when(s.checked_at)}.</span>}</dd></div>
          ))}
        </dl>
        <p className="px-4 pt-3 text-xs text-zinc-400">{out.provider ? `Sends: ${out.provider}${out.smtp_host ? ` (${out.smtp_host})` : ''} as ${out.senders.filter((s: Row) => s.enabled).map((s: Row) => `${s.display_name ?? s.owner} <${s.address}>`).join(', ') || 'nobody yet'}. Answers: ${out.mailbox ?? 'no mailbox'}${out.inbound_provider ? ` at ${out.inbound_provider}` : ''}, ${out.inbox_mode === 'shared' ? 'shared with ordinary mail' : 'for outreach only'}.` : 'No outreach provider is chosen. Ordinary correspondence keeps its own route.'}</p>
        {STAGES.map(([stage, label]) => (
          <div key={stage} className="px-4 py-3">
            <h3 className={cn('text-xs font-semibold', out.ready[stage] ? 'text-emerald-300' : 'text-zinc-300')}>{label}: {out.ready[stage] ? 'complete' : 'not complete'}</h3>
            <ul className="divide-y divide-zinc-800">
              {out.requirements.filter((q: Row) => q.stage === stage).map((q: Row) => (
                <li key={q.key} className="py-2 flex flex-wrap items-start gap-x-3 gap-y-1 text-xs">
                  {q.problem ? <AlertTriangle className="w-4 h-4 text-amber-400 shrink-0" aria-label="Missing" /> : <CheckCircle2 className="w-4 h-4 text-emerald-400 shrink-0" aria-label="In order" />}
                  <div className="flex-1 min-w-48 space-y-0.5">
                    <p className="text-zinc-200">{q.label}</p>
                    {q.problem && <p className="text-amber-300">{q.problem}. <span className="text-zinc-400">{q.fix} ({q.owner}).</span></p>}
                    {q.last && <p className="text-zinc-500 break-words">{q.last.evidence} · {BASIS.find(b => b.value === q.last.basis)?.label} · {when(q.last.checked_at)}, valid until {q.last.expires_at.slice(0, 10)}{q.last.source_url && <> · <a className="text-indigo-400 underline" href={q.last.source_url} target="_blank" rel="noreferrer">Source</a></>}</p>}
                  </div>
                  {(CHECKED.includes(q.key) || (PER_SENDER.includes(q.key) && !out.smtp_host)) && <Button size="sm" variant="ghost" onClick={() => setForm(checkForm(q))}>Record evidence</Button>}
                </li>
              ))}
            </ul>
          </div>
        ))}
      </Panel>
      <SenderIdentities route={out} senders={senders} onForm={setForm}
        onCheck={(key, address) => setForm(checkForm(out.requirements.find((q: Row) => q.key === key), address))} />
      <Panel title="Needs attention" hint="What waits, and for how long.">
        <dl className="px-4 py-3 grid sm:grid-cols-[18rem_1fr] gap-x-3 gap-y-1 text-xs">
          {attention.map(([label, n, since]) => <div key={label} className="contents"><dt className="text-zinc-500">{label}</dt><dd className={n && label !== 'Settled by hand in 7 days' ? 'text-amber-300' : 'text-zinc-300'}>{n}{n > 0 && since && `, oldest from ${when(since)}`}</dd></div>)}
          {routes.map((r: Row) => { const h = health.find((x: Row) => x.route_key === r.key); return <div key={r.key} className="contents"><dt className="text-zinc-500">Mailbox: {r.key}</dt><dd className={!h || h.stale ? 'text-amber-300' : 'text-zinc-300'}>{h ? `last read ${when(h.last_ok_at)}${h.error_code ? ` · last error ${h.error_code}` : ''}` : 'no reading reported'}</dd></div> })}
        </dl>
        <div className="px-4 pb-3"><Button size="sm" variant="outline" onClick={() => setForm(routeForm(routes.find((r: Row) => r.purpose === 'correspondence')))}>Correspondence addresses</Button></div>
      </Panel>
      <DeliveryReports reports={data.reports} needed={out.requirements.some((q: Row) => q.key === 'webhook')} onForm={setForm} />
      <Panel title="Countries" hint="Email rules somebody reviewed. Working calendars are below." action={<Button size="sm" variant="outline" onClick={() => setForm(marketForm())}>Review a country</Button>}>
        <ul className="divide-y divide-zinc-800">{markets.map((m: Row) => (
          <li key={m.country} className="px-4 py-2.5 flex flex-wrap items-center gap-3 text-xs">
            <span className="text-zinc-200 w-32">{countryName(m.country)}</span>
            <span className="flex-1 min-w-48 text-zinc-400">
              <span className={m.status === 'allowed' ? 'text-emerald-300' : 'text-amber-300'}>{m.status === 'allowed' ? `Allowed until ${m.expires_at.slice(0, 10)}, ${m.requires_permission ? 'with permission only' : 'published business addresses too'}` : m.status === 'blocked' ? 'Blocked' : 'Not reviewed: nobody is written to'}</span>
              {m.conditions && <span className="block">{m.conditions}</span>}{m.calendar && <span className="block text-amber-300">Calendar: {m.calendar}</span>}
            </span>
            <Button size="sm" variant="ghost" onClick={() => setForm(marketForm(m))}>{m.status === 'unreviewed' ? 'Review' : 'Edit'}</Button>
          </li>
        ))}</ul>
      </Panel>
      <Panel title="Weekly plan" hint={`${control.draft_preparation ? `Raka prepares up to ${control.drafts_per_day} first emails a day, and stops while ${control.max_waiting} wait.` : 'Preparing first emails is off.'} Nothing here starts a search.`}
        action={<Button size="sm" variant="outline" onClick={() => setForm(controlForm)}>Change</Button>}>
        <ul className="divide-y divide-zinc-800">{(plan.lines ?? []).map((l: Row) => (
          <li key={l.label} className="px-4 py-2.5 text-xs text-zinc-300">
            {l.label}: {l.per_week} a week. {l.qualified_waiting} qualified and not yet written to.
            <span className="block text-zinc-500">{l.profiles.length ? `Search profiles for these countries: ${l.profiles.map((p: Row) => `${p.name} (${p.status})`).join(', ')}` : <span className="text-amber-300">No search profile covers these countries, so an empty list means nobody searched.</span>}{l.markets_ready.length < l.countries.length && ` Not reviewed yet: ${l.countries.filter((c: string) => !l.markets_ready.includes(c)).join(', ')}.`}</span>
          </li>
        ))}</ul>
      </Panel>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </div>
  )
}

const EVENTS: Record<string, string> = { delivered: 'Delivered', bounced: 'Bounced', complained: 'Reported as spam', unsubscribed: 'Unsubscribed' }
/** What the sending provider reported, and what did not get through. */
function DeliveryReports({ reports: p, needed, onForm }: { reports: Row; needed: boolean; onForm: (f: FormSpec) => void }) {
  if (!needed && !p.webhook) return null
  const hook = p.webhook
  const byHand: FormSpec = {
    title: 'Enter a delivery report', submit: 'Apply', note: 'For something you see in the provider’s dashboard that never arrived here. It has the same effect as the report itself: an unsubscribe or a complaint blocks the person.',
    fields: [
      { key: 'type', label: 'What happened', type: 'select', options: Object.entries(EVENTS).map(([value, label]) => ({ value, label })), required: true },
      { key: 'bounce_type', label: 'Kind of bounce', type: 'select', options: [{ value: 'hard', label: 'Hard: the address does not exist' }, { value: 'soft', label: 'Soft: temporary' }, { value: 'block', label: 'Blocked by their server' }, { value: 'expired', label: 'Gave up after retries' }], hint: 'Only for a bounce' },
      { key: 'address', label: 'Email address', required: true }, { key: 'message_id', label: 'Message ID', hint: 'If the dashboard shows one' },
    ],
    run: v => callV1('/outreach/events', v),
  }
  const dismiss = (e: Row): FormSpec => ({
    title: 'Set this report aside', submit: 'Set aside', note: 'It changes nothing for the person. Write down what you found.', fields: [{ key: 'reason', label: 'What you found', type: 'textarea', required: true }],
    run: v => callV1(`/outreach/events/${e.id}`, { action: 'dismiss', reason: v.reason }),
  })
  const replay = (e: Row): FormSpec => ({ title: 'Try again', submit: 'Try again', fields: [], run: () => callV1(`/outreach/events/${e.id}`, { action: 'replay' }) })
  const d = p.last_30_days
  const row = (label: string, value: string, warn = false) => <div key={label} className="contents"><dt className="text-zinc-500">{label}</dt><dd className={warn ? 'text-amber-300' : 'text-zinc-300'}>{value}</dd></div>
  return (
    <Panel title="Delivery reports" hint="What the sending provider says about each email. “Delivered” means the recipient’s server took it, not that it reached the inbox."
      action={<Button size="sm" variant="outline" onClick={() => onForm(byHand)}>Enter by hand</Button>}>
      <dl className="px-4 py-3 grid sm:grid-cols-[18rem_1fr] gap-x-3 gap-y-1 text-xs">
        {row('Webhook secret', p.configured ? 'stored on the server' : 'missing: every report is refused', !p.configured)}
        {row('Last test event', when(hook?.last_test_at), !hook?.last_test_at)}
        {row('Last report', hook?.last_event_at ? when(hook.last_event_at) : 'none yet. That is normal while nothing is sent')}
        {hook?.rejected > 0 && row('Refused requests', `${hook.rejected}, last ${when(hook.last_rejected_at)} (${hook.last_rejected_code}). If you just changed the secret, enter the new one here too`, (hook.last_rejected_at ?? '') > (hook.last_event_at ?? hook.last_test_at ?? ''))}
        {row('Could not be processed', `${p.failed}${p.failed ? `, oldest from ${when(p.oldest_failed_at)}. New outreach waits` : ''}`, p.failed > 0)}
        {row('Accepted over a day ago without a report', p.without_report ? `${p.without_report}. Compare with the provider’s dashboard; it may have switched the webhook off after repeated failures` : '0', p.without_report > 0)}
        {row('Last 30 days', `${d.accepted} accepted by the provider: ${d.delivered} delivered, ${d.delayed} delayed or blocked, ${d.bounced} refused, ${d.complained} complaints, ${d.unknown} without a report`)}
      </dl>
      {p.open.length > 0 && (
        <ul className="divide-y divide-zinc-800 border-t border-zinc-800">{p.open.map((e: Row) => (
          <li key={e.id} className="px-4 py-2.5 flex flex-wrap items-center gap-3 text-xs">
            <span className="flex-1 min-w-48 text-zinc-300 break-words">{EVENTS[e.type] ?? e.type}{e.bounce_type && ` (${e.bounce_type})`} · {e.address ?? 'no address'} · {when(e.received_at)}
              <span className="block text-amber-300">{e.state === 'failed' ? `Not processed after ${e.tries} tries (${e.error_code})` : 'We know neither this message nor this address'}</span></span>
            <Button size="sm" variant="ghost" onClick={() => onForm(replay(e))}>Try again</Button>
            <Button size="sm" variant="ghost" onClick={() => onForm(dismiss(e))}>Set aside</Button>
          </li>
        ))}</ul>
      )}
    </Panel>
  )
}

const COUNTS: [string, string][] = [
  ['researched', 'Researched'], ['qualified', 'Qualified'], ['contacted', 'Contacted'], ['accepted', 'Emails accepted'], ['hard_bounces', 'Hard bounces'], ['opt_outs', 'Opt-outs'],
  ['positive_replies', 'Interested people'], ['meetings_held', 'Qualified meetings'], ['priced_scopes', 'Priced scopes'], ['paid_work', 'Paid work'],
]
/** Reports: the last seven days of outreach, by country and kind of buyer. */
export function WeeklyOutreach() {
  const { data, error } = useLoad(useCallback(() => callV1<{ data: Row }>('/outreach/weekly', undefined, 'GET').then(r => r.data), []))
  if (error || !data) return null
  const { total: t, groups, synthetic, unknown } = data
  return (
    <Panel title="Outreach, last 7 days" hint="Companies, people and deals count once each. “Accepted” means the mail server took it, not that it reached the inbox.">
      <div className="overflow-x-auto">
        <table className="w-full text-xs tabular-nums">
          <thead className="text-zinc-400"><tr><th scope="col" className="text-left font-medium px-4 py-2">Market</th>{COUNTS.map(([k, l]) => <th key={k} scope="col" className="text-right font-medium px-2 py-2">{l}</th>)}</tr></thead>
          <tbody className="divide-y divide-zinc-800 text-zinc-200">
            {groups.map((g: Row) => <tr key={`${g.country}${g.segment}`}><th scope="row" className="text-left font-normal px-4 py-1.5">{g.country ? countryName(g.country) : 'Country unknown'}<span className="block text-zinc-500">{g.segment ? COLD_SEGMENTS[g.segment as keyof typeof COLD_SEGMENTS] : 'Research'}</span></th>{COUNTS.map(([k]) => <td key={k} className="text-right px-2 py-1.5">{g.counts[k] ?? 0}</td>)}</tr>)}
            <tr className="font-semibold"><th scope="row" className="text-left px-4 py-1.5">All</th>{COUNTS.map(([k]) => <td key={k} className="text-right px-2 py-1.5">{t[k]}</td>)}</tr>
          </tbody>
        </table>
      </div>
      <p className="px-4 py-3 text-xs text-zinc-500">
        Interested: {rate(t.positive_replies, t.contacted)}. Hard bounces: {rate(t.hard_bounces, t.contacted)}. Opt-outs: {rate(t.opt_outs, t.contacted)}.
        {' '}Inbox placement: unknown. Answers still to read: {unknown.unclassified_replies}. Sends without a clear outcome: {unknown.unsettled_sends}.
        {' '}Not counted above: {synthetic.leads} simulated leads, {synthetic.test_threads} test threads.
      </p>
    </Panel>
  )
}
