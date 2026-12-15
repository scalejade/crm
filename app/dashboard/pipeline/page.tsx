'use client'

import { Suspense, useEffect, useMemo, useState, useCallback } from 'react'
import Link from 'next/link'
import { useSearchParams } from 'next/navigation'
import { supabase } from '@/lib/supabase'
import { useAuth } from '@/lib/auth-context'
import type { DealWithRelations, DealStage, ContactWithRelations } from '@/types/database'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogTrigger } from '@/components/ui/dialog'
import { toast } from 'sonner'
import { Textarea } from '@/components/ui/textarea'
import { Select, opts } from '@/components/ui/select'
import { Plus, Loader2, DollarSign, ChevronRight, Trash2, FileText, LayoutGrid, List } from 'lucide-react'
import { cn } from '@/lib/utils'

const STAGES: DealStage[] = [
  'New', 'Qualified', 'Contacted', 'Discovery', 'Solution review',
  'Proposal sent', 'Negotiation', 'Won', 'Lost',
]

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

const CURRENCIES = ['USD', 'SGD', 'IDR', 'EUR', 'AUD', 'MYR']

function formatMoney(amount: number, currency: string) {
  try {
    return amount.toLocaleString('en-US', { style: 'currency', currency, maximumFractionDigits: 0 })
  } catch {
    return `${currency} ${amount.toLocaleString('en-US')}`
  }
}

/** Sum estimated values per currency; amounts in different currencies are never added together. */
function totalsByCurrency(deals: DealWithRelations[]) {
  const totals = new Map<string, number>()
  for (const d of deals) if (d.value) totals.set(d.currency ?? 'USD', (totals.get(d.currency ?? 'USD') ?? 0) + Number(d.value))
  return [...totals.entries()]
}

function AddDealForm({ onSave, onClose }: { onSave: () => void; onClose: () => void }) {
  const { user } = useAuth()
  const [title, setTitle] = useState('')
  const [value, setValue] = useState('')
  const [stage, setStage] = useState<DealStage>('New')
  const [currency, setCurrency] = useState('USD')
  const [notes, setNotes] = useState('')
  const [contactId, setContactId] = useState('')
  const [contacts, setContacts] = useState<ContactWithRelations[]>([])
  const [saving, setSaving] = useState(false)

  useEffect(() => {
    supabase.schema('crm').from('contacts').select('*, companies(*)').order('full_name').then(({ data }) => {
      setContacts((data as ContactWithRelations[]) ?? [])
    })
  }, [])

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!user) return
    setSaving(true)
    const { error } = await supabase.schema('crm').from('deals').insert({
      title, value: parseFloat(value) || 0, stage, currency,
      notes: notes.trim() || null,
      contact_id: contactId || null, user_id: user.id,
    })
    if (error) toast.error(error.message)
    else { toast.success('Deal created'); onSave() }
    setSaving(false)
  }

  return (
    <form onSubmit={handleSubmit} className="space-y-4">
      <div className="space-y-1.5">
        <Label>Deal Title *</Label>
        <Input value={title} onChange={e => setTitle(e.target.value)} placeholder="e.g. Enterprise SaaS Deal" required />
      </div>
      <div className="grid grid-cols-3 gap-3">
        <div className="space-y-1.5">
          <Label>Estimated value</Label>
          <Input value={value} onChange={e => setValue(e.target.value)} placeholder="10000" type="number" min="0" step="0.01" />
        </div>
        <div className="space-y-1.5">
          <Label>Currency</Label>
          <Select value={currency} onValueChange={setCurrency} options={opts(CURRENCIES)} />
        </div>
        <div className="space-y-1.5">
          <Label>Stage</Label>
          <Select value={stage} onValueChange={v => setStage(v as DealStage)} options={opts(STAGES)} />
        </div>
      </div>
      <div className="space-y-1.5">
        <Label>Notes</Label>
        <Textarea value={notes} onChange={e => setNotes(e.target.value)} placeholder="Any notes or context about this deal..." rows={3} />
      </div>
      <div className="space-y-1.5">
        <Label>Contact</Label>
        <Select value={contactId} onValueChange={setContactId} placeholder="No contact"
          options={[{ value: '', label: 'No contact' },
            ...contacts.map(c => ({ value: c.id, label: c.full_name, hint: c.companies?.name }))]} />
      </div>
      <div className="flex items-center gap-2">
        <Button type="submit" disabled={saving}>
          {saving && <Loader2 className="h-4 w-4 animate-spin" />}
          Add Deal
        </Button>
        <Button type="button" variant="ghost" onClick={onClose}>Cancel</Button>
      </div>
    </form>
  )
}

function DealCard({
  deal,
  onStageChange,
  onDelete,
}: {
  deal: DealWithRelations
  onStageChange: (id: string, stage: DealStage) => void
  onDelete: (id: string) => void
}) {
  const currentIndex = STAGES.indexOf(deal.stage)

  return (
    <div className={cn('bg-zinc-900 border-l-2 border border-zinc-800 rounded-lg p-3 select-none', STAGE_COLORS[deal.stage])}>
      <div className="flex items-start justify-between gap-1">
        <Link href={`/dashboard/deals?id=${deal.id}`} className="font-medium text-zinc-100 text-sm leading-snug flex-1 hover:text-indigo-300">{deal.title}</Link>
        <button
          onClick={() => onDelete(deal.id)}
          className="p-1 rounded text-zinc-600 hover:text-red-400 hover:bg-zinc-800 transition-colors shrink-0 -mt-0.5 -mr-0.5"
        >
          <Trash2 className="w-3.5 h-3.5" />
        </button>
      </div>

      <div className="flex items-center gap-1 mt-1.5">
        <DollarSign className="w-3.5 h-3.5 text-emerald-400" />
        <span className="text-sm font-semibold text-emerald-400">
          {formatMoney(Number(deal.value), deal.currency ?? 'USD')}
        </span>
        {deal.owner && (
          <span className="ml-auto text-[10px] uppercase tracking-wide text-zinc-500 bg-zinc-800 rounded px-1.5 py-0.5">
            {deal.owner}
          </span>
        )}
      </div>

      {deal.contacts && (
        <p className="text-xs text-zinc-500 mt-1 truncate">
          {deal.contacts.full_name}
          {deal.contacts.companies ? ` · ${deal.contacts.companies.name}` : ''}
        </p>
      )}
      {deal.next_action && (
        <p className="text-xs text-indigo-300 mt-1.5 line-clamp-2">
          Next: {deal.next_action}
          {deal.next_review_at ? ` · ${new Date(deal.next_review_at).toLocaleDateString()}` : ''}
        </p>
      )}
      {deal.notes && (
        <p className="flex items-start gap-1 text-xs text-zinc-500 mt-1.5 line-clamp-2 leading-relaxed">
          <FileText className="w-3 h-3 shrink-0 mt-0.5" />
          {deal.notes}
        </p>
      )}

      <div className="flex items-center gap-1 mt-2">
        {currentIndex > 0 && (
          <button
            onClick={() => onStageChange(deal.id, STAGES[currentIndex - 1])}
            className="text-xs text-zinc-500 hover:text-zinc-300 px-1.5 py-0.5 rounded hover:bg-zinc-800 transition-colors flex items-center gap-0.5"
          >
            <ChevronRight className="w-3 h-3 rotate-180" />
            {STAGES[currentIndex - 1]}
          </button>
        )}
        <span className="flex-1" />
        {currentIndex < STAGES.length - 1 && (
          <button
            onClick={() => onStageChange(deal.id, STAGES[currentIndex + 1])}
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

const OWNERS = ['admin', 'nadia', 'raka', 'maya', 'adrian', 'clara']

const countryOf = (d: PipelineDeal) => d.companies?.country ?? d.contacts?.companies?.country ?? null
const isOverdue = (d: PipelineDeal, now: number) => !!d.next_review_at && Date.parse(d.next_review_at) < now && !['Won', 'Lost'].includes(d.stage)

function PipelineView() {
  const params = useSearchParams()
  const [deals, setDeals] = useState<PipelineDeal[]>([])
  const [loading, setLoading] = useState(true)
  const [now] = useState(() => Date.now())
  const [createOpen, setCreateOpen] = useState(false)
  const [view, setView] = useState<'board' | 'list'>(params.get('view') === 'list' ? 'list' : 'board')
  const [filters, setFilters] = useState({
    owner: params.get('owner') ?? '',
    stage: params.get('stage') ?? '',
    source: params.get('source') ?? '',
    country: params.get('country') ?? '',
    nextAction: params.get('next_action') ?? '',     // '' | 'set' | 'missing'
    overdue: params.get('overdue') === '1',
    forecast: params.get('forecast') ?? 'active',      // 'active' | 'all' | monitor | disqualified | do_not_contact
  })
  const setFilter = (k: keyof typeof filters, v: string | boolean) => setFilters(f => ({ ...f, [k]: v }))

  const fetchDeals = useCallback(async () => {
    const { data, error } = await supabase.schema('crm')
      .from('deals')
      // deals↔contacts has two paths (deals.contact_id and deal_participants): name the FK.
      .select('*, contacts!deals_contact_id_fkey(*, companies(*)), companies(name, country)')
      .order('created_at', { ascending: false })
    if (error) toast.error(error.message)
    else setDeals((data as PipelineDeal[]) ?? [])
    setLoading(false)
  }, [])

  useEffect(() => { fetchDeals() }, [fetchDeals])

  const handleStageChange = async (id: string, stage: DealStage) => {
    const patch: Record<string, unknown> = { stage }
    if (stage === 'Lost') {
      const reason = prompt('Why was this deal lost? (required)')?.trim()
      if (!reason) return
      patch.closed_reason = reason
    }
    const { error } = await supabase.schema('crm').from('deals').update(patch).eq('id', id)
    if (error) toast.error(error.message)
    fetchDeals() // refresh version / stage_changed_at set by the database
  }

  const handleDelete = async (id: string) => {
    if (!confirm('Delete this deal?')) return
    setDeals(prev => prev.filter(d => d.id !== id))
    const { error } = await supabase.schema('crm').from('deals').delete().eq('id', id)
    if (error) { toast.error(error.message); fetchDeals() }
    else toast.success('Deal deleted')
  }

  const sources = useMemo(() => [...new Set(deals.map(d => d.source).filter(Boolean))] as string[], [deals])
  const countries = useMemo(() => [...new Set(deals.map(countryOf).filter(Boolean))] as string[], [deals])

  const visible = deals.filter(d =>
    (filters.forecast === 'all' || d.forecast_status === filters.forecast) &&
    (!filters.owner || d.owner === filters.owner) &&
    (!filters.stage || d.stage === filters.stage) &&
    (!filters.source || d.source === filters.source) &&
    (!filters.country || countryOf(d) === filters.country) &&
    (!filters.nextAction || (filters.nextAction === 'set' ? !!d.next_action : !d.next_action && !['Won', 'Lost'].includes(d.stage))) &&
    (!filters.overdue || isOverdue(d, now)))

  const stageDeals = (stage: DealStage) => visible.filter(d => d.stage === stage)
  const stageTotals = (stage: DealStage) => totalsByCurrency(stageDeals(stage))

  return (
    <div className="p-6">
      <div className="flex items-center justify-between mb-4">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Pipeline</h1>
          <p className="text-zinc-400 text-sm mt-1">
            {visible.length} of {deals.length} deals
            {filters.forecast === 'active' && ' · monitor, disqualified and do-not-contact deals are hidden from the forecast'}
          </p>
        </div>
        <div className="flex items-center gap-2">
          <div className="flex rounded-lg border border-zinc-700 overflow-hidden">
            <button onClick={() => setView('board')} className={cn('px-2.5 py-1.5', view === 'board' ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-500')} title="Board"><LayoutGrid className="w-4 h-4" /></button>
            <button onClick={() => setView('list')} className={cn('px-2.5 py-1.5', view === 'list' ? 'bg-zinc-800 text-zinc-100' : 'text-zinc-500')} title="List"><List className="w-4 h-4" /></button>
          </div>
          <Dialog open={createOpen} onOpenChange={setCreateOpen}>
            <DialogTrigger asChild>
              <Button><Plus className="h-4 w-4" /> Add Deal</Button>
            </DialogTrigger>
            <DialogContent>
              <DialogHeader><DialogTitle>New Deal</DialogTitle></DialogHeader>
              <AddDealForm onSave={() => { setCreateOpen(false); fetchDeals() }} onClose={() => setCreateOpen(false)} />
            </DialogContent>
          </Dialog>
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-2 mb-5">
        <Select size="sm" className="w-36" aria-label="Owner" value={filters.owner} onValueChange={v => setFilter('owner', v)}
          options={[{ value: '', label: 'All owners' }, ...opts(OWNERS)]} />
        {view === 'list' && (
          <Select size="sm" className="w-40" aria-label="Stage" value={filters.stage} onValueChange={v => setFilter('stage', v)}
            options={[{ value: '', label: 'All stages' }, ...opts(STAGES)]} />
        )}
        <Select size="sm" className="w-36" aria-label="Source" value={filters.source} onValueChange={v => setFilter('source', v)}
          options={[{ value: '', label: 'All sources' }, ...opts(sources)]} />
        <Select size="sm" className="w-36" aria-label="Country" value={filters.country} onValueChange={v => setFilter('country', v)}
          options={[{ value: '', label: 'All countries' }, ...opts(countries)]} />
        <Select size="sm" className="w-40" aria-label="Next action" value={filters.nextAction} onValueChange={v => setFilter('nextAction', v)}
          options={[{ value: '', label: 'Any next action' }, { value: 'set', label: 'Has next action' }, { value: 'missing', label: 'No next action' }]} />
        <Select size="sm" className="w-40" aria-label="Forecast" value={filters.forecast} onValueChange={v => setFilter('forecast', v)}
          options={[{ value: 'active', label: 'Active forecast' }, { value: 'all', label: 'All deals' }, { value: 'monitor', label: 'Monitor' },
            { value: 'disqualified', label: 'Disqualified' }, { value: 'do_not_contact', label: 'Do not contact' }]} />
        <label className="flex items-center gap-1.5 text-xs text-zinc-400 ml-1">
          <input type="checkbox" checked={filters.overdue} onChange={e => setFilter('overdue', e.target.checked)} /> Overdue review
        </label>
      </div>

      {loading ? (
        <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
      ) : view === 'list' ? (
        <div className="border border-zinc-800 rounded-xl overflow-x-auto">
          <table className="w-full text-sm">
            <thead className="bg-zinc-900 text-xs text-zinc-400">
              <tr>
                {['Deal', 'Stage', 'Owner', 'Company', 'Country', 'Source', 'Est. value', 'Next action', 'Review', 'Days in stage'].map(h => (
                  <th key={h} className="text-left font-medium px-3 py-2 whitespace-nowrap">{h}</th>
                ))}
              </tr>
            </thead>
            <tbody className="divide-y divide-zinc-800">
              {visible.map(d => (
                <tr key={d.id} className="hover:bg-zinc-900/60">
                  <td className="px-3 py-2"><Link href={`/dashboard/deals?id=${d.id}`} className="text-zinc-100 hover:text-indigo-300">{d.title}</Link></td>
                  <td className={cn('px-3 py-2 whitespace-nowrap', STAGE_HEADER_COLORS[d.stage])}>{d.stage}</td>
                  <td className="px-3 py-2 text-zinc-400">{d.owner ?? '—'}</td>
                  <td className="px-3 py-2 text-zinc-400">{d.companies?.name ?? d.contacts?.companies?.name ?? '—'}</td>
                  <td className="px-3 py-2 text-zinc-400">{countryOf(d) ?? '—'}</td>
                  <td className="px-3 py-2 text-zinc-400">{d.source ?? '—'}</td>
                  <td className="px-3 py-2 text-emerald-400 whitespace-nowrap">{formatMoney(Number(d.value), d.currency ?? 'USD')}</td>
                  <td className="px-3 py-2 text-zinc-300">{d.next_action ?? (d.waiting_reason ? `Waiting: ${d.waiting_reason}` : <span className="text-amber-400">none</span>)}</td>
                  <td className={cn('px-3 py-2 whitespace-nowrap', isOverdue(d, now) ? 'text-red-400' : 'text-zinc-400')}>
                    {d.next_review_at ? new Date(d.next_review_at).toLocaleDateString() : '—'}
                  </td>
                  <td className="px-3 py-2 text-zinc-400">{Math.floor((now - Date.parse(d.stage_changed_at)) / 86400_000)}</td>
                </tr>
              ))}
              {visible.length === 0 && (
                <tr><td colSpan={10} className="px-3 py-6 text-center text-xs text-zinc-600">No deals match these filters</td></tr>
              )}
            </tbody>
          </table>
        </div>
      ) : (
        <div className="flex gap-4 overflow-x-auto pb-4" style={{ minHeight: 'calc(100vh - 220px)' }}>
          {STAGES.map(stage => (
            <div key={stage} className="flex-shrink-0 w-64 flex flex-col">
              {/* Column header */}
              <div className="flex items-center justify-between mb-3">
                <div>
                  <span className={cn('text-sm font-semibold', STAGE_HEADER_COLORS[stage])}>{stage}</span>
                  <span className="ml-2 text-xs text-zinc-600 bg-zinc-800 rounded-full px-1.5 py-0.5">
                    {stageDeals(stage).length}
                  </span>
                </div>
                <span className="text-xs text-emerald-500 font-medium text-right">
                  {stageTotals(stage).map(([cur, sum]) => (
                    <span key={cur} className="block">{formatMoney(sum, cur)}</span>
                  ))}
                </span>
              </div>

              {/* Cards */}
              <div className="flex flex-col gap-2 flex-1">
                {stageDeals(stage).map(deal => (
                  <DealCard key={deal.id} deal={deal} onStageChange={handleStageChange} onDelete={handleDelete} />
                ))}
                {stageDeals(stage).length === 0 && (
                  <div className="border-2 border-dashed border-zinc-800 rounded-lg p-4 text-center text-xs text-zinc-600">
                    No deals
                  </div>
                )}
              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  )
}

export default function PipelinePage() {
  return (
    <Suspense fallback={<div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>}>
      <PipelineView />
    </Suspense>
  )
}
