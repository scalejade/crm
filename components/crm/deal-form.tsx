'use client'

import { useCallback, useState } from 'react'
import { toast } from 'sonner'
import { ChevronDown, Loader2 } from 'lucide-react'
import { crmDb, useLoad, type Row } from '@/lib/crm-db'
import { useAuth } from '@/lib/auth-context'
import { CURRENCIES, LOSS_CATEGORIES, OWNERS, VALUE_STATUSES } from '@/lib/commercial'
import { cn } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Select, opts } from '@/components/ui/select'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { Labeled } from '@/components/crm/ui'
import { BriefEditor, ClassificationFields, classificationOf, classificationValues, optionsOf } from '@/components/crm/classification'

export const STAGES = ['New', 'Qualified', 'Contacted', 'Discovery', 'Solution review', 'Proposal sent', 'Negotiation', 'Won', 'Lost'] as const
const FORECAST = { active: 'Active', monitor: 'Monitor', disqualified: 'Disqualified', do_not_contact: 'Do not contact' }

/** ISO timestamp ↔ the browser's datetime-local value, in the user's own time zone. */
const toLocal = (iso?: string | null) => {
  if (!iso) return ''
  const d = new Date(iso)
  return new Date(d.getTime() - d.getTimezoneOffset() * 60_000).toISOString().slice(0, 16)
}

export function DealForm({ deal, onSave, onClose }: { deal?: Row; onSave: () => void; onClose: () => void }) {
  const { user } = useAuth()
  const [f, setF] = useState({
    title: deal?.title ?? '', stage: 'New', notes: deal?.notes ?? '', contact_id: deal?.contact_id ?? '', company_id: deal?.company_id ?? '',
    value_status: deal?.value_status ?? 'unknown',
    value: deal && deal.value_status !== 'unknown' && deal.value != null ? String(deal.value) : '',
    currency: deal && deal.value_status !== 'unknown' ? deal.currency ?? '' : '',
    owner: deal?.owner ?? '', next_action: deal?.next_action ?? '', next_review_at: toLocal(deal?.next_review_at),
    waiting_reason: deal?.waiting_reason ?? '', forecast_status: deal?.forecast_status ?? 'active',
  })
  const [c, setC] = useState(() => classificationOf(deal))
  const [more, setMore] = useState(!!deal)
  const [saving, setSaving] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(p => ({ ...p, [k]: v }))

  const { data: lists } = useLoad(useCallback(async () => {
    const [contacts, companies] = await Promise.all([
      crmDb().from('contacts').select('id, full_name, company_id, companies(name)').order('full_name'),
      crmDb().from('companies').select('id, name').order('name'),
    ])
    return { contacts: (contacts.data ?? []) as Row[], companies: (companies.data ?? []) as Row[] }
  }, []))

  const priced = f.value_status !== 'unknown'
  const submit = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!user) return
    if (priced && !(Number(f.value) > 0)) { toast.error('Enter the fee, or choose Unpriced'); return }
    if (priced && !f.currency) { toast.error('Choose the currency of the fee'); return }
    setSaving(true)
    const row = {
      title: f.title.trim(), notes: f.notes.trim() || null, contact_id: f.contact_id || null, company_id: f.company_id || null,
      value_status: f.value_status, value: priced ? Number(f.value) : null, currency: priced ? f.currency : null,
      owner: f.owner || null, next_action: f.next_action.trim() || null,
      next_review_at: f.next_review_at ? new Date(f.next_review_at).toISOString() : null,
      waiting_reason: f.waiting_reason.trim() || null, forecast_status: f.forecast_status,
      ...classificationValues(c),
    }
    const { data, error } = deal
      ? await crmDb().from('deals').update(row).eq('id', deal.id).eq('version', deal.version).select('id')
      : await crmDb().from('deals').insert({ ...row, stage: f.stage, user_id: user.id }).select('id')
    setSaving(false)
    if (error) { toast.error(error.message); return }
    if (!data?.length) { toast.error('Someone else changed this deal. Reload the page, then make your change again.'); return }
    toast.success(deal ? 'Deal saved' : 'Deal created')
    onSave()
  }

  return (
    <form onSubmit={submit} className="space-y-4">
      <Labeled label="Deal title *">
        <Input value={f.title} onChange={e => set('title', e.target.value)} placeholder="e.g. Order API integration for Acme" required />
      </Labeled>
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
        <Labeled label="Our fee">
          <Select aria-label="Our fee" value={f.value_status} onValueChange={v => set('value_status', v)} options={optionsOf(VALUE_STATUSES)} />
        </Labeled>
        {priced && (
          <>
            <Labeled label="Amount *"><Input value={f.value} onChange={e => set('value', e.target.value)} type="number" min="0" step="0.01" inputMode="decimal" /></Labeled>
            <Labeled label="Currency *">
              <Select aria-label="Currency" value={f.currency} onValueChange={v => set('currency', v)} placeholder="Choose…"
                options={opts(f.currency && !CURRENCIES.includes(f.currency) ? [f.currency, ...CURRENCIES] : CURRENCIES)} />
            </Labeled>
          </>
        )}
        {!deal && (
          <Labeled label="Stage"><Select aria-label="Stage" value={f.stage} onValueChange={v => set('stage', v)} options={opts(STAGES.filter(s => s !== 'Lost'))} /></Labeled>
        )}
      </div>
      {deal?.value_review && <p className="text-xs text-amber-300">This deal was saved with a fee of 0. Saving as Unpriced confirms that the fee is not known.</p>}

      <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
        <Labeled label="Company">
          <Select aria-label="Company" value={f.company_id} onValueChange={v => set('company_id', v)}
            options={[{ value: '', label: 'No company' }, ...(lists?.companies ?? []).map(x => ({ value: x.id, label: x.name }))]} />
        </Labeled>
        <Labeled label="Contact">
          <Select aria-label="Contact" value={f.contact_id}
            onValueChange={v => { set('contact_id', v); const x = lists?.contacts.find(y => y.id === v); if (x?.company_id && !f.company_id) set('company_id', x.company_id) }}
            options={[{ value: '', label: 'No contact' }, ...(lists?.contacts ?? []).map(x => ({ value: x.id, label: x.full_name, hint: x.companies?.name }))]} />
        </Labeled>
        <Labeled label="Next action"><Input value={f.next_action} onChange={e => set('next_action', e.target.value)} placeholder="e.g. Ask who owns the budget" /></Labeled>
        <Labeled label="Review on"><Input type="datetime-local" value={f.next_review_at} onChange={e => set('next_review_at', e.target.value)} /></Labeled>
        <Labeled label="Owner"><Select aria-label="Owner" value={f.owner} onValueChange={v => set('owner', v)} options={[{ value: '', label: 'Unassigned' }, ...opts(OWNERS)]} /></Labeled>
        <Labeled label="Forecast" hint="Monitor keeps a delayed buyer without counting it as active">
          <Select aria-label="Forecast" value={f.forecast_status} onValueChange={v => set('forecast_status', v)} options={optionsOf(FORECAST)} />
        </Labeled>
        <Labeled label="Waiting for" className="sm:col-span-2"><Input value={f.waiting_reason} onChange={e => set('waiting_reason', e.target.value)} placeholder="Only if nothing can be done yet" /></Labeled>
      </div>

      <button type="button" aria-expanded={more} onClick={() => setMore(m => !m)} className="flex items-center gap-1 text-xs text-indigo-400 hover:underline">
        <ChevronDown className={cn('w-3.5 h-3.5 transition-transform', !more && '-rotate-90')} /> Classification and commercial evidence
      </button>
      {more && (
        <div className="space-y-4">
          <ClassificationFields value={c} onChange={setC} />
          <BriefEditor value={c} onChange={setC} />
        </div>
      )}
      <Labeled label="Notes"><Textarea value={f.notes} onChange={e => set('notes', e.target.value)} rows={3} /></Labeled>
      <div className="flex items-center gap-2">
        <Button type="submit" disabled={saving}>{saving && <Loader2 className="h-4 w-4 animate-spin" />} {deal ? 'Save deal' : 'Add deal'}</Button>
        <Button type="button" variant="ghost" onClick={onClose}>Cancel</Button>
      </div>
    </form>
  )
}

/** Closing a deal as Lost always records a category and the explanation. */
export function LostDialog({ deal, onClose, onDone }: { deal: Row | null; onClose: () => void; onDone: () => void }) {
  return (
    <Dialog open={!!deal} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-md">
        {deal && (
          <>
            <DialogHeader><DialogTitle className="pr-6">Close “{deal.title}” as lost</DialogTitle></DialogHeader>
            <LostForm key={deal.id} deal={deal} onClose={onClose} onDone={onDone} />
          </>
        )}
      </DialogContent>
    </Dialog>
  )
}

function LostForm({ deal, onClose, onDone }: { deal: Row; onClose: () => void; onDone: () => void }) {
  const [category, setCategory] = useState<string>(deal.loss_category ?? '')
  const [reason, setReason] = useState<string>(deal.closed_reason ?? '')
  const [busy, setBusy] = useState(false)
  const save = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!category || !reason.trim()) { toast.error('Choose a reason and explain what happened'); return }
    setBusy(true)
    const { error } = await crmDb().from('deals').update({ stage: 'Lost', loss_category: category, closed_reason: reason.trim() }).eq('id', deal.id)
    setBusy(false)
    if (error) { toast.error(error.message); return }
    toast.success('Deal closed as lost')
    onDone()
    onClose()
  }
  return (
    <form onSubmit={save} className="space-y-3">
      <p className="text-xs text-zinc-400">If the buyer is only delayed, set the forecast to Monitor with a review date instead.</p>
      <Labeled label="Reason *"><Select aria-label="Reason" value={category} onValueChange={setCategory} options={optionsOf(LOSS_CATEGORIES)} placeholder="Choose…" /></Labeled>
      <Labeled label="What happened? *"><Textarea rows={3} value={reason} onChange={e => setReason(e.target.value)} /></Labeled>
      <div className="flex justify-end gap-2">
        <Button type="button" variant="ghost" onClick={onClose}>Cancel</Button>
        <Button type="submit" disabled={busy}>{busy && <Loader2 className="w-4 h-4 animate-spin" />} Close as lost</Button>
      </div>
    </form>
  )
}
