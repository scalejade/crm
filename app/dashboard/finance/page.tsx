'use client'

import { Suspense, useCallback, useEffect, useState } from 'react'
import Link from 'next/link'
import { useRouter, useSearchParams } from 'next/navigation'
import { ChevronDown, ChevronUp } from 'lucide-react'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import { ACQUISITION_CHANNELS, CURRENCIES, REPORT_TZ, SERVICES, formatMoney, jakartaDate, jakartaYear, labelOf, rate } from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { Empty, FormDialog, Money, Panel, Spinner, type FormSpec } from '@/components/crm/ui'
import { Button } from '@/components/ui/button'
import { Select, opts } from '@/components/ui/select'
import { cn } from '@/lib/utils'

const MEASURES: [key: string, label: string, basis: (y: number) => string][] = [
  ['signed_orders', 'Signed orders', y => `Contract amounts and approved changes dated in ${y}`],
  ['invoiced', 'Invoiced', y => `Issued invoices less credits, by document date in ${y}`],
  ['cash_collected', 'Cash collected', y => `Received less refunds, by settlement date in ${y}`],
  ['withheld', 'Withheld before it reached us', y => `Platform fees, bank fees and tax on payments in ${y}`],
  ['earned', 'Earned services revenue', y => `Confirmed against completed work in ${y}. Product revenue is not included`],
  ['outstanding', 'Outstanding invoices', () => 'As of today, whatever year they were issued'],
  ['expected_collections', 'Expected collections', () => 'As of today: unpaid invoices and payments not invoiced yet'],
  ['unscheduled', 'Signed but not scheduled', () => 'As of today: contract amounts with no invoice or expected payment'],
  ['unapplied_deposits', 'Deposits not applied', () => 'As of today: money received but not matched to an invoice'],
]
const AGES = [['not_due', 'Not due yet'], ['1_30', '1–30 days late'], ['31_60', '31–60 days late'], ['61_90', '61–90 days late'], ['over_90', 'Over 90 days late']] as const

function FinanceView() {
  const params = useSearchParams()
  const router = useRouter()
  const thisYear = jakartaYear()
  const year = /^20\d\d$/.test(params.get('year') ?? '') ? Number(params.get('year')) : thisYear
  const open = params.get('open') ?? ''
  const go = (patch: Record<string, string>) => {
    const next = new URLSearchParams(params.toString())
    for (const [k, v] of Object.entries(patch)) if (v) next.set(k, v); else next.delete(k)
    router.replace(`/dashboard/finance?${next}`, { scroll: false })
  }
  const { data, error, reload } = useLoad(useCallback(async () => {
    const [f, health, settings, deals] = await Promise.all([
      rpc('finance_summary', { p_year: year }), rpc('business_health', { p_year: year }),
      crmDb().from('finance_settings').select('*').maybeSingle(),
      crmDb().from('deals').select('id, title, stage').not('stage', 'eq', 'Lost').order('title'),
    ])
    return { f, health, settings: settings.data as Row | null, deals: (deals.data ?? []) as Row[] }
  }, [year]))
  const [form, setForm] = useState<FormSpec | null>(null)
  const loaded = !!data
  useEffect(() => { if (loaded && open) document.getElementById(open)?.scrollIntoView({ block: 'center' }) }, [loaded, open])

  if (error && !data) return <p className="text-sm text-red-400">Finance could not be loaded: {error}</p>
  if (!data) return <Spinner />
  const { f, health, settings, deals } = data
  const cur: string = f.currency

  const setGoal = () => setForm({
    title: `Target for ${year}`, submit: 'Save target', note: 'Earned services revenue counts towards it. Signed orders, invoices and deposits do not.',
    fields: [{ key: 'amount', label: 'Amount', type: 'number', required: true, initial: f.target ? String(f.target.amount) : '' },
      { key: 'currency', label: 'Reporting currency', type: 'select', required: true, options: opts(CURRENCIES), initial: cur }],
    run: v => rpc('save_annual_goal', { p_year: year, p_amount: v.amount, p_currency: v.currency }),
  })
  const editSettings = () => setForm({
    title: 'Finance settings', submit: 'Save settings', note: 'The hourly cost is copied into new estimates. Changing it does not change saved ones.',
    fields: [
      { key: 'reporting_currency', label: 'Currency for years without a target', type: 'select', required: true, options: opts(CURRENCIES), initial: settings?.reporting_currency ?? 'IDR' },
      { key: 'hourly_cost', label: 'Internal cost per founder hour', type: 'number', initial: settings?.hourly_cost != null ? String(settings.hourly_cost) : '' },
      { key: 'hourly_currency', label: 'Currency of the hourly cost', type: 'select', required: true, options: opts(CURRENCIES), initial: settings?.hourly_currency ?? '', when: v => !!v.hourly_cost },
    ],
    run: v => rpc('save_finance_settings', { p: v }),
  })
  const convert = (rows: Row[]) => {
    const from: string = rows[0].currency
    setForm({
      title: `Exchange rate for ${rows.length === 1 ? rows[0].label : `${rows.length} amounts in ${from}`}`, submit: 'Record rate', done: 'Exchange rate recorded',
      note: <>Multiplies {from} amounts to get {cur}. Earlier rates stay in the history.<span className="block mt-1">{rows.map(r => `${r.label}: ${formatMoney(r.amount, from)}`).join('; ')}</span></>,
      fields: [
        { key: 'rate', label: `1 ${from} in ${cur}`, type: 'rate', required: true }, { key: 'rate_date', label: 'Date of the rate', type: 'date', required: true, initial: rows[0].date ?? jakartaDate() },
        { key: 'source', label: 'Source', required: true, hint: 'For example the bank advice or a published rate' }, { key: 'basis', label: 'Basis', required: true, hint: 'For example rate on the settlement date' },
      ],
      run: v => rpc('record_conversion', { p: { ...v, from_currency: from, to_currency: cur, items: rows.map(r => ({ entity: r.entity, id: r.id })) } }),
    })
  }
  const inScenario = new Set(f.scenarios.flatMap((s: Row) => s.deals.map((d: Row) => d.id)))
  const addScenario = () => setForm({
    title: 'Add a planning estimate', submit: 'Add estimate', note: 'One combined amount for several deals whose split is unknown. It is never added to a deal or to any total on this page.',
    fields: [
      { key: 'name', label: 'Name', required: true, wide: true }, { key: 'amount', label: 'Combined estimate', type: 'number', required: true },
      { key: 'currency', label: 'Currency', type: 'select', required: true, options: opts(CURRENCIES), initial: cur },
      { key: 'deal_ids', label: 'Deals it covers', type: 'checks', required: true, options: deals.filter(d => !inScenario.has(d.id)).map(d => ({ value: d.id, label: d.title, hint: d.stage })) },
      { key: 'note', label: 'Note', type: 'textarea' },
    ],
    run: v => rpc('save_scenario', { p: { ...v, year, deal_ids: v.deal_ids.split(',') } }),
  })

  const missingOf = (m: Row) => Object.values(Object.groupBy(m.missing as Row[], r => r.currency)) as Row[][]
  const total = (m: Row) => `${m.complete ? '' : 'At least '}${formatMoney(m.total, cur)}`
  const customers = [...health.customers].sort((a: Row, b: Row) => b.earned.total - a.earned.total)
  const customerTotal = customers.reduce((s: number, c: Row) => s + Number(c.earned.total), 0)
  const repeat = health.relationships.filter((r: Row) => r.contracts.length > 1)

  return (
    <>
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Finance</h1>
          <p className="text-zinc-400 text-sm mt-1">A management view, not the accounts. Amounts exclude VAT. Dates in {REPORT_TZ}.</p>
        </div>
        <div className="flex gap-2">
          <Select className="w-28" size="sm" aria-label="Year" value={String(year)} onValueChange={v => go({ year: v, open: '' })}
            options={opts([...new Set([thisYear - 1, thisYear, thisYear + 1, year])].sort().map(String))} />
          <Button size="sm" variant="outline" onClick={editSettings}>Settings</Button>
        </div>
      </div>

      <Panel id="target" title={`Target for ${year}`} action={<Button size="sm" variant="outline" onClick={setGoal}>{f.target ? 'Change target' : 'Set target'}</Button>}>
        {!f.target ? <Empty>No target set for {year}.</Empty> : (
          <div className="p-4 space-y-3">
            <div className="flex flex-wrap gap-x-10 gap-y-3">
              {([['Target', formatMoney(f.target.amount, f.target.currency)], ['Earned', total(f.earned)],
                Number(f.target.above_target) > 0 ? ['Above target', formatMoney(f.target.above_target, cur)] : ['Remaining', formatMoney(f.target.remaining, cur)]]).map(([label, v]) => (
                <div key={label}><p className="text-xs text-zinc-400">{label}</p><p className="text-lg font-semibold text-zinc-100 tabular-nums">{v}</p></div>
              ))}
            </div>
            <div className="h-2 rounded-full bg-zinc-800 overflow-hidden" role="progressbar" aria-label="Earned towards target" aria-valuemin={0} aria-valuemax={100}
              aria-valuenow={Math.min(100, Math.round((f.earned.total / f.target.amount) * 100))}>
              <div className="h-full bg-emerald-500" style={{ width: `${Math.min(100, (f.earned.total / f.target.amount) * 100)}%` }} />
            </div>
            {!f.target.complete && <p className="text-xs text-amber-300">Incomplete: some earned amounts have no exchange rate, so the real gap is smaller.</p>}
          </div>
        )}
      </Panel>

      {(f.needs_reconciliation.length > 0 || f.won_without_contract.length > 0) && (
        <Panel title="Check these">
          <ul className="p-4 space-y-1 text-xs text-amber-300">
            {f.needs_reconciliation.map((d: Row) => <li key={d.deal_id}><Link className="hover:underline" href={`/dashboard/deals?id=${d.deal_id}`}>{d.label}</Link> has a contract but is now in {d.stage}.</li>)}
            {f.won_without_contract.map((d: Row) => <li key={d.deal_id}><Link className="hover:underline" href={`/dashboard/deals?id=${d.deal_id}`}>{d.label}</Link> is won, but its order is not recorded.</li>)}
          </ul>
        </Panel>
      )}

      <section className="space-y-2">
        {MEASURES.map(([key, label, basis]) => {
          const m: Row = f[key]
          const isOpen = open === key
          return (
            <div key={key} id={key} className="bg-zinc-900 border border-zinc-800 rounded-xl">
              <button className="w-full flex flex-wrap items-center gap-x-4 gap-y-1 px-4 py-3 text-left" aria-expanded={isOpen} onClick={() => go({ open: isOpen ? '' : key })}>
                <span className="flex-1 min-w-48"><span className="block text-sm text-zinc-200">{label}</span><span className="block text-xs text-zinc-500">{basis(year)}</span></span>
                <span className="text-right">
                  <span className="block text-base font-semibold text-zinc-100 tabular-nums">{total(m)}</span>
                  {(Object.keys(m.by_currency).length > 1 || (Object.keys(m.by_currency)[0] ?? cur) !== cur) && <Money by={m.by_currency} className="text-xs text-zinc-400" />}
                </span>
                {isOpen ? <ChevronUp className="w-4 h-4 text-zinc-500" /> : <ChevronDown className="w-4 h-4 text-zinc-500" />}
              </button>
              {key === 'expected_collections' && m.overdue.length > 0 && <p className="px-4 pb-3 text-xs text-amber-300">{m.overdue.length} overdue: {m.overdue.map((r: Row) => r.label).join(', ')}</p>}
              {!m.complete && (
                <p className="px-4 pb-3 text-xs text-amber-300">
                  Incomplete. Not in the {cur} total: {missingOf(m).map(rows => `${rows.length} in ${rows[0].currency}`).join(', ')}.{' '}
                  {missingOf(m).map(rows => <button key={rows[0].currency} className="text-indigo-400 hover:underline mr-3" onClick={() => convert(rows)}>Add {rows[0].currency} rate</button>)}
                </p>
              )}
              {isOpen && (
                <div className="border-t border-zinc-800 divide-y divide-zinc-800">
                  {m.records.length === 0 && <Empty>No records.</Empty>}
                  {m.records.map((r: Row, i: number) => (
                    <div key={`${r.id}-${i}`} className="flex flex-wrap items-baseline gap-x-4 gap-y-1 px-4 py-2 text-xs">
                      <span className="text-zinc-500 w-20">{r.date ?? 'No date'}</span>
                      <Link href={`/dashboard/deals?id=${r.deal_id}`} className="flex-1 min-w-40 text-zinc-200 hover:text-indigo-300">{r.label}</Link>
                      <span className="text-zinc-200 tabular-nums">{formatMoney(r.amount, r.currency)}</span>
                      {r.currency !== cur && (r.converted === null
                        ? <button className="text-indigo-400 hover:underline" onClick={() => convert([r])}>Add rate</button>
                        : <span className="text-zinc-500">{formatMoney(r.converted, cur)} at {r.rate}, {r.rate_source}, {r.rate_date} <button className="text-indigo-400 hover:underline" onClick={() => convert([r])}>Change</button></span>)}
                    </div>
                  ))}
                </div>
              )}
            </div>
          )
        })}
      </section>

      <Panel title="Planning estimates" hint="Combined guesses for deals whose split is unknown. Shown once here and in no total."
        action={<Button size="sm" variant="outline" onClick={addScenario}>Add estimate</Button>}>
        {f.scenarios.length === 0 && <Empty>None for {year}.</Empty>}
        <div className="divide-y divide-zinc-800">
          {f.scenarios.map((s: Row) => (
            <div key={s.id} className="px-4 py-3 text-xs space-y-1">
              <div className="flex gap-3"><p className="flex-1 text-sm text-zinc-200">{s.name}</p><p className="text-sm text-zinc-200 tabular-nums">{formatMoney(s.amount, s.currency)}</p></div>
              <p className="text-zinc-400">Covers {s.deals.map((d: Row, i: number) => <span key={d.id}>{i > 0 && ', '}<Link className="hover:text-indigo-300" href={`/dashboard/deals?id=${d.id}`}>{d.title}</Link> ({d.stage}{d.contracted ? ', order recorded' : d.priced ? ', priced' : ''})</span>)}</p>
              {s.deals.some((d: Row) => d.contracted) && <p className="text-amber-300">Part of this is now a signed order. Remove the estimate, or replace it with one for the rest.</p>}
              {s.note && <p className="text-zinc-500">{s.note}</p>}
              <button className="text-indigo-400 hover:underline" onClick={() => setForm({ title: `Remove “${s.name}”?`, submit: 'Remove', note: 'The estimate is archived. The deals do not change.', fields: [], run: () => rpc('save_scenario', { p: { archive: s.id } }) })}>Remove</button>
            </div>
          ))}
        </div>
      </Panel>

      <Panel id="customers" title={`Revenue by customer in ${year}`} hint={`Share of earned services revenue in ${cur}, by contracting customer`}>
        {customers.length === 0 && <Empty>No revenue earned in {year} yet.</Empty>}
        <div className="divide-y divide-zinc-800">
          {customers.map((c: Row) => (
            <div key={c.company_id ?? 'none'} className="flex flex-wrap items-center gap-3 px-4 py-2 text-xs">
              <span className="flex-1 min-w-40 text-zinc-200">{c.company_id ? <Link className="hover:text-indigo-300" href={`/dashboard/companies/detail?id=${c.company_id}`}>{c.name}</Link> : c.name}</span>
              <span className="text-zinc-200 tabular-nums">{total(c.earned)}</span><span className="w-12 text-right text-zinc-400">{rate(c.earned.total, customerTotal)}</span>
            </div>
          ))}
        </div>
        {customers.some((c: Row) => !c.earned.complete) && <p className="px-4 pb-3 text-xs text-amber-300">Shares are approximate because some amounts have no exchange rate.</p>}
      </Panel>

      <Panel title="Repeat business" hint="Customers with more than one contract, from the first assignment onwards. All years.">
        {repeat.length === 0 && <Empty>No customer has a second contract yet.</Empty>}
        <div className="divide-y divide-zinc-800">
          {repeat.map((r: Row) => (
            <div key={r.company_id} className="px-4 py-3 text-xs">
              <p className="text-sm text-zinc-200"><Link className="hover:text-indigo-300" href={`/dashboard/companies/detail?id=${r.company_id}`}>{r.name}</Link> <span className="text-xs text-zinc-500">{r.contracts.length} contracts, {r.paid_engagements} paid</span></p>
              <p className="text-zinc-400 mt-1">{r.contracts.map((k: Row, i: number) => <span key={k.deal_id}>{i > 0 && ' → '}<Link className="hover:text-indigo-300" href={`/dashboard/deals?id=${k.deal_id}`}>{k.title}</Link> {formatMoney(k.amount, k.currency)} ({k.signed_on.slice(0, 7)})</span>)}</p>
            </div>
          ))}
        </div>
      </Panel>

      <div className="grid lg:grid-cols-2 gap-6">
        <Panel title={`Contribution by service, signed in ${year}`} hint="Fees less direct costs, before founder time">
          {health.services.length === 0 && <Empty>No contracts signed in {year}.</Empty>}
          {health.services.map((s: Row) => (
            <div key={`${s.service}-${s.currency}`} className="flex gap-3 px-4 py-2 text-xs border-t border-zinc-800 first:border-t-0">
              <span className="flex-1 text-zinc-200">{labelOf(SERVICES, s.service === 'unknown' ? null : s.service)} <span className="text-zinc-500">{s.contracts} contract{s.contracts === 1 ? '' : 's'}</span></span>
              <span className="text-right"><span className="block text-zinc-200">{s.contribution === null ? 'Unknown' : `${formatMoney(s.contribution, s.currency)} (${rate(s.contribution, s.known_fees)})`}</span>
                {s.unknown_contracts > 0 && <span className="text-amber-300">{s.unknown_contracts} with costs not confirmed</span>}</span>
            </div>
          ))}
        </Panel>
        <Panel id="aging" title="Unpaid invoices by age" hint="As of today">
          {health.aging.length === 0 && <Empty>Nothing is unpaid.</Empty>}
          {AGES.map(([bucket, label]) => {
            const rows = health.aging.filter((a: Row) => a.bucket === bucket)
            return rows.length > 0 && (
              <div key={bucket} className="px-4 py-2 text-xs border-t border-zinc-800 first:border-t-0">
                <div className="flex gap-3"><span className={cn('flex-1', bucket === 'not_due' ? 'text-zinc-200' : 'text-amber-300')}>{label}</span><Money by={Object.fromEntries(rows.map((r: Row) => [r.currency, r.amount]))} className="text-zinc-200 text-right" /></div>
                <p className="text-zinc-500">{rows.flatMap((r: Row) => r.records).map((r: Row, i: number) => <span key={i}>{i > 0 && ', '}<Link className="hover:text-indigo-300" href={`/dashboard/deals?id=${r.deal_id}`}>{r.label}</Link></span>)}</p>
              </div>
            )
          })}
        </Panel>
        <Panel title={`Founder time by source in ${year}`} hint="Logged hours, by how the opportunity was found" className="lg:col-span-2">
          {health.time_by_source.length === 0 ? <Empty>No hours logged in {year}.</Empty> : (
            <div className="overflow-x-auto"><table className="w-full text-xs">
              <thead className="text-zinc-400"><tr>{['Source', 'Founder', 'Sales', 'Coordination', 'Delivery'].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2">{h}</th>)}</tr></thead>
              <tbody className="divide-y divide-zinc-800 text-zinc-200">
                {health.time_by_source.map((t: Row) => <tr key={`${t.source}-${t.founder}`}><td className="px-4 py-2">{labelOf(ACQUISITION_CHANNELS, t.source === 'unknown' ? null : t.source)}</td><td className="px-4 py-2">{t.founder}</td>{[t.sales, t.coordination, t.delivery].map((h, i) => <td key={i} className="px-4 py-2">{h ?? '—'}</td>)}</tr>)}
              </tbody>
            </table></div>
          )}
        </Panel>
      </div>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </>
  )
}

export default function FinancePage() {
  const isAdmin = useIsAdmin()
  return (
    <div className="p-6 max-w-6xl mx-auto space-y-6">
      {isAdmin === null ? <Spinner /> : isAdmin ? <Suspense fallback={<Spinner />}><FinanceView /></Suspense>
        : <p className="text-sm text-zinc-400">Only admins can see commercial records.</p>}
    </div>
  )
}
