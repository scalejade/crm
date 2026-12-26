'use client'

import { useCallback } from 'react'
import Link from 'next/link'
import { AlarmClock, CalendarClock, CheckCircle2, MessageCircle } from 'lucide-react'
import { crmDb, rpc, useLoad, type Row } from '@/lib/crm-db'
import { decisionsFrom, loadInbox } from '@/lib/inbox-data'
import {
  REPORT_TZ, SEGMENTS, SEGMENT_KEYS, formatMoney, isActive, isStalled, jakartaDate, jakartaDayStart, jakartaYear, missingSteps,
  rankDecisions, rate, summarize, type Decision, type DecisionKind, type PipelineDeal,
} from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { cn } from '@/lib/utils'
import { Empty, Money, Panel, Spinner, Stat } from '@/components/crm/ui'

const KIND: Record<DecisionKind, { icon: React.ElementType; tone: string; due: string; plural: string; hash: string }> = {
  reply: { icon: MessageCircle, tone: 'text-sky-400', due: 'Received', plural: 'waiting for an answer', hash: 'replies' },
  deadline: { icon: CalendarClock, tone: 'text-violet-400', due: 'Deadline', plural: 'with a deadline this week', hash: 'upcoming' },
  overdue: { icon: AlarmClock, tone: 'text-red-400', due: 'Was due', plural: 'overdue', hash: 'overdue' },
  approval: { icon: CheckCircle2, tone: 'text-indigo-400', due: 'Requested', plural: 'waiting for approval', hash: 'decisions' },
}
const when = (iso: string | null) => iso ? new Date(iso).toLocaleString('en-GB', { timeZone: REPORT_TZ, day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—'

const RECENT_DAYS = 90
type Deal = PipelineDeal & Row

async function loadDeals(): Promise<Deal[]> {
  const { data, error } = await crmDb().from('deals')
    .select('id, title, stage, owner, value, currency, value_status, forecast_status, buyer_type, market_country, next_action, next_review_at, waiting_reason, stage_changed_at, scope_confirmed_activity_id')
  if (error) throw new Error(error.message)
  return data
}

function Decisions() {
  const { data, error } = useLoad(loadInbox)
  if (error && !data) return <Panel title="Today's decisions"><Empty>Could not be loaded: {error}</Empty></Panel>
  if (!data) return <Panel title="Today's decisions"><Spinner /></Panel>
  const ranked = rankDecisions(decisionsFrom(data))
  const top = ranked.slice(0, 3)
  const rest = ranked.slice(3)
  const more = (Object.keys(KIND) as DecisionKind[]).map(k => [k, rest.filter(d => d.kind === k).length] as const).filter(([, n]) => n > 0)
  return (
    <Panel title="Today's decisions" hint={`Buyer replies and deadlines first, then overdue work, then approvals. Times in ${REPORT_TZ}.`}
      action={<Link href="/dashboard/inbox" className="text-xs text-indigo-400 hover:underline">Open inbox</Link>}>
      {top.length === 0 && <Empty>Nothing needs a decision right now.</Empty>}
      <ol className="divide-y divide-zinc-800">
        {top.map(d => <DecisionRow key={`${d.kind}-${d.id}`} d={d} />)}
      </ol>
      {more.length > 0 && (
        <p className="px-4 py-3 border-t border-zinc-800 text-xs text-zinc-400">
          Also: {more.map(([k, n], i) => (
            <span key={k}>{i > 0 && ', '}<Link href={`/dashboard/inbox#${KIND[k].hash}`} className={cn('hover:underline', KIND[k].tone)}>{n} {KIND[k].plural}</Link></span>
          ))}
        </p>
      )}
    </Panel>
  )
}

function DecisionRow({ d }: { d: Decision }) {
  const { icon: Icon, tone, due } = KIND[d.kind]
  return (
    <li>
      <Link href={d.href} className="flex gap-3 px-4 py-3 hover:bg-zinc-800/40 focus-visible:outline-none focus-visible:bg-zinc-800/60">
        <Icon className={cn('w-4 h-4 mt-0.5 shrink-0', tone)} aria-hidden />
        <span className="flex-1 min-w-0">
          <span className="block text-sm font-medium text-zinc-100 break-words">{d.action}</span>
          <span className="block text-xs text-zinc-400 mt-0.5 break-words">{d.buyer} · {d.reason}</span>
          <span className="block text-xs text-zinc-500 mt-0.5">{due} {when(d.due)} · owner {d.owner ?? 'unassigned'}</span>
        </span>
      </Link>
    </li>
  )
}

/** Active pipeline by view. Every number links to its deals. */
function Performance({ deals, now }: { deals: Deal[]; now: number }) {
  const year = jakartaYear(now)
  const yearStart = `${year}-01-01`
  const wonThisYear = (d: Deal) => d.stage === 'Won' && d.stage_changed_at! >= jakartaDayStart(yearStart)
  const rows = [
    { key: '', label: 'All opportunities', includes: () => true },
    ...SEGMENT_KEYS.map(k => ({ key: k as string, label: SEGMENTS[k].label, includes: SEGMENTS[k].includes })),
  ]
  const num = (n: number, href: string) => n ? <Link href={href} className="text-zinc-100 hover:text-indigo-300 hover:underline">{n}</Link> : <span className="text-zinc-500">0</span>
  return (
    <Panel title="Commercial performance"
      hint={`Active forecast today; wins since 1 January ${year}. An overseas agency is in two views, so don't add the views together.`}>
      <div className="overflow-x-auto">
        <table className="w-full text-sm">
          <thead className="text-xs text-zinc-400">
            <tr>{['View', 'Active deals', 'Active pipeline', 'Unpriced', 'Buyer confirmed', 'Wins', 'Stalled'].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2 whitespace-nowrap">{h}</th>)}</tr>
          </thead>
          <tbody className="divide-y divide-zinc-800">
            {rows.map(r => {
              const mine = deals.filter(r.includes)
              const active = mine.filter(isActive)
              const s = summarize(active)
              const link = (q = '') => `/dashboard/pipeline?view=list${r.key ? `&segment=${r.key}` : ''}${q}`
              return (
                <tr key={r.key}>
                  <th scope="row" className="text-left font-medium px-4 py-2.5 text-zinc-200 whitespace-nowrap">{r.label}</th>
                  <td className="px-4 py-2.5">{num(s.count, link('&status=open'))}</td>
                  <td className="px-4 py-2.5 text-emerald-400">{s.totals.length ? <Link href={link('&status=open&price=priced')} className="hover:underline"><Money by={s.totals} /></Link> : <Money />}</td>
                  <td className="px-4 py-2.5">{num(s.unpriced, link('&status=open&price=unpriced'))}</td>
                  <td className="px-4 py-2.5">{num(active.filter(d => d.scope_confirmed_activity_id).length, link('&confirmed=1'))}</td>
                  <td className="px-4 py-2.5">{num(mine.filter(wonThisYear).length, link(`&stage=Won&forecast=all&changed_from=${yearStart}`))}</td>
                  <td className="px-4 py-2.5">{num(active.filter(d => isStalled(d, now)).length, link('&stalled=1'))}</td>
                </tr>
              )
            })}
          </tbody>
        </table>
      </div>
    </Panel>
  )
}

function MoneyAndCapacity({ year }: { year: number }) {
  const load = useCallback(async () => {
    const [finance, health, capacity] = await Promise.all([
      rpc('finance_summary', { p_year: year }), rpc('business_health', { p_year: year }), rpc('capacity_overview', { p_weeks: 4 }),
    ])
    return { finance, health, capacity }
  }, [year])
  const { data, error } = useLoad(load)
  if (error) return <Panel title={`Money in ${year}`}><Empty>Unavailable: {error}</Empty></Panel>
  if (!data) return <Panel title={`Money in ${year}`}><Spinner /></Panel>
  const { finance: f, health, capacity } = data
  const cur: string = f.currency
  const total = (r: Row) => `${r.complete ? '' : 'at least '}${formatMoney(r.total, cur)}`
  const gap = (r: Row) => r.complete ? undefined : r.missing.length === 1 ? '1 amount needs an exchange rate' : `${r.missing.length} amounts need an exchange rate`
  const href = (hash: string) => `/dashboard/finance?year=${year}&open=${hash}`

  const customers = [...health.customers].sort((a: Row, b: Row) => b.earned.total - a.earned.total)
  const complete = customers.every((c: Row) => c.earned.complete)
  const earnedTotal = customers.reduce((s: number, c: Row) => s + Number(c.earned.total), 0)
  const weeks = capacity.founders.flatMap((x: Row) => (x.weeks ?? []).map((w: Row) => ({ ...w, founder: x.name })))
  const over = weeks.filter((w: Row) => w.over_confirmed || w.over_proposed)
  const known = weeks.filter((w: Row) => w.free_hours !== null)

  return (
    <section className="space-y-2" aria-labelledby="money-heading">
      <h2 id="money-heading" className="text-sm font-semibold text-zinc-100">Money and capacity</h2>
      <p className="text-xs text-zinc-500">Calendar year {year} in {REPORT_TZ}, from recorded contracts, invoices and receipts. Outstanding and expected amounts are as of today.</p>
      <div className="grid sm:grid-cols-2 lg:grid-cols-3 gap-3">
        <Stat label="Earned services revenue" value={total(f.earned)} href={href('earned')} note={gap(f.earned) ?? 'Confirmed against completed work'} />
        <Stat label="Remaining to target" href={href('target')}
          value={!f.target ? 'No target set' : f.target.above_target > 0 ? `${formatMoney(f.target.above_target, cur)} above` : formatMoney(f.target.remaining, cur)}
          note={f.target ? `Target ${formatMoney(f.target.amount, f.target.currency)}${f.target.complete ? '' : ' · earned revenue is incomplete'}` : 'Set one in Finance'} />
        <Stat label="Cash collected" value={total(f.cash_collected)} href={href('cash_collected')} note={gap(f.cash_collected) ?? 'Less refunds, by settlement date'} />
        <Stat label="Outstanding invoices" value={total(f.outstanding)} href={href('outstanding')} note={gap(f.outstanding) ?? 'Issued, less credits and payments'} />
        <Stat label="Expected collections" value={total(f.expected_collections)} href={href('expected_collections')}
          tone={f.expected_collections.overdue.length ? 'text-amber-300' : undefined}
          note={f.expected_collections.overdue.length ? `${f.expected_collections.overdue.length} overdue` : gap(f.expected_collections) ?? 'Unpaid invoices and future milestones'} />
        <Stat label="Capacity, next 4 weeks" href="/dashboard/capacity" tone={over.length ? 'text-amber-300' : undefined}
          value={!known.length ? 'No hours entered' : over.length ? `${over.length} week${over.length === 1 ? '' : 's'} over` : `${known.reduce((s: number, w: Row) => s + Number(w.free_hours), 0)} h free`}
          note={over.length ? `${over[0].founder}, week of ${over[0].week}` : known.length < weeks.length ? 'Some weeks have no hours entered' : 'After sales, admin and confirmed work'} />
        <Stat label="Largest customer" href={href('customers')}
          value={earnedTotal > 0 ? `${complete ? '' : '~'}${rate(customers[0].earned.total, earnedTotal)}` : '—'}
          note={earnedTotal > 0 ? `${customers[0].name}, share of revenue earned in ${year}${complete ? '' : ' (some amounts have no rate)'}` : complete ? `No revenue earned in ${year} yet` : 'Earned amounts need an exchange rate'} />
      </div>
    </section>
  )
}

function Health({ deals, now }: { deals: Deal[]; now: number }) {
  const load = useCallback(async () => {
    const { count, error } = await crmDb().from('follow_ups').select('id', { count: 'exact', head: true }).eq('status', 'open').lt('due_at', new Date(now).toISOString())
    if (error) throw new Error(error.message)
    return count as number
  }, [now])
  const overdue = useLoad(load)
  const from = jakartaDate(now - RECENT_DAYS * 86400_000)
  const missing = deals.filter(d => missingSteps(d).length)
  const lost = deals.filter(d => d.stage === 'Lost' && d.stage_changed_at! >= jakartaDayStart(from))
  return (
    <section className="space-y-2" aria-labelledby="health-heading">
      <h2 id="health-heading" className="text-sm font-semibold text-zinc-100">Business health</h2>
      <div className="grid sm:grid-cols-3 gap-3">
        <Stat label="Overdue follow-ups" value={overdue.error ? 'Unavailable' : overdue.data ?? '…'} href="/dashboard/inbox#overdue" note="Open and past due, now" />
        <Stat label="Missing a next step" value={missing.length} href="/dashboard/pipeline?view=list&cleanup=1" note="Active deals with no owner, next action or review date" />
        <Stat label="Recent losses" value={lost.length} href={`/dashboard/pipeline?view=list&stage=Lost&forecast=all&changed_from=${from}`} note={`Closed in the last ${RECENT_DAYS} days`} />
      </div>
    </section>
  )
}

export default function DashboardPage() {
  const isAdmin = useIsAdmin()
  const load = useCallback(async () => ({ deals: await loadDeals(), now: Date.now() }), [])
  const { data, error } = useLoad(load)

  return (
    <div className="p-6 max-w-6xl mx-auto space-y-6">
      <h1 className="text-2xl font-bold text-zinc-100">Overview</h1>
      <Decisions />
      {error && <p className="text-sm text-red-400">Deals could not be loaded: {error}</p>}
      {!data && !error && <Spinner />}
      {data && <Performance deals={data.deals} now={data.now} />}
      {isAdmin && data && <MoneyAndCapacity year={jakartaYear(data.now)} />}
      {isAdmin === false && (
        <Panel title="Money and capacity"><Empty>Unavailable. Only admins can see contracts, collections and founder hours.</Empty></Panel>
      )}
      {data && <Health deals={data.deals} now={data.now} />}
    </div>
  )
}
