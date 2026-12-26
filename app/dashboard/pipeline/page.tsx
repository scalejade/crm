'use client'

import { Suspense, useCallback, useMemo, useState } from 'react'
import Link from 'next/link'
import { useRouter, useSearchParams } from 'next/navigation'
import type { DealWithRelations, DealStage } from '@/types/database'
import { crmDb, useLoad } from '@/lib/crm-db'
import {
  LOSS_CATEGORIES, OWNERS, SEGMENTS, SEGMENT_KEYS, SERVICES, VALUE_STATUSES, countryName, dealValue, isActive, isClosed, isPriced, isStalled,
  jakartaDayStart, labelOf, missingSteps, summarize, type SegmentKey,
} from '@/lib/commercial'
import { DealForm, LostDialog, STAGES } from '@/components/crm/deal-form'
import { optionsOf } from '@/components/crm/classification'
import { Money, Spinner } from '@/components/crm/ui'
import { Button } from '@/components/ui/button'
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogTrigger } from '@/components/ui/dialog'
import { toast } from 'sonner'
import { Select, opts } from '@/components/ui/select'
import { Plus, ChevronRight, Trash2, FileText, LayoutGrid, List } from 'lucide-react'
import { cn } from '@/lib/utils'

const STAGE_COLORS: Record<DealStage, string> = {
  New: 'border-zinc-600',
  Qualified: 'border-sky-600',
  Contacted: 'border-cyan-600',
  Discovery: 'border-blue-600',
  'Solution review': 'border-indigo-500',
  'Proposal sent': 'border-violet-600',
  Negotiation: 'border-amber-500',
  Won: 'border-emerald-500',
  Lost: 'border-red-600',
}

const STAGE_HEADER_COLORS: Record<DealStage, string> = {
  New: 'text-zinc-400',
  Qualified: 'text-sky-400',
  Contacted: 'text-cyan-400',
  Discovery: 'text-blue-400',
  'Solution review': 'text-indigo-400',
  'Proposal sent': 'text-violet-400',
  Negotiation: 'text-amber-400',
  Won: 'text-emerald-400',
  Lost: 'text-red-400',
}

function Fee({ deal }: { deal: PipelineDeal }) {
  if (!isPriced(deal)) return <span className="text-sm text-zinc-500">Unpriced{deal.value_review && <span className="text-amber-400"> · was 0</span>}</span>
  return (
    <span>
      <span className="text-sm font-semibold text-emerald-400 tabular-nums">{dealValue(deal)}</span>
      <span className="block text-[11px] text-zinc-500">{labelOf(VALUE_STATUSES, deal.value_status)}</span>
    </span>
  )
}

function DealCard({
  deal,
  onStageChange,
  onDelete,
}: {
  deal: PipelineDeal
  onStageChange: (deal: PipelineDeal, stage: DealStage) => void
  onDelete: (id: string) => void
}) {
  const currentIndex = STAGES.indexOf(deal.stage)

  return (
    <div className={cn('bg-zinc-900 border-l-2 border border-zinc-800 rounded-lg p-3 select-none', STAGE_COLORS[deal.stage])}>
      <div className="flex items-start justify-between gap-1">
        <Link href={`/dashboard/deals?id=${deal.id}`} className="font-medium text-zinc-100 text-sm leading-snug flex-1 hover:text-indigo-300">{deal.title}</Link>
        <button
          onClick={() => onDelete(deal.id)}
          aria-label={`Delete ${deal.title}`}
          className="p-1 rounded text-zinc-600 hover:text-red-400 hover:bg-zinc-800 transition-colors shrink-0 -mt-0.5 -mr-0.5"
        >
          <Trash2 className="w-3.5 h-3.5" />
        </button>
      </div>

      <div className="flex items-center gap-1 mt-1.5">
        <Fee deal={deal} />
        {deal.owner && (
          <span className="ml-auto text-[10px] uppercase tracking-wide text-zinc-500 bg-zinc-800 rounded px-1.5 py-0.5">
            {deal.owner}
          </span>
        )}
      </div>

      {(deal.contacts || companyOf(deal)) && (
        <p className="text-xs text-zinc-500 mt-1 truncate">{[deal.contacts?.full_name, companyOf(deal)].filter(Boolean).join(' · ')}</p>
      )}
      {(deal.market_country || deal.service) && (
        <p className="text-xs text-zinc-500 mt-1">{[deal.market_country && countryName(deal.market_country), deal.service && labelOf(SERVICES, deal.service)].filter(Boolean).join(' · ')}</p>
      )}
      {deal.next_action && (
        <p className="text-xs text-indigo-300 mt-1.5 line-clamp-2">
          Next: {deal.next_action}
          {deal.next_review_at ? ` · ${new Date(deal.next_review_at).toLocaleDateString()}` : ''}
        </p>
      )}
      {missingSteps(deal).length > 0 && <p className="text-xs text-amber-400 mt-1.5">Needs {missingSteps(deal).join(', ')}</p>}
      {deal.notes && (
        <p className="flex items-start gap-1 text-xs text-zinc-500 mt-1.5 line-clamp-2 leading-relaxed">
          <FileText className="w-3 h-3 shrink-0 mt-0.5" />
          {deal.notes}
        </p>
      )}

      <div className="flex items-center gap-1 mt-2">
        {currentIndex > 0 && (
          <button
            onClick={() => onStageChange(deal, STAGES[currentIndex - 1])}
            className="text-xs text-zinc-500 hover:text-zinc-300 px-1.5 py-0.5 rounded hover:bg-zinc-800 transition-colors flex items-center gap-0.5"
          >
            <ChevronRight className="w-3 h-3 rotate-180" />
            {STAGES[currentIndex - 1]}
          </button>
        )}
        <span className="flex-1" />
        {currentIndex < STAGES.length - 1 && (
          <button
            onClick={() => onStageChange(deal, STAGES[currentIndex + 1])}
            className="text-xs text-zinc-500 hover:text-zinc-300 px-1.5 py-0.5 rounded hover:bg-zinc-800 transition-colors flex items-center gap-0.5"
          >
            {STAGES[currentIndex + 1]}
            <ChevronRight className="w-3 h-3" />
          </button>
        )}
      </div>
    </div>
  )
}

type PipelineDeal = DealWithRelations & { companies?: { name: string; country: string | null } | null }

const companyOf = (d: PipelineDeal) => d.companies?.name ?? d.contacts?.companies?.name ?? null
const countryOf = (d: PipelineDeal) => d.companies?.country ?? d.contacts?.companies?.country ?? null
const isOverdue = (d: PipelineDeal, now: number) => !!d.next_review_at && Date.parse(d.next_review_at) < now && !isClosed(d)

/** All filters live in the URL, so any view can be bookmarked or shared. */
function matches(d: PipelineDeal, q: (k: string) => string, now: number) {
  const segment = q('segment') as SegmentKey
  const forecast = q('forecast') || 'active'
  return (forecast === 'all' || d.forecast_status === forecast) &&
    (!Object.hasOwn(SEGMENTS, segment) || SEGMENTS[segment].includes(d)) &&
    (!q('owner') || d.owner === q('owner')) &&
    (!q('stage') || d.stage === q('stage')) &&
    (!q('source') || d.source === q('source')) &&
    (!q('country') || countryOf(d) === q('country')) &&
    (!q('market') || (d.market_country ?? 'unknown') === q('market')) &&
    (!q('service') || (d.service ?? 'unknown') === q('service')) &&
    (!q('next_action') || (q('next_action') === 'set' ? !!d.next_action : !d.next_action && !isClosed(d))) &&
    (!q('price') || (q('price') === 'priced') === isPriced(d)) &&
    (!q('changed_from') || d.stage_changed_at >= jakartaDayStart(q('changed_from'))) &&
    (!q('status') || !isClosed(d)) &&
    (!q('overdue') || isOverdue(d, now)) &&
    (!q('confirmed') || (isActive(d) && !!d.scope_confirmed_activity_id)) &&
    (!q('stalled') || isStalled(d, now)) &&
    (!q('cleanup') || missingSteps(d).length > 0) &&
    (!q('review') || d.value_review)
}

const FILTER_KEYS = ['owner', 'stage', 'source', 'country', 'market', 'service', 'next_action', 'price', 'changed_from', 'status',
  'overdue', 'confirmed', 'stalled', 'cleanup', 'review', 'forecast']
const TOGGLES: [key: string, label: string][] = [
  ['cleanup', 'Missing a next step'], ['overdue', 'Overdue review'], ['stalled', 'Stalled'], ['confirmed', 'Buyer confirmed'],
]

function PipelineView() {
  const params = useSearchParams()
  const router = useRouter()
  const q = (k: string) => { const v = params.get(k) ?? ''; return v === '0' ? '' : v }
  const setParams = (patch: Record<string, string>) => {
    const next = new URLSearchParams(params.toString())
    for (const [k, v] of Object.entries(patch)) if (v) next.set(k, v); else next.delete(k)
    router.replace(`/dashboard/pipeline?${next}`, { scroll: false })
  }
  const view = q('view') === 'list' ? 'list' : 'board'
  const segment = Object.hasOwn(SEGMENTS, q('segment')) ? (q('segment') as SegmentKey) : ''
  const [createOpen, setCreateOpen] = useState(false)
  const [losing, setLosing] = useState<PipelineDeal | null>(null)

  const { data, error, reload } = useLoad(useCallback(async () => {
    const { data: rows, error: failed } = await crmDb()
      .from('deals')
      // deals↔contacts has two paths (deals.contact_id and deal_participants): name the FK.
      .select('*, contacts!deals_contact_id_fkey(*, companies(*)), companies(name, country)')
      .order('created_at', { ascending: false })
    if (failed) throw new Error(failed.message)
    return { deals: rows as PipelineDeal[], now: Date.now() }
  }, []))
  const deals = useMemo(() => data?.deals ?? [], [data])
  const now = data?.now ?? 0

  const handleStageChange = async (deal: PipelineDeal, stage: DealStage) => {
    if (stage === 'Lost') { setLosing(deal); return }
    const { error: failed } = await crmDb().from('deals').update({ stage }).eq('id', deal.id)
    if (failed) toast.error(failed.message)
    reload() // refresh version / stage_changed_at set by the database
  }

  const handleDelete = async (id: string) => {
    if (!confirm('Delete this deal?')) return
    const { error: failed } = await crmDb().from('deals').delete().eq('id', id)
    if (failed) toast.error(failed.code === '23503' ? 'This deal has commercial records, so it cannot be deleted.' : failed.message)
    else toast.success('Deal deleted')
    reload()
  }

  const unique = (values: (string | null | undefined)[]) => [...new Set(values.filter(Boolean))] as string[]
  const sources = useMemo(() => unique(deals.map(d => d.source)), [deals])
  const countries = useMemo(() => unique(deals.map(countryOf)), [deals])
  const markets = useMemo(() => unique(deals.map(d => d.market_country)), [deals])

  const visible = deals.filter(d => matches(d, q, now))
  const active = visible.filter(isActive)
  const totals = summarize(active)
  const inSegment = (k: SegmentKey | '') => deals.filter(d => isActive(d) && (!k || SEGMENTS[k].includes(d))).length
  const review = deals.filter(d => d.value_review).length
  const missing = active.filter(d => missingSteps(d).length).length
  const filtered = FILTER_KEYS.some(k => q(k))
  const stageDeals = (stage: DealStage) => visible.filter(d => d.stage === stage)
  const viewLink = (k: string) => { const n = new URLSearchParams(params.toString()); if (k) n.set('segment', k); else n.delete('segment'); return `/dashboard/pipeline?${n}` }

  return (
    <div className="p-6">
      <div className="flex flex-wrap items-center justify-between gap-3 mb-4">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Pipeline</h1>
          <p className="text-zinc-400 text-sm mt-1">
            {segment ? SEGMENTS[segment].description : 'Every opportunity, once'}
            {!q('forecast') && ' · monitor, disqualified and do-not-contact deals are hidden'}
          </p>
        </div>
        <div className="flex items-center gap-2">
          <div className="flex rounded-lg border border-zinc-700 overflow-hidden">
            {([['board', LayoutGrid, 'Board'], ['list', List, 'List']] as const).map(([v, Icon, label]) => (
              <button key={v} onClick={() => setParams({ view: v })} aria-pressed={view === v} aria-label={label} title={label}
                className={cn('px-2.5 py-1.5', view === v ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-500')}><Icon className="w-4 h-4" /></button>
            ))}
          </div>
          <Dialog open={createOpen} onOpenChange={setCreateOpen}>
            <DialogTrigger asChild>
              <Button><Plus className="h-4 w-4" /> Add Deal</Button>
            </DialogTrigger>
            <DialogContent className="max-w-2xl">
              <DialogHeader><DialogTitle>New Deal</DialogTitle></DialogHeader>
              <DealForm onSave={() => { setCreateOpen(false); reload() }} onClose={() => setCreateOpen(false)} />
            </DialogContent>
          </Dialog>
        </div>
      </div>

      <nav aria-label="Saved views" className="flex gap-1 overflow-x-auto border-b border-zinc-800 mb-4">
        {(['', ...SEGMENT_KEYS] as const).map(k => (
          <Link key={k} href={viewLink(k)} replace scroll={false} aria-current={segment === k ? 'page' : undefined}
            className={cn('px-3 py-2 text-sm whitespace-nowrap border-b-2 -mb-px', segment === k ? 'border-indigo-500 text-zinc-100' : 'border-transparent text-zinc-400 hover:text-zinc-200')}>
            {k ? SEGMENTS[k].label : 'All opportunities'} <span className="text-xs text-zinc-500">{inSegment(k)}</span>
          </Link>
        ))}
      </nav>

      {data && (
        <div className="flex flex-wrap gap-x-8 gap-y-3 mb-4 text-sm">
          <div><p className="text-xs text-zinc-400">Active deals shown</p><p className="font-semibold text-zinc-100">{totals.count}</p></div>
          <div><p className="text-xs text-zinc-400">Active pipeline</p><p className="font-semibold text-emerald-400"><Money by={totals.totals} /></p></div>
          <div><p className="text-xs text-zinc-400">Unpriced</p><p className="font-semibold text-zinc-100">{totals.unpriced}</p></div>
          <div><p className="text-xs text-zinc-400">Buyer confirmed</p><p className="font-semibold text-zinc-100">{active.filter(d => d.scope_confirmed_activity_id).length}</p></div>
          <div><p className="text-xs text-zinc-400">Missing a next step</p><p className={cn('font-semibold', missing ? 'text-amber-400' : 'text-zinc-100')}>{missing}</p></div>
        </div>
      )}
      {segment && <p className="text-xs text-zinc-500 mb-4">An overseas agency appears under both Technology Partnerships and International Projects. Use All opportunities for the total.</p>}

      <div className="flex flex-wrap items-center gap-2 mb-3">
        <Select size="sm" className="w-36" aria-label="Owner" value={q('owner')} onValueChange={v => setParams({ owner: v })}
          options={[{ value: '', label: 'All owners' }, ...opts(OWNERS)]} />
        <Select size="sm" className="w-40" aria-label="Stage" value={q('stage')} onValueChange={v => setParams({ stage: v })}
          options={[{ value: '', label: 'All stages' }, ...opts(STAGES)]} />
        <Select size="sm" className="w-44" aria-label="Service" value={q('service')} onValueChange={v => setParams({ service: v })}
          options={[...optionsOf(SERVICES, 'All services'), { value: 'unknown', label: 'Unknown service' }]} />
        <Select size="sm" className="w-40" aria-label="Buyer's country" value={q('market')} onValueChange={v => setParams({ market: v })}
          options={[{ value: '', label: 'All markets' }, ...markets.map(m => ({ value: m, label: countryName(m) })), { value: 'unknown', label: 'Unknown market' }]} />
        <Select size="sm" className="w-36" aria-label="Source" value={q('source')} onValueChange={v => setParams({ source: v })}
          options={[{ value: '', label: 'All sources' }, ...opts(sources)]} />
        <Select size="sm" className="w-44" aria-label="Company country" value={q('country')} onValueChange={v => setParams({ country: v })}
          options={[{ value: '', label: 'Any company country' }, ...opts(countries)]} />
        <Select size="sm" className="w-36" aria-label="Fee" value={q('price')} onValueChange={v => setParams({ price: v })}
          options={[{ value: '', label: 'Any fee' }, { value: 'priced', label: 'Priced' }, { value: 'unpriced', label: 'Unpriced' }]} />
        <Select size="sm" className="w-40" aria-label="Next action" value={q('next_action')} onValueChange={v => setParams({ next_action: v })}
          options={[{ value: '', label: 'Any next action' }, { value: 'set', label: 'Has next action' }, { value: 'missing', label: 'No next action' }]} />
        <Select size="sm" className="w-40" aria-label="Forecast" value={q('forecast') || 'active'} onValueChange={v => setParams({ forecast: v === 'active' ? '' : v })}
          options={[{ value: 'active', label: 'Active forecast' }, { value: 'all', label: 'All deals' }, { value: 'monitor', label: 'Monitor' },
            { value: 'disqualified', label: 'Disqualified' }, { value: 'do_not_contact', label: 'Do not contact' }]} />
      </div>
      <div className="flex flex-wrap items-center gap-2 mb-5 text-xs">
        {[...TOGGLES, ...(review || q('review') ? [['review', `Fee recorded as 0 (${review})`] as [string, string]] : [])].map(([k, label]) => (
          <button key={k} aria-pressed={!!q(k)} onClick={() => setParams({ [k]: q(k) ? '' : '1' })}
            className={cn('rounded-full border px-3 py-1.5', q(k) ? 'border-indigo-500 bg-indigo-500/10 text-zinc-100' : 'border-zinc-700 text-zinc-400 hover:text-zinc-200')}>{label}</button>
        ))}
        {q('changed_from') && <span className="text-zinc-400">In this stage since {q('changed_from')} or later</span>}
        {q('status') && <span className="text-zinc-400">Open deals only</span>}
        {filtered && <button className="text-indigo-400 hover:underline" onClick={() => setParams(Object.fromEntries(FILTER_KEYS.map(k => [k, ''])))}>Clear filters</button>}
        <span className="ml-auto text-zinc-500">{visible.length} of {deals.length} deals</span>
      </div>
      {!!q('review') && <p className="text-xs text-amber-300 mb-4">These older deals were saved with a fee of 0. Open each one and enter the fee, or save it as Unpriced.</p>}

      {error && <p className="text-sm text-red-400 mb-4">Deals could not be loaded: {error}</p>}
      {!data ? (!error && <Spinner />) : view === 'list' ? (
        <div className="border border-zinc-800 rounded-xl overflow-x-auto">
          <table className="w-full text-sm">
            <thead className="bg-zinc-900 text-xs text-zinc-400">
              <tr>
                {['Deal', 'Stage', 'Owner', 'Company', 'Market', 'Service', 'Source', 'Our fee', 'Next action', 'Review', 'Days in stage'].map(h => (
                  <th key={h} scope="col" className="text-left font-medium px-3 py-2 whitespace-nowrap">{h}</th>
                ))}
              </tr>
            </thead>
            <tbody className="divide-y divide-zinc-800">
              {visible.map(d => {
                const gaps = missingSteps(d)
                return (
                  <tr key={d.id} className="hover:bg-zinc-900/60">
                    <td className="px-3 py-2 min-w-48"><Link href={`/dashboard/deals?id=${d.id}`} className="text-zinc-100 hover:text-indigo-300">{d.title}</Link>
                      {!!q('cleanup') && <span className="block text-xs text-amber-400">Needs {gaps.join(', ')}</span>}</td>
                    <td className={cn('px-3 py-2 whitespace-nowrap', STAGE_HEADER_COLORS[d.stage])}>{d.stage}
                      {d.stage === 'Lost' && <span className="block text-xs text-zinc-500">{labelOf(LOSS_CATEGORIES, d.loss_category, 'No category')}</span>}</td>
                    <td className="px-3 py-2 text-zinc-400">{d.owner ?? '—'}</td>
                    <td className="px-3 py-2 text-zinc-400">{companyOf(d) ?? '—'}</td>
                    <td className="px-3 py-2 text-zinc-400 whitespace-nowrap">{d.market_country ? countryName(d.market_country) : '—'}</td>
                    <td className="px-3 py-2 text-zinc-400">{labelOf(SERVICES, d.service, '—')}</td>
                    <td className="px-3 py-2 text-zinc-400">{d.source ?? '—'}</td>
                    <td className="px-3 py-2 whitespace-nowrap"><Fee deal={d} /></td>
                    <td className="px-3 py-2 text-zinc-300 min-w-40">{d.next_action ?? (d.waiting_reason ? `Waiting: ${d.waiting_reason}` : isClosed(d) ? '—' : <span className="text-amber-400">none</span>)}</td>
                    <td className={cn('px-3 py-2 whitespace-nowrap', isOverdue(d, now) ? 'text-red-400' : 'text-zinc-400')}>
                      {d.next_review_at ? new Date(d.next_review_at).toLocaleDateString() : '—'}
                    </td>
                    <td className="px-3 py-2 text-zinc-400">{Math.floor((now - Date.parse(d.stage_changed_at)) / 86400_000)}</td>
                  </tr>
                )
              })}
              {visible.length === 0 && (
                <tr><td colSpan={11} className="px-3 py-6 text-center text-xs text-zinc-500">{deals.length ? 'No deals match these filters.' : 'No deals yet. Convert a qualified lead or add a deal.'}</td></tr>
              )}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="flex gap-4 overflow-x-auto pb-4" style={{ minHeight: 'calc(100vh - 320px)' }}>
          {STAGES.filter(s => !q('stage') || s === q('stage')).map(stage => {
            const rows = stageDeals(stage)
            const sum = summarize(rows)
            return (
              <section key={stage} aria-label={stage} className="flex-shrink-0 w-64 flex flex-col">
                <div className="flex items-start justify-between mb-3">
                  <div>
                    <span className={cn('text-sm font-semibold', STAGE_HEADER_COLORS[stage])}>{stage}</span>
                    <span className="ml-2 text-xs text-zinc-500 bg-zinc-800 rounded-full px-1.5 py-0.5">{rows.length}</span>
                  </div>
                  <span className="text-xs font-medium text-right">
                    {sum.totals.length > 0 && <Money by={sum.totals} className="text-emerald-500" />}
                    {sum.unpriced > 0 && <span className="block text-zinc-500">{sum.unpriced} unpriced</span>}
                  </span>
                </div>
                <div className="flex flex-col gap-2 flex-1">
                  {rows.map(deal => <DealCard key={deal.id} deal={deal} onStageChange={handleStageChange} onDelete={handleDelete} />)}
                  {rows.length === 0 && <div className="border-2 border-dashed border-zinc-800 rounded-lg p-4 text-center text-xs text-zinc-500">No deals</div>}
                </div>
              </section>
            )
          })}
        </div>
      )}
      <LostDialog deal={losing} onClose={() => setLosing(null)} onDone={reload} />
    </div>
  )
}

export default function PipelinePage() {
  return <Suspense fallback={<Spinner />}><PipelineView /></Suspense>
}
