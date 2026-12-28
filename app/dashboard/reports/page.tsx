'use client'

import { Suspense, useCallback, useState } from 'react'
import Link from 'next/link'
import { useRouter, useSearchParams } from 'next/navigation'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import {
  ACQUISITION_CHANNELS, BUYER_TYPES, FUNNEL_GROUPS, LOSS_CATEGORIES, REPORT_TZ, SERVICES, countryName, formatMoney, jakartaDate, jakartaDayStart,
  jakartaYear, labelOf, rate,
} from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { Empty, Labeled, Money, Panel, Spinner } from '@/components/crm/ui'
import { optionsOf } from '@/components/crm/classification'
import { PilotReport } from '@/components/crm/cold-settings'
import { WeeklyOutreach } from '@/components/crm/outreach-settings'
import { Select } from '@/components/ui/select'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { cn } from '@/lib/utils'
import { ChevronDown, ChevronUp } from 'lucide-react'

const METRICS: [key: string, label: string, note: string][] = [
  ['unique_leads', 'Unique leads', 'Deduplicated by source at intake'],
  ['qualified_conversations', 'Qualified conversations', 'Deals that reached Discovery or later'],
  ['meetings_held', 'Meetings held', 'Logged meetings'],
  ['proposals_sent', 'Proposals sent', 'Deals with a submitted proposal; revisions are not counted twice'],
  ['wins', 'Wins', 'Confirmed by the admin'],
  ['losses', 'Losses', 'With recorded reason'],
  ['overdue_actions', 'Overdue actions', 'Open follow-ups past due, right now'],
  ['open_pipeline', 'Open pipeline', 'Active forecast right now; estimates, not booked revenue'],
  ['buyer_confirmed', 'Buyer confirmed', 'Open deals where a buyer message or meeting confirms a current scope'],
]
const PERIODS = [['Last 30 days', '30'], ['Last 90 days', '90'], ['This year', 'year'], ['All time', 'all']] as const


const hrefFor = (r: Row) => r.type === 'lead' ? `/dashboard/leads?id=${r.id}` : r.type === 'deal' && r.id ? `/dashboard/deals?id=${r.id}` : '/dashboard/inbox'
const FIELD = 'h-9 rounded-lg border border-zinc-700 bg-zinc-900 px-2 text-xs text-zinc-200 focus:outline-none focus:ring-2 focus:ring-indigo-500'

/** First day of the period as a Jakarta calendar date, or null for all time. */
const startOf = (period: string) =>
  period === 'all' ? null : period === 'year' ? `${jakartaYear()}-01-01` : jakartaDate(Date.now() - Number(period) * 86400_000)

function Metrics({ from }: { from: string | null }) {
  const [open, setOpen] = useState<string | null>(null)
  const { data: report, error } = useLoad(useCallback(() => rpc('sales_report', { p_from: from && jakartaDayStart(from), p_to: null }), [from]))
  if (error) return <p className="text-sm text-red-400">The report could not be loaded: {error}</p>
  if (!report) return <Spinner />
  return (
    <section className="space-y-2" aria-labelledby="activity-heading">
      <h2 id="activity-heading" className="text-sm font-semibold text-zinc-100">Activity in the period</h2>
      {METRICS.map(([key, label, note]) => {
        const m = report[key] ?? { count: 0, records: [] }
        return (
          <div key={key} className="bg-zinc-900 border border-zinc-800 rounded-xl">
            <button className="w-full flex items-center gap-4 px-4 py-3 text-left" aria-expanded={open === key} onClick={() => setOpen(o => o === key ? null : key)}>
              <span className="text-2xl font-bold text-zinc-100 w-14">{m.count}</span>
              <span className="flex-1">
                <span className="block text-sm text-zinc-200">{label}</span>
                <span className="block text-xs text-zinc-500">{note}{m.unpriced_count > 0 && ` · ${m.unpriced_count} unpriced, not in the total`}</span>
              </span>
              {m.value_by_currency && Object.keys(m.value_by_currency).length > 0 && <Money by={m.value_by_currency} className="text-sm text-emerald-400 text-right" />}
              {open === key ? <ChevronUp className="w-4 h-4 text-zinc-500" /> : <ChevronDown className="w-4 h-4 text-zinc-500" />}
            </button>
            {open === key && (
              <div className="border-t border-zinc-800 divide-y divide-zinc-800">
                {m.records.length === 0 && <p className="px-4 py-3 text-xs text-zinc-500">No records.</p>}
                {m.records.map((r: Row, i: number) => (
                  <Link key={`${r.id}-${r.activity_id ?? r.follow_up_id ?? i}`} href={hrefFor(r)} className="flex gap-3 px-4 py-2 text-xs text-zinc-300 hover:bg-zinc-800/50">
                    <span className="flex-1">{r.label}</span>
                    {'value' in r && <span className="text-zinc-500">{r.currency ? formatMoney(r.value, r.currency) : 'Unpriced'}</span>}
                  </Link>
                ))}
              </div>
            )}
          </div>
        )
      })}
      <p className="text-xs text-zinc-500">Generated {new Date(report.generated_at).toLocaleString('en-GB', { timeZone: REPORT_TZ })} in {REPORT_TZ}. Agents read the same numbers from GET /api/v1/reports.</p>
    </section>
  )
}

const OUTCOMES = [['replied', 'Replied'], ['positive', 'Positive'], ['meetings', 'Met'], ['proposals', 'Proposal'], ['wins', 'Won'], ['losses', 'Lost']] as const
type GroupBy = keyof typeof FUNNEL_GROUPS

function Funnel({ from, groupBy, cutoff }: { from: string | null; groupBy: GroupBy; cutoff: string }) {
  const isAdmin = useIsAdmin()
  const [shown, setShown] = useState<{ title: string; records: Row[] } | null>(null)
  const { data, error } = useLoad(useCallback(async () => {
    const end = cutoff ? new Date(Date.parse(jakartaDayStart(cutoff)) + 86400_000 - 1).toISOString() : null
    const [funnel, profiles] = await Promise.all([
      rpc('sales_funnel', { p_from: from && jakartaDayStart(from), p_to: null, p_group_by: groupBy, p_cutoff: end }),
      // Profile names are for admins only. Everyone else sees a short id.
      groupBy === 'profile' && isAdmin ? import('@/lib/v1-client').then(m => m.callV1<{ data: { profiles: Row[] } }>('/admin/integrations', undefined, 'GET')).catch(() => null) : null,
    ])
    return { funnel, names: Object.fromEntries((profiles?.data?.profiles ?? []).map(p => [p.id, p.name])) as Record<string, string> }
  }, [from, groupBy, cutoff, isAdmin]))
  if (error) return <Panel title="From first approach to win"><Empty>Could not be loaded: {error}</Empty></Panel>
  if (!data) return <Panel title="From first approach to win"><Spinner /></Panel>
  const { funnel, names } = data

  const cell = (part: Row, key: string, group: string) => {
    const m = part[key]
    const n = part.opportunities.count
    if (key === 'opportunities') return m.count ? <button className="hover:underline" onClick={() => setShown({ title: `${group}: opportunities`, records: m.records })}>{m.count}</button> : 0
    return m.count
      ? <button className="hover:underline whitespace-nowrap" onClick={() => setShown({ title: `${group}: ${key}`, records: m.records })}>{m.count} of {n} <span className="text-zinc-500">({rate(m.count, n)})</span></button>
      : <span className="text-zinc-500">{n ? `0 of ${n}` : '—'}</span>
  }
  const table = (part: 'approached' | 'inbound', title: string, first: string) => {
    const groups = funnel.groups.filter((g: Row) => g[part])
    return (
      <div className="border-t border-zinc-800 first:border-t-0">
        <h3 className="px-4 pt-4 text-xs font-semibold text-zinc-200">{title}</h3>
        {groups.length === 0 ? <Empty>None in this period, so there is no rate to show (—).</Empty> : (
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead className="text-zinc-400"><tr>{[FUNNEL_GROUPS[groupBy], first, ...OUTCOMES.map(o => o[1])].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2 whitespace-nowrap">{h}</th>)}</tr></thead>
              <tbody className="divide-y divide-zinc-800 text-zinc-200">
                {[...groups.map((g: Row) => [groupLabel(groupBy, g.key, names), g[part]]), ['Total', funnel.total[part]]].map(([label, p]: [string, Row], i: number) => (
                  <tr key={i} className={cn(label === 'Total' && 'font-semibold')}>
                    <th scope="row" className="text-left font-medium px-4 py-2">{label}</th>
                    <td className="px-4 py-2">{cell(p, 'opportunities', label)}</td>
                    {OUTCOMES.map(([k]) => <td key={k} className="px-4 py-2">{cell(p, k, label)}</td>)}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    )
  }
  return (
    <Panel title="From first approach to win"
      hint={`Opportunities first contacted ${from ? `since ${from}` : 'at any time'}, with what happened up to ${new Date(funnel.cutoff).toLocaleString('en-GB', { timeZone: REPORT_TZ, dateStyle: 'medium', timeStyle: 'short' })}. Drafts, tests, notes and repeat messages are not counted. A lead and its deal are one opportunity.`}>
      {table('approached', 'We approached them', 'Approached')}
      {table('inbound', 'They contacted us first', 'Enquiries')}
      <Dialog open={!!shown} onOpenChange={o => { if (!o) setShown(null) }}>
        <DialogContent>
          <DialogHeader><DialogTitle className="pr-6">{shown?.title}</DialogTitle></DialogHeader>
          <div className="divide-y divide-zinc-800">
            {shown?.records.map((r: Row) => (
              <Link key={r.id} href={hrefFor(r)} className="flex justify-between gap-3 py-2 text-sm text-zinc-200 hover:text-indigo-300">
                <span>{r.label}</span>{r.reason && <span className="text-xs text-zinc-500">{labelOf(LOSS_CATEGORIES, r.reason === 'uncategorised' ? null : r.reason, 'No category')}</span>}
              </Link>
            ))}
          </div>
        </DialogContent>
      </Dialog>
    </Panel>
  )
}

function groupLabel(groupBy: GroupBy, key: string, names: Record<string, string>) {
  if (key === 'unknown') return 'Unknown'
  if (groupBy === 'acquisition_channel') return labelOf(ACQUISITION_CHANNELS, key)
  if (groupBy === 'buyer_type') return labelOf(BUYER_TYPES, key)
  if (groupBy === 'service') return labelOf(SERVICES, key)
  if (groupBy === 'market_country') return countryName(key)
  if (groupBy === 'profile') return names[key] ?? `Profile ${key.slice(0, 8)}`
  return key
}

function Losses({ from }: { from: string | null }) {
  const { data, error } = useLoad(useCallback(async () => {
    let q = crmDb().from('deals').select('id, title, loss_category, closed_reason').eq('stage', 'Lost').order('stage_changed_at', { ascending: false })
    if (from) q = q.gte('stage_changed_at', jakartaDayStart(from))
    const { data: rows, error: failed } = await q
    if (failed) throw new Error(failed.message)
    return rows as Row[]
  }, [from]))
  const groups = Object.entries(Object.groupBy(data ?? [], d => d.loss_category ?? 'none')).sort((a, b) => b[1]!.length - a[1]!.length)
  return (
    <Panel title="Why deals were lost" hint="Deals closed as lost in the period">
      {error && <Empty>Could not be loaded: {error}</Empty>}
      {data && data.length === 0 && <Empty>No losses in this period.</Empty>}
      <div className="divide-y divide-zinc-800">
        {groups.map(([key, deals]) => (
          <details key={key} className="px-4 py-2.5 text-sm">
            <summary className="cursor-pointer text-zinc-200">{labelOf(LOSS_CATEGORIES, key === 'none' ? null : key, 'No category')} <span className="text-zinc-500">{deals!.length}</span></summary>
            {deals!.map(d => <Link key={d.id} href={`/dashboard/deals?id=${d.id}`} className="block py-1 pl-4 text-xs text-zinc-300 hover:text-indigo-300">{d.title} <span className="text-zinc-500">{d.closed_reason}</span></Link>)}
          </details>
        ))}
      </div>
    </Panel>
  )
}

/** Admin only: what each group cost and brought in. */
function Efficiency({ from, groupBy }: { from: string | null; groupBy: GroupBy }) {
  const { data, error } = useLoad(useCallback(() => rpc<Row[]>('acquisition_efficiency', { p_from: from, p_to: null, p_group_by: groupBy }), [from, groupBy]))
  return (
    <Panel title="Effort and return" hint={`Hours, spending and cash dated ${from ? `since ${from}` : 'at any time'}. Contribution is for contracts signed in the period. Anything not recorded is unknown, not zero.`}>
      {error && <Empty>Unavailable: {error}</Empty>}
      {!data && !error && <Spinner />}
      {data && data.length === 0 && <Empty>No hours, costs or payments recorded in this period.</Empty>}
      {data && data.length > 0 && (
        <div className="overflow-x-auto">
          <table className="w-full text-xs">
            <thead className="text-zinc-400"><tr>{[FUNNEL_GROUPS[groupBy], 'Sales hours', 'Cost of winning work', 'Cash collected', 'Contribution'].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2 whitespace-nowrap">{h}</th>)}</tr></thead>
            <tbody className="divide-y divide-zinc-800 text-zinc-200">
              {data.map(r => (
                <tr key={r.key}>
                  <th scope="row" className="text-left font-medium px-4 py-2">{groupLabel(groupBy, r.key, {})}</th>
                  <td className="px-4 py-2">{r.sales_hours ?? <span className="text-zinc-500">Unknown</span>}</td>
                  <td className="px-4 py-2"><Money by={r.acquisition_expenses} empty="Unknown" /></td>
                  <td className="px-4 py-2"><Money by={r.cash_collected} /></td>
                  <td className="px-4 py-2"><Money by={r.contribution} empty={r.contribution_unknown ? 'Unknown' : '—'} />{r.contribution_unknown > 0 && r.contribution && <span className="text-amber-300">{r.contribution_unknown} more unknown</span>}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Panel>
  )
}

function ReportsView() {
  const params = useSearchParams()
  const router = useRouter()
  const isAdmin = useIsAdmin()
  const period = PERIODS.some(p => p[1] === params.get('period')) ? params.get('period')! : '30'
  const groupBy = (Object.hasOwn(FUNNEL_GROUPS, params.get('group') ?? '') ? params.get('group') : 'acquisition_channel') as GroupBy
  const cutoff = params.get('cutoff') ?? ''
  const from = startOf(period)
  const set = (k: string, v: string) => {
    const next = new URLSearchParams(params.toString())
    if (v) next.set(k, v); else next.delete(k)
    router.replace(`/dashboard/reports?${next}`, { scroll: false })
  }
  return (
    <div className="p-6 max-w-6xl mx-auto space-y-6">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Reports</h1>
          <p className="text-zinc-400 text-sm mt-1">Click a number to see the records behind it. Different currencies are never added together.</p>
        </div>
        <div className="flex rounded-lg border border-zinc-700 overflow-hidden text-xs">
          {PERIODS.map(([label, v]) => (
            <button key={v} aria-pressed={period === v} onClick={() => set('period', v)} className={cn('px-3 py-2', period === v ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-400 hover:text-zinc-200')}>{label}</button>
          ))}
        </div>
      </div>
      <Metrics key={period} from={from} />
      <div className="flex flex-wrap items-end gap-3">
        <Labeled label="Group by"><Select size="sm" className="w-48" aria-label="Group by" value={groupBy} onValueChange={v => set('group', v)} options={optionsOf(FUNNEL_GROUPS)} /></Labeled>
        <Labeled label="Count outcomes up to"><input type="date" className={FIELD} value={cutoff} max={jakartaDate()} onChange={e => set('cutoff', e.target.value)} /></Labeled>
      </div>
      <Funnel from={from} groupBy={groupBy} cutoff={cutoff} />
      {isAdmin && <Efficiency from={from} groupBy={groupBy} />}
      <Losses from={from} />
      <WeeklyOutreach />
      <PilotReport />
    </div>
  )
}

export default function ReportsPage() {
  return <Suspense fallback={<Spinner />}><ReportsView /></Suspense>
}
