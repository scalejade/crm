'use client'

import { useCallback, useState } from 'react'
import Link from 'next/link'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import { CURRENCIES, formatMoney } from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { Empty, FormDialog, Panel, Spinner, type FormSpec } from '@/components/crm/ui'
import { Button } from '@/components/ui/button'
import { opts } from '@/components/ui/select'
import { cn } from '@/lib/utils'

const WEEKS = 8
const day = (iso: string) => new Date(`${iso}T00:00:00Z`).toLocaleDateString('en-GB', { timeZone: 'UTC', day: 'numeric', month: 'short' })
const addDays = (iso: string, n: number) => new Date(Date.parse(`${iso}T00:00:00Z`) + n * 86400_000).toISOString().slice(0, 10)

function CapacityView() {
  const [from, setFrom] = useState<string | null>(null)
  const [form, setForm] = useState<FormSpec | null>(null)
  const { data, error, reload } = useLoad(useCallback(async () => {
    const [capacity, deals] = await Promise.all([
      rpc('capacity_overview', { p_from: from, p_weeks: WEEKS }),
      crmDb().from('deals').select('id, title, stage').neq('stage', 'Lost').order('title'),
    ])
    return { capacity, deals: (deals.data ?? []) as Row[] }
  }, [from]))
  if (error && !data) return <p className="text-sm text-red-400">Capacity could not be loaded: {error}</p>
  if (!data) return <Spinner />
  const { capacity: c, deals } = data
  const weeks: string[] = Array.from({ length: WEEKS }, (_, i) => addDays(c.from, i * 7))

  const editFounder = (f?: Row) => setForm({
    title: f ? `Edit ${f.name}` : 'Add a founder', submit: 'Save',
    fields: [{ key: 'name', label: 'Name', required: true, initial: f?.name ?? '' },
      ...(f ? [{ key: 'active', label: 'Status', type: 'select' as const, initial: 'true', options: [{ value: 'true', label: 'Active' }, { value: 'false', label: 'No longer working' }] }] : [])],
    run: v => rpc('save_founder', { p: { ...v, id: f?.id } }),
  })
  const editHours = (f: Row, w: Row) => setForm({
    title: `Weekly hours for ${f.name}`, submit: 'Save hours', note: 'Applies from this week until the next week that has its own hours.',
    fields: [
      { key: 'from_week', label: 'From the week of', type: 'date', required: true, initial: w.week },
      { key: 'available_hours', label: 'Total hours a week', type: 'number', required: true, initial: w.available != null ? String(w.available) : '' },
      { key: 'sales_hours', label: 'Sales', type: 'number', initial: String(w.sales ?? 0) }, { key: 'admin_hours', label: 'Administration', type: 'number', initial: String(w.admin ?? 0) },
      { key: 'other_hours', label: 'Other commitments', type: 'number', initial: String(w.other ?? 0) },
    ],
    run: v => rpc('save_capacity', { p: { ...v, founder_id: f.id } }),
  })
  const allocate = () => setForm({
    title: 'Add delivery work', submit: 'Add work', note: 'Proposed work shows what a deal would do to the calendar. Only work on a won deal can be confirmed.',
    fields: [
      { key: 'deal_id', label: 'Deal', type: 'select', required: true, wide: true, options: deals.map(d => ({ value: d.id, label: d.title, hint: d.stage })) },
      { key: 'who', label: 'Who', type: 'select', required: true, options: [...c.founders.map((f: Row) => ({ value: f.id, label: f.name })), { value: 'contractor', label: 'A contractor' }] },
      { key: 'contractor', label: 'Contractor or role', required: true, when: v => v.who === 'contractor' },
      { key: 'hours_per_week', label: 'Hours a week', type: 'number', required: true },
      { key: 'from_week', label: 'From the week of', type: 'date', required: true, initial: c.from }, { key: 'to_week', label: 'To the week of', type: 'date', required: true, initial: c.from },
      { key: 'cost_amount', label: 'Total contractor cost', type: 'number', when: v => v.who === 'contractor' },
      { key: 'cost_currency', label: 'Currency', type: 'select', options: opts(CURRENCIES), required: true, when: v => v.who === 'contractor' && !!v.cost_amount },
      { key: 'status', label: 'Status', type: 'select', initial: 'proposed', options: [{ value: 'proposed', label: 'Proposed' }, { value: 'confirmed', label: 'Confirmed' }] },
      { key: 'note', label: 'Note', wide: true },
    ],
    run: ({ who, ...v }) => rpc('save_allocation', { p: { ...v, founder_id: who === 'contractor' ? '' : who } }),
  })
  const change = (a: Row, title: string, submit: string, p: Row, note?: string) => setForm({ title, submit, note, fields: [], run: () => rpc('save_allocation', { p }) })
  const contractors = c.allocations.filter((a: Row) => a.contractor)

  return (
    <>
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Capacity</h1>
          <p className="text-zinc-400 text-sm mt-1">Hours a week after sales, administration and other commitments. Proposed work never changes confirmed work.</p>
        </div>
        <div className="flex flex-wrap gap-2">
          <Button size="sm" variant="ghost" onClick={() => setFrom(addDays(c.from, -7 * WEEKS))}>Earlier</Button>
          <Button size="sm" variant="ghost" onClick={() => setFrom(null)}>This week</Button>
          <Button size="sm" variant="ghost" onClick={() => setFrom(addDays(c.from, 7 * WEEKS))}>Later</Button>
          <Button size="sm" variant="outline" onClick={() => editFounder()}>Add founder</Button>
          <Button size="sm" onClick={allocate}>Add work</Button>
        </div>
      </div>

      <Panel title="Free hours by week" hint="Click a week to enter hours. Red: confirmed work does not fit. Amber: it stops fitting if the proposed work goes ahead.">
        {c.founders.length === 0 ? <Empty>Add the founders, then enter their weekly hours.</Empty> : (
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead className="text-zinc-400"><tr><th scope="col" className="text-left font-medium px-4 py-2">Founder</th>{weeks.map(w => <th key={w} scope="col" className="text-left font-medium px-3 py-2 whitespace-nowrap">{day(w)}</th>)}</tr></thead>
              <tbody className="divide-y divide-zinc-800">
                {c.founders.map((f: Row) => (
                  <tr key={f.id}>
                    <th scope="row" className="text-left font-medium px-4 py-2 text-zinc-200 whitespace-nowrap"><button className="hover:text-indigo-300" onClick={() => editFounder(f)}>{f.name}</button></th>
                    {f.weeks.map((w: Row) => {
                      const unknown = w.free_hours === null
                      const status = w.over_confirmed ? 'Over capacity' : w.over_proposed ? 'Over if proposed work goes ahead' : ''
                      return (
                        <td key={w.week} className="p-1">
                          <button onClick={() => editHours(f, w)} aria-label={`${f.name}, week of ${day(w.week)}: ${unknown ? 'no hours entered' : `${w.free_hours} hours free`}. ${w.confirmed} confirmed, ${w.proposed} proposed. ${status}`}
                            className={cn('w-full min-w-24 rounded-lg border px-2 py-1.5 text-left hover:border-zinc-500', w.over_confirmed ? 'border-red-500/60 bg-red-500/10' : w.over_proposed ? 'border-amber-500/60 bg-amber-500/10' : 'border-zinc-800')}>
                            <span className={cn('block font-semibold', unknown ? 'text-zinc-500' : w.over_confirmed ? 'text-red-400' : w.over_proposed ? 'text-amber-300' : 'text-zinc-100')}>
                              {unknown ? 'Not entered' : Number(w.free_hours) < 0 ? `${-w.free_hours} h over` : `${w.free_hours} h free`}
                            </span>
                            <span className="block text-zinc-500">{w.confirmed} confirmed</span>
                            {Number(w.proposed) > 0 && <span className="block text-zinc-500">+{w.proposed} proposed</span>}
                          </button>
                        </td>
                      )
                    })}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Panel>

      <Panel title="Delivery work" hint="Current and future work. The money columns show what the customer has agreed to and paid.">
        {c.allocations.length === 0 ? <Empty>No delivery work planned.</Empty> : (
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead className="text-zinc-400"><tr>{['Deal', 'Who', 'Weeks', 'Hours a week', 'Status', 'Contract', 'Collected', 'Still expected', ''].map((h, i) => <th key={i} scope="col" className="text-left font-medium px-4 py-2 whitespace-nowrap">{h || <span className="sr-only">Actions</span>}</th>)}</tr></thead>
              <tbody className="divide-y divide-zinc-800 text-zinc-300">
                {c.allocations.map((a: Row) => {
                  const money: Row | undefined = c.funding[a.deal_id]
                  return (
                    <tr key={a.id}>
                      <td className="px-4 py-2"><Link href={`/dashboard/deals?id=${a.deal_id}`} className="text-zinc-200 hover:text-indigo-300">{a.deal}</Link><span className="block text-zinc-500">{a.stage}</span></td>
                      <td className="px-4 py-2">{a.founder ?? a.contractor}{a.contractor && <span className="block text-zinc-500">contractor{a.cost_amount != null ? `, ${formatMoney(a.cost_amount, a.cost_currency)}` : ', cost unknown'}</span>}</td>
                      <td className="px-4 py-2 whitespace-nowrap">{day(a.from_week)} – {day(addDays(a.to_week, 6))}</td><td className="px-4 py-2">{a.hours_per_week}</td>
                      <td className="px-4 py-2">{a.status === 'confirmed' && a.stage !== 'Won' ? <span className="text-amber-300">Confirmed, but the deal is not won</span> : a.status === 'confirmed' ? 'Confirmed' : 'Proposed'}</td>
                      {money ? ['contract', 'collected', 'expected'].map(k => <td key={k} className="px-4 py-2 whitespace-nowrap">{formatMoney(money[k], money.currency)}</td>) : <td colSpan={3} className="px-4 py-2 text-amber-300">No signed order</td>}
                      <td className="px-4 py-2 whitespace-nowrap space-x-3">
                        {a.status === 'proposed'
                          ? <button className="text-indigo-400 hover:underline" onClick={() => change(a, `Confirm this work on ${a.deal}?`, 'Confirm work', { id: a.id, status: 'confirmed' }, a.contractor ? 'This only updates the plan. It does not hire or commit to anyone.' : undefined)}>Confirm</button>
                          : <button className="text-indigo-400 hover:underline" onClick={() => change(a, `Move this work back to proposed?`, 'Move back', { id: a.id, status: 'proposed' })}>Unconfirm</button>}
                        <button className="text-indigo-400 hover:underline" onClick={() => change(a, `Remove this work from the plan?`, 'Remove', { remove: a.id })}>Remove</button>
                      </td>
                    </tr>
                  )
                })}
              </tbody>
            </table>
          </div>
        )}
        {contractors.some((a: Row) => !c.funding[a.deal_id]) && <p className="px-4 py-3 border-t border-zinc-800 text-xs text-amber-300">Contractor work without a signed order has no funding behind it yet.</p>}
      </Panel>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </>
  )
}

export default function CapacityPage() {
  const isAdmin = useIsAdmin()
  return (
    <div className="p-6 max-w-7xl mx-auto space-y-6">
      {isAdmin === null ? <Spinner /> : isAdmin ? <CapacityView /> : <p className="text-sm text-zinc-400">Only admins can see founder hours.</p>}
    </div>
  )
}
