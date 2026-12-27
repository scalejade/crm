'use client'

import { useCallback, useState } from 'react'
import { toast } from 'sonner'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import { callV1 } from '@/lib/v1-client'
import { countryName, formatMoney } from '@/lib/commercial'
import { COLD_SEGMENTS, parseHolidays } from '@/lib/cold-outreach'
import { Empty, FormDialog, Panel, Spinner, type FormSpec } from '@/components/crm/ui'
import { COUNTRY_OPTIONS, optionsOf } from '@/components/crm/classification'
import { Button } from '@/components/ui/button'

const patch = (body: Row) => callV1('/cold-outreach/settings', body, 'PATCH')
const WEEKDAYS = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']
const NUMBERS: [string, string, string][] = [
  ['first_review', 'First follow-up', 'Working days after the first email'],
  ['second_review', 'Second follow-up review', 'Working days after the first email'],
  ['second_gap', 'Gap after the first follow-up', 'At least 6 working days'],
  ['archive_after', 'Archive if silent', 'Working days after the first email'],
  ['archive_gap', 'Gap before archiving', 'At least 5 working days after the last email'],
  ['reconsider_after', 'May be reconsidered', 'Working days after the first email'],
  ['observe_days', 'Pilot window', 'Working days after the first email'],
]

/** Settings → Cold email: the switch, the dates, the working calendars and the pilot. */
export function ColdSettings() {
  const [form, setForm] = useState<FormSpec | null>(null)
  const { data, error, reload } = useLoad(useCallback(async () => {
    const [{ data: d }, members] = await Promise.all([
      callV1<{ data: { settings: Row; calendars: Row[]; holidays: Row[]; pilot: Row | null } }>('/cold-outreach/settings', undefined, 'GET'),
      crmDb().from('team_members').select('key, display_name').eq('kind', 'human').eq('active', true).eq('can_approve', true).order('key'),
    ])
    return { ...d, admins: (members.data ?? []) as Row[] }
  }, []))
  if (error) return <p className="text-sm text-red-400 py-4">Could not be loaded: {error}</p>
  if (!data) return <Spinner />
  const { settings: s, calendars, holidays, pilot, admins } = data
  const change = async (body: Row, done: string) => {
    try { await patch(body); toast.success(done); reload() } catch (e) { toast.error((e as Error).message) }
  }
  const calendar = (c?: Row): FormSpec => ({
    title: c ? `Working calendar: ${countryName(c.country)}` : 'Add a country', submit: 'Save calendar',
    note: 'Use the official list of public holidays. Outside the dates you enter here, nothing is planned or sent for this country.',
    fields: [
      ...(c ? [] : [{ key: 'country', label: 'Country', type: 'select' as const, options: COUNTRY_OPTIONS, required: true, wide: true }]),
      { key: 'covered_from', label: 'Complete from', type: 'date', initial: c?.covered_from ?? '', required: true },
      { key: 'covered_through', label: 'Complete through', type: 'date', initial: c?.covered_through ?? '', required: true },
      { key: 'weekend', label: 'Days off every week', type: 'checks', initial: (c?.weekend ?? [6, 7]).join(','), options: WEEKDAYS.map((d, i) => ({ value: String(i + 1), label: d })), required: true },
      { key: 'holidays', label: 'Public holidays', type: 'textarea', hint: 'One per line: 2027-01-01 New Year', initial: holidays.filter(h => h.country === c?.country).map(h => `${h.day} ${h.name}`).join('\n') },
      { key: 'hold_reason', label: 'Hold this market because', type: 'textarea', initial: c?.hold_reason ?? '', hint: 'While this is filled in, nothing goes out to this country' },
    ],
    run: async v => {
      const list = parseHolidays(v.holidays)
      if (typeof list === 'string') throw new Error(list)
      await patch({ calendar: { country: c?.country ?? v.country, covered_from: v.covered_from, covered_through: v.covered_through, weekend: v.weekend.split(',').map(Number), holidays: list, hold_reason: v.hold_reason } })
    },
  })
  const dates: FormSpec = {
    title: 'Dates and limits', submit: 'Save', note: 'Applies to dates planned from now on.',
    fields: [
      { key: 'approver_key', label: 'Who approves cold emails', type: 'select', options: admins.map(a => ({ value: a.key, label: a.display_name })), initial: s.approver_key ?? '', required: true, wide: true, hint: 'Only this person. Other admins cannot approve them.' },
      ...NUMBERS.map(([key, label, hint]) => ({ key, label, hint, type: 'number' as const, initial: String(s[key]), required: true })),
      { key: 'max_emails', label: 'Most emails per person', type: 'number', initial: String(s.max_emails), required: true, hint: '3 at most, the first one included' },
      { key: 'send_from', label: 'Send from', initial: s.send_from.slice(0, 5), required: true, hint: 'Recipient\'s time' },
      { key: 'send_until', label: 'Send until', initial: s.send_until.slice(0, 5), required: true, hint: 'Recipient\'s time' },
    ],
    run: v => patch({ settings: v }),
  }
  const startPilot: FormSpec = {
    title: 'Start a pilot', submit: 'Start', done: 'Pilot started',
    note: 'From now on, companies in this group whose second follow-up was reviewed as useful are split at random: group A gets none, group B may get one. Earlier companies are not added. The report is under Reports.',
    fields: [{ key: 'segment', label: 'Kind of buyer', type: 'select', options: optionsOf(COLD_SEGMENTS), required: true, wide: true }], run: v => patch({ pilot: { segment: v.segment } }),
  }
  return (
    <div className="space-y-4 pt-2">
      <Panel title="Cold email follow-ups" hint="Switching on adds nobody and catches up on nothing. Switching off stops planning, drafting, approval and sending at once."
        action={(
          <Button size="sm" variant={s.enabled ? 'outline' : 'default'} onClick={() => {
            if (!s.enabled && !confirm('Switch cold email follow-ups on? Go through the pre-launch checklist in the operator guide first.')) return
            void change({ settings: { enabled: !s.enabled } }, s.enabled ? 'Switched off' : 'Switched on')
          }}>{s.enabled ? 'Switch off' : 'Switch on'}</Button>
        )}>
        <dl className="px-4 py-3 grid sm:grid-cols-[14rem_1fr] gap-x-3 gap-y-1 text-xs">
          <dt className="text-zinc-500">State</dt><dd className={s.enabled ? 'text-emerald-300' : 'text-zinc-300'}>{s.enabled ? 'On' : 'Off'}</dd>
          <dt className="text-zinc-500">Approver</dt><dd className="text-zinc-300">{admins.find(a => a.key === s.approver_key)?.display_name ?? 'The admin who switches it on'}</dd>
          {NUMBERS.map(([k, label, hint]) => <div key={k} className="contents"><dt className="text-zinc-500">{label}</dt><dd className="text-zinc-300">{s[k]} <span className="text-zinc-500">· {hint.toLowerCase()}</span></dd></div>)}
          <dt className="text-zinc-500">Sending hours</dt><dd className="text-zinc-300">{s.send_from.slice(0, 5)} to {s.send_until.slice(0, 5)}, recipient&apos;s time</dd>
        </dl>
        <div className="px-4 pb-3"><Button size="sm" variant="outline" onClick={() => setForm(dates)}>Change</Button></div>
      </Panel>
      <Panel title="Working calendars" hint="A country without a complete calendar is not written to." action={<Button size="sm" variant="outline" onClick={() => setForm(calendar())}>Add country</Button>}>
        {calendars.length === 0 && <Empty>No countries yet.</Empty>}
        <ul className="divide-y divide-zinc-800">
          {calendars.map(c => (
            <li key={c.country} className="px-4 py-2.5 flex flex-wrap items-center gap-3 text-xs">
              <span className="text-zinc-200 w-32">{countryName(c.country)}</span>
              <span className="text-zinc-400 flex-1">{c.covered_through ? `${c.covered_from} to ${c.covered_through} · ${holidays.filter(h => h.country === c.country).length} holidays` : 'No dates yet'}
                {c.hold_reason && <span className="block text-amber-300">On hold: {c.hold_reason}</span>}</span>
              <Button size="sm" variant="ghost" onClick={() => setForm(calendar(c))}>Edit</Button>
            </li>
          ))}
        </ul>
      </Panel>
      <Panel title="Pilot" hint="Does a second follow-up help? One group of buyers at a time."
        action={pilot
          ? <Button size="sm" variant="outline" onClick={() => { if (confirm('End the pilot? Companies already assigned stay in their group, and their windows still finish.')) void change({ pilot: { segment: null } }, 'Pilot ended') }}>End pilot</Button>
          : <Button size="sm" variant="outline" disabled={!s.enabled} onClick={() => setForm(startPilot)}>Start pilot</Button>}>
        <Empty>{pilot ? `Running for ${COLD_SEGMENTS[pilot.segment as keyof typeof COLD_SEGMENTS]} since ${String(pilot.started_at).slice(0, 10)}.` : 'No pilot is running.'}</Empty>
      </Panel>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </div>
  )
}

const ROWS: [key: string, label: string][] = [
  ['assigned', 'Companies assigned'], ['observed', 'Window finished'], ['pending', 'Window still open'],
  ['positive', 'With a positive answer'], ['met', 'With a qualified meeting'], ['meetings', 'Qualified meetings'], ['replied', 'With any answer'], ['late_replies', 'Answered after archiving'],
  ['emails', 'Emails accepted'], ['second_follow_ups', 'Second follow-ups accepted'], ['without_second_follow_up', 'Without a second follow-up'], ['skipped', 'Second follow-up skipped'],
  ['opportunities', 'Opportunities'], ['won', 'Won in the window'], ['won_later', 'Won later'],
  ['opt_outs', 'Opted out'], ['complaints', 'Complained'], ['bounces', 'Bounced'], ['incomplete', 'With missing data'], ['calendar_unknown', 'Window on an incomplete calendar'],
]

/** Reports: the pilot, by the group each company was assigned to. */
export function PilotReport() {
  const { data, error } = useLoad(useCallback(() => rpc<Row | null>('cold_pilot_report', { p_pilot: null }), []))
  // No pilot, or a database without one: nothing to show.
  if (error || !data) return null
  const { pilot, arms, not_assigned: left, merged_conflicts: merged } = data
  const share = (n: number, of: number) => (of ? `${n} of ${of} (${Math.round((n / of) * 100)}%)` : 'No finished windows yet')
  const money = (v: Row) => Object.entries(v).map(([cur, x]) => (cur === 'none' ? `${x} (no currency)` : formatMoney(Number(x), cur))).join(', ') || '—'
  const small = Math.min(arms.A.observed, arms.B.observed) < 100
  const cell = 'px-4 py-1.5'
  return (
    <Panel title="Cold email pilot: is a second follow-up worth it?"
      hint={`${COLD_SEGMENTS[pilot.segment as keyof typeof COLD_SEGMENTS]}, since ${String(pilot.started_at).slice(0, 10)}${pilot.ended_at ? `, ended ${String(pilot.ended_at).slice(0, 10)}` : ''}. Every company counts in the group it was assigned to, whatever was sent.`}>
      {small && <p className="px-4 pt-3 text-xs text-amber-300">Small numbers: a direction at most, not proof. Do not change the process on this alone.</p>}
      <div className="overflow-x-auto">
        <table className="w-full text-xs">
          <thead className="text-zinc-400"><tr>{['', 'A: no second follow-up', 'B: second follow-up when useful'].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2">{h}</th>)}</tr></thead>
          <tbody className="divide-y divide-zinc-800 text-zinc-200">
            {([['Positive answers, finished windows', 'observed_positive'], ['Qualified meetings, finished windows', 'observed_met']] as const).map(([label, k]) => (
              <tr key={k} className="font-semibold"><th scope="row" className={`text-left ${cell}`}>{label}</th>{(['A', 'B'] as const).map(a => <td key={a} className={cell}>{share(arms[a][k], arms[a].observed)}</td>)}</tr>
            ))}
            {ROWS.map(([k, label]) => (
              <tr key={k}><th scope="row" className={`text-left font-normal text-zinc-400 ${cell}`}>{label}</th>{(['A', 'B'] as const).map(a => <td key={a} className={`tabular-nums ${cell}`}>{arms[a][k]}</td>)}</tr>
            ))}
            {([['Won value in the window', 'won_value'], ['Won value later', 'won_value_later']] as const).map(([label, k]) => (
              <tr key={k}><th scope="row" className={`text-left font-normal text-zinc-400 ${cell}`}>{label}</th>{(['A', 'B'] as const).map(a => <td key={a} className={cell}>{money(arms[a][k])}</td>)}</tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className="px-4 py-3 text-xs text-zinc-500">
        Never assigned: {Object.entries(left as Record<string, number>).map(([why, n]) => `${n} (${why})`).join(', ') || 'none'}.
        {merged > 0 && ` ${merged} merged ${merged === 1 ? 'company was' : 'companies were'} in both groups and count once.`}
        {' '}Opened emails are not measured. What each number means is in the operator guide.
      </p>
    </Panel>
  )
}
