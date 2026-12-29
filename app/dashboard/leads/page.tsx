'use client'

import { Suspense, useCallback, useState } from 'react'
import Link from 'next/link'
import { useSearchParams } from 'next/navigation'
import { crmDb as db, useLoad, type Row } from '@/lib/crm-db'
import { BUYER_TYPES, SERVICES, countryName, labelOf } from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { BriefEditor, BriefSummary, ClassificationFields, classificationOf, classificationValues } from '@/components/crm/classification'
import { costSpec, timeSpec } from '@/components/crm/deal-money'
import { Handovers } from '@/components/crm/handovers'
import { FormDialog, Spinner, type FormSpec } from '@/components/crm/ui'
import { callV1 } from '@/lib/v1-client'
import { deleteBlocker, erasedWith, leadFacts } from '@/lib/lead-delete'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Select, type SelectOption } from '@/components/ui/select'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { toast } from 'sonner'
import { cn } from '@/lib/utils'
import { Loader2, Plus, ExternalLink, Search, Trash2 } from 'lucide-react'

const FIELD = 'h-9 rounded-lg border border-zinc-700 bg-zinc-900 px-2 text-xs text-zinc-200 focus:outline-none focus:ring-2 focus:ring-indigo-500'
const SOURCE_TYPES = ['manual', 'event', 'forwarded_brief', 'import', 'inbound', 'marketplace', 'procurement', 'community', 'referral', 'discovery', 'other']
const EVIDENCE = ['vendor_request', 'buyer_brief', 'tender_notice', 'conversation', 'event_note', 'job_post', 'news', 'directory', 'other']
const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1).replace(/_/g, ' ')
const labelled = (values: string[]): SelectOption[] => values.map(v => ({ value: v, label: cap(v) }))
const STATUS_TONE: Record<string, string> = {
  new: 'text-zinc-300', qualifying: 'text-sky-400', qualified: 'text-emerald-400', monitor: 'text-amber-400',
  skipped: 'text-zinc-500', converted: 'text-indigo-400',
}

function AddLead({ onDone }: { onDone: () => void }) {
  const [f, setF] = useState({
    title: '', source_type: 'event', source_name: '', source_url: '', source_external_id: '', source_excerpt: '',
    project: '', geography: '', buyer_role: '', deadline_at: '', evidence_kind: 'event_note', evidence_strength: 'medium',
  })
  const [c, setC] = useState(() => classificationOf())
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(p => ({ ...p, [k]: v }))
  const save = async () => {
    if (!f.title.trim() || !f.source_name.trim()) { toast.error('Title and source are required'); return }
    setBusy(true)
    try {
      const res = await callV1<{ created: boolean }>('/leads', {
        title: f.title.trim(), source_type: f.source_type, source_name: f.source_name.trim().toLowerCase(),
        source_url: f.source_url || undefined, source_external_id: f.source_external_id || undefined,
        source_excerpt: f.source_excerpt || undefined, project: f.project || undefined, geography: f.geography || undefined,
        buyer_role: f.buyer_role || undefined, deadline_at: f.deadline_at ? new Date(f.deadline_at).toISOString() : undefined,
        evidence: f.source_excerpt || f.source_url
          ? [{ kind: f.evidence_kind, strength: f.evidence_strength, url: f.source_url || undefined, excerpt: f.source_excerpt || undefined }]
          : [],
        // Unknown fields are left out, so the source can still set how we found the lead.
        ...Object.fromEntries(Object.entries(classificationValues(c)).filter(([, v]) => v !== null)),
      })
      toast.success(res.created ? 'Lead captured' : 'Already captured — evidence added to the existing lead')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-xl p-4 space-y-2">
      <Input value={f.title} onChange={e => set('title', e.target.value)} placeholder="What is the opportunity? e.g. Tax form extension for Acme" />
      <div className="flex flex-wrap gap-2">
        <Select size="sm" className="w-40" aria-label="Source type" value={f.source_type} onValueChange={v => set('source_type', v)} options={labelled(SOURCE_TYPES)} />
        <input className={FIELD} value={f.source_name} onChange={e => set('source_name', e.target.value)} placeholder="Source (luma, upwork, gebiz…)" />
        <input className={cn(FIELD, 'flex-1 min-w-48')} value={f.source_url} onChange={e => set('source_url', e.target.value)} placeholder="Original URL" />
        <input className={FIELD} value={f.source_external_id} onChange={e => set('source_external_id', e.target.value)} placeholder="Listing / notice id" />
      </div>
      <Textarea value={f.source_excerpt} onChange={e => set('source_excerpt', e.target.value)} placeholder="Excerpt or note: the buyer's own words" rows={3} />
      <div className="flex flex-wrap gap-2">
        <Select size="sm" className="w-40" aria-label="Evidence type" value={f.evidence_kind} onValueChange={v => set('evidence_kind', v)} options={labelled(EVIDENCE)} />
        <Select size="sm" className="w-32" aria-label="Evidence strength" value={f.evidence_strength} onValueChange={v => set('evidence_strength', v)}
          options={[{ value: 'strong', label: 'Strong' }, { value: 'medium', label: 'Medium' }, { value: 'weak', label: 'Weak' }]} />
        <input className={FIELD} value={f.project} onChange={e => set('project', e.target.value)} placeholder="Project" />
        <input className={FIELD} value={f.geography} onChange={e => set('geography', e.target.value)} placeholder="Geography" />
        <input className={FIELD} value={f.buyer_role} onChange={e => set('buyer_role', e.target.value)} placeholder="Buyer role" />
        <input type="datetime-local" className={FIELD} value={f.deadline_at} onChange={e => set('deadline_at', e.target.value)} title="Deadline" />
      </div>
      <details>
        <summary className="text-xs text-indigo-400 cursor-pointer py-1">Classification and commercial evidence (optional)</summary>
        <div className="space-y-4 pt-2">
          <ClassificationFields value={c} onChange={setC} />
          <BriefEditor value={c} onChange={setC} />
        </div>
      </details>
      <Button size="sm" onClick={save} disabled={busy}>{busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Capture lead</Button>
    </div>
  )
}

const fmtDate = (iso?: string | null) => iso ? new Date(iso).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' }) : '—'
const STRENGTH_TONE: Record<string, string> = { strong: 'text-emerald-400', medium: 'text-amber-400', weak: 'text-zinc-500' }

function StatusBadge({ status }: { status: string }) {
  return <span className={cn('text-xs font-medium', STATUS_TONE[status])}>{cap(status)}</span>
}

function Field({ label, value }: { label: string; value?: React.ReactNode }) {
  return (
    <div>
      <p className="text-[11px] uppercase tracking-wide text-zinc-500">{label}</p>
      <p className="text-sm text-zinc-200 break-words">{value || <span className="text-zinc-600">—</span>}</p>
    </div>
  )
}

/** Classification and prompts, filled in as the lead is qualified. */
function LeadBrief({ lead, onDone }: { lead: Row; onDone: () => void }) {
  const [editing, setEditing] = useState(false)
  const [c, setC] = useState(() => classificationOf(lead))
  const [busy, setBusy] = useState(false)
  const save = async () => {
    setBusy(true)
    const values = classificationValues(c)
    // The API merges the brief key by key: null clears an answer that was emptied here.
    const cleared = Object.fromEntries(Object.keys(lead.commercial_brief ?? {}).map(k => [k, null]))
    try {
      await callV1(`/leads/${lead.id}`, { expected_version: lead.version, ...values, commercial_brief: { ...cleared, ...values.commercial_brief } }, 'PATCH')
      toast.success('Saved'); onDone()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  return (
    <section>
      <div className="flex items-center justify-between mb-2">
        <h3 className="text-sm font-semibold text-zinc-200">Commercial brief</h3>
        {lead.status !== 'converted' && !editing && <button className="text-xs text-indigo-400 hover:underline" onClick={() => setEditing(true)}>Edit</button>}
      </div>
      {editing ? (
        <div className="space-y-4">
          <ClassificationFields value={c} onChange={setC} />
          <BriefEditor value={c} onChange={setC} />
          <div className="flex gap-2">
            <Button size="sm" onClick={save} disabled={busy}>{busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Save brief</Button>
            <Button size="sm" variant="ghost" onClick={() => { setC(classificationOf(lead)); setEditing(false) }}>Cancel</Button>
          </div>
        </div>
      ) : (
        <div className="space-y-2">
          <p className="text-xs text-zinc-400">
            {labelOf(BUYER_TYPES, lead.buyer_type, 'Unknown buyer type')} · {countryName(lead.market_country)} · {labelOf(SERVICES, lead.service, 'Unknown service')}
          </p>
          <BriefSummary row={lead} />
        </div>
      )}
    </section>
  )
}

/** Admins can record hours and spending on a lead before it becomes a deal. */
function LeadEffort({ lead }: { lead: Row }) {
  const [form, setForm] = useState<FormSpec | null>(null)
  const openTime = async () => {
    const { data, error } = await db().from('founders').select('id, name').eq('active', true).order('name')
    if (error) { toast.error(error.message); return }
    setForm(timeSpec({ lead_id: lead.id }, data, 'sales'))
  }
  return (
    <div className="flex gap-2">
      <Button size="sm" variant="ghost" onClick={openTime}>Log sales hours</Button>
      <Button size="sm" variant="ghost" onClick={() => setForm(costSpec({ lead_id: lead.id }, '', 'acquisition'))}>Add cost</Button>
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={() => {}} />
    </div>
  )
}

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`

/** Delete a lead for good, for admins. Shows what goes with it, or why it has to stay. */
function DeleteLead({ lead, onDeleted }: { lead: Row; onDeleted: () => void }) {
  const [asking, setAsking] = useState(false)
  return (
    <section className="border-t border-zinc-800 pt-4">
      <Button size="sm" variant="ghost" className="text-red-400 hover:text-red-300" onClick={() => setAsking(true)}>
        <Trash2 className="w-3.5 h-3.5" /> Delete lead
      </Button>
      <Dialog open={asking} onOpenChange={setAsking}>
        <DialogContent className="max-w-md">
          <DialogHeader><DialogTitle className="pr-6">Delete “{lead.title}”?</DialogTitle></DialogHeader>
          <ConfirmDelete lead={lead} onCancel={() => setAsking(false)} onDeleted={onDeleted} />
        </DialogContent>
      </Dialog>
    </section>
  )
}

function ConfirmDelete({ lead, onCancel, onDeleted }: { lead: Row; onCancel: () => void; onDeleted: () => void }) {
  const [busy, setBusy] = useState(false)
  const { data, error } = useLoad(useCallback(async () => {
    const facts = await leadFacts(db(), lead.id)
    if (!facts) throw new Error('it no longer exists')
    return { blocker: deleteBlocker(facts, Date.now()), erased: erasedWith(facts) }
  }, [lead.id]))
  const remove = async () => {
    setBusy(true)
    try {
      await callV1(`/leads/${lead.id}`, { expected_version: lead.version }, 'DELETE')
      toast.success('Lead deleted'); onDeleted()
    } catch (e) { toast.error((e as Error).message); setBusy(false) }
  }
  if (error) return <p className="text-sm text-red-400">The lead could not be checked: {error}</p>
  if (!data) return <Spinner />
  const { blocker, erased } = data
  return (
    <div className="space-y-4 text-sm text-zinc-300">
      {blocker ? <p className="text-amber-400">{blocker}</p> : (
        <>
          <div>
            <p>This also erases:</p>
            <ul className="list-disc pl-5 mt-1 text-zinc-400">
              <li>{plural(erased.evidence, 'piece', 'pieces')} of evidence</li>
              <li>{plural(erased.activities, 'message or activity', 'messages and activities')}</li>
              <li>{plural(erased.follow_ups, 'follow-up')}</li>
              <li>{plural(erased.drafts, 'draft')} with {erased.drafts === 1 ? 'its' : 'their'} approvals{erased.sent > 0 && `, ${erased.sent} of them sent`}</li>
            </ul>
          </div>
          <p className="text-xs text-zinc-400">
            The company, the contact and any opt-out stay{(lead.website_enquiries ?? []).length > 0 && ', and so does the website enquiry'}.
            If an agent finds the same listing again, it comes back as a new lead. To prevent that, use Decision → Skip.
          </p>
          <p className="font-medium text-zinc-200">This cannot be undone.</p>
        </>
      )}
      <div className="flex justify-end gap-2">
        <Button variant="ghost" onClick={onCancel}>{blocker ? 'Close' : 'Cancel'}</Button>
        {!blocker && (
          <Button variant="destructive" onClick={remove} disabled={busy}>
            {busy && <Loader2 className="w-4 h-4 animate-spin" />} Delete lead
          </Button>
        )}
      </div>
    </div>
  )
}

/** Lead details: source, qualification, evidence, decision and conversion. */
function LeadDetails({ lead, onDone, onDeleted }: { lead: Row; onDone: () => void; onDeleted: () => void }) {
  const [decision, setDecision] = useState('')
  const [reason, setReason] = useState('')
  const [next, setNext] = useState({ action: '', at: '' })
  const [busy, setBusy] = useState(false)
  const isAdmin = useIsAdmin()
  const qualify = async () => {
    if (!decision || !reason.trim()) { toast.error('Pick a decision and give a reason'); return }
    setBusy(true)
    try {
      await callV1(`/leads/${lead.id}`, { expected_version: lead.version, decision, decision_reason: reason.trim() }, 'PATCH')
      toast.success('Decision recorded'); onDone()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  const convert = async () => {
    setBusy(true)
    try {
      await callV1(`/leads/${lead.id}/convert`, {
        expected_version: lead.version, next_action: next.action.trim() || undefined,
        next_review_at: next.at ? new Date(next.at).toISOString() : undefined,
      })
      toast.success('Deal created'); onDone()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center gap-3 text-xs text-zinc-400">
        <StatusBadge status={lead.status} />
        <span>Owner {lead.owner ?? '—'}</span>
        <span>Captured {fmtDate(lead.captured_at)}</span>
        {lead.deal_id && <Link href={`/dashboard/deals?id=${lead.deal_id}`} className="text-indigo-400 hover:underline">Open deal →</Link>}
      </div>

      <section className="grid grid-cols-2 gap-3">
        <Field label="Source" value={`${lead.source_name} · ${cap(lead.source_type)}`} />
        <Field label="Published" value={fmtDate(lead.source_published_at)} />
        <Field label="Listing / notice id" value={lead.source_external_id} />
        <Field label="Supplied by" value={lead.source_owner} />
        <div className="col-span-2">
          <Field label="Original link" value={lead.source_url && (
            <a href={lead.source_url} target="_blank" rel="noreferrer" className="inline-flex items-center gap-1 text-indigo-400 hover:underline break-all">
              {lead.source_url} <ExternalLink className="w-3 h-3 shrink-0" />
            </a>
          )} />
        </div>
        {lead.source_excerpt && (
          <div className="col-span-2 rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-sm text-zinc-300 whitespace-pre-wrap">{lead.source_excerpt}</div>
        )}
      </section>

      {(lead.website_enquiries ?? []).map((e: Row) => (
        <section key={e.id}>
          <h3 className="text-sm font-semibold text-zinc-200 mb-2">Website enquiry</h3>
          <div className="grid grid-cols-2 gap-3">
            <Field label="Asked about" value={e.intent === 'partner' ? 'Engineering partnership' : 'A project'} />
            <Field label="Service" value={e.service && labelOf(SERVICES, e.service)} />
            <Field label="Organization, as typed" value={e.organization} />
            <Field label="Budget, as typed" value={e.budget_text && `${e.currency} ${e.budget_text}`} />
            <Field label="Timeline" value={e.timeline} />
            <Field label="Page and language" value={`${e.origin_path ?? '—'} · ${e.locale === 'id' ? 'Indonesian' : 'English'}`} />
          </div>
          {e.operator_check === 'suppressed' && <p className="mt-2 text-xs text-amber-400">This person opted out earlier. No outreach was started.</p>}
        </section>
      ))}

      <section>
        <h3 className="text-sm font-semibold text-zinc-200 mb-2">Qualification</h3>
        <div className="grid grid-cols-2 gap-3">
          <Field label="Company" value={lead.companies?.name} />
          <Field label="Project" value={lead.project} />
          <Field label="Geography" value={lead.geography} />
          <Field label="Buyer role" value={lead.buyer_role} />
          <Field label="Vendor intent" value={cap(lead.vendor_intent)} />
          <Field label="Deadline" value={fmtDate(lead.deadline_at)} />
          <Field label="Technical fit" value={lead.technical_fit} />
          <Field label="Procurement route" value={lead.procurement_route} />
          <Field label="Eligibility" value={lead.eligibility} />
          <Field label="Unknowns" value={lead.unknowns?.length ? lead.unknowns.join(', ') : null} />
        </div>
      </section>

      <LeadBrief lead={lead} onDone={onDone} />

      <Handovers path={`/leads/${lead.id}`} version={lead.version} />

      <section>
        <h3 className="text-sm font-semibold text-zinc-200 mb-2">Evidence ({lead.lead_evidence?.length ?? 0})</h3>
        {(lead.lead_evidence ?? []).length === 0 && <p className="text-xs text-zinc-600">No evidence recorded.</p>}
        <div className="space-y-2">
          {(lead.lead_evidence ?? []).map((e: Row) => (
            <div key={e.id} className="rounded-lg border border-zinc-800 p-2.5 text-xs">
              <div className="flex gap-2 mb-1">
                <span className="text-zinc-300 font-medium">{cap(e.kind)}</span>
                <span className={STRENGTH_TONE[e.strength]}>{e.strength}</span>
                <span className="ml-auto text-zinc-500">{fmtDate(e.published_at ?? e.captured_at)}</span>
              </div>
              {e.excerpt && <p className="text-zinc-400 whitespace-pre-wrap">{e.excerpt}</p>}
              {e.url && <a href={e.url} target="_blank" rel="noreferrer" className="text-indigo-400 hover:underline break-all">{e.url}</a>}
            </div>
          ))}
        </div>
      </section>

      <section className="space-y-2">
        <h3 className="text-sm font-semibold text-zinc-200">Decision</h3>
        {lead.decision
          ? <p className="text-sm text-zinc-300">{cap(lead.decision)} — <span className="text-zinc-400">{lead.decision_reason}</span></p>
          : <p className="text-xs text-zinc-600">Not decided yet.</p>}
        {lead.status !== 'converted' && (
          <div className="flex flex-wrap gap-2 pt-1">
            <Select size="sm" className="w-36" aria-label="Decision" value={decision} onValueChange={setDecision} placeholder="Decide…"
              options={labelled(['pursue', 'research', 'monitor', 'skip'])} />
            <input className={cn(FIELD, 'flex-1 min-w-48')} value={reason} onChange={e => setReason(e.target.value)} placeholder="Reason (required)" />
            <Button size="sm" variant="outline" onClick={qualify} disabled={busy}>Save decision</Button>
          </div>
        )}
        {lead.status === 'qualified' && (
          <div className="flex flex-wrap gap-2">
            <input className={cn(FIELD, 'flex-1 min-w-48')} aria-label="Next action" value={next.action} onChange={e => setNext(n => ({ ...n, action: e.target.value }))} placeholder="Next action on the deal" />
            <input type="datetime-local" className={FIELD} aria-label="Review on" title="Review on" value={next.at} onChange={e => setNext(n => ({ ...n, at: e.target.value }))} />
            <Button size="sm" onClick={convert} disabled={busy}>
              {busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Convert to deal
            </Button>
          </div>
        )}
        {isAdmin && <LeadEffort lead={lead} />}
      </section>

      {isAdmin && <DeleteLead lead={lead} onDeleted={onDeleted} />}
    </div>
  )
}

function LeadsView() {
  const params = useSearchParams()
  const [adding, setAdding] = useState(false)
  const [status, setStatus] = useState('')
  const [query, setQuery] = useState('')
  const linked = params.get('id')
  const [openId, setOpenId] = useState<string | null>(linked)

  const { data, error, reload: load } = useLoad(useCallback(async () => {
    const select = '*, companies(name), lead_evidence(*), website_enquiries(*)'
    let q = db().from('leads').select(select).order('captured_at', { ascending: false }).limit(300)
    if (status) q = q.eq('status', status)
    // A linked lead may be older than the newest 300 or have another status.
    const [list, one] = await Promise.all([q, linked ? db().from('leads').select(select).eq('id', linked) : { data: [], error: null }])
    if (list.error ?? one.error) throw new Error((list.error ?? one.error).message)
    return { list: list.data as Row[], linked: (one.data?.[0] ?? null) as Row | null }
  }, [status, linked]))
  const leads = data?.list ?? []
  const loading = !data && !error

  const needle = query.trim().toLowerCase()
  const visible = needle
    ? leads.filter(l => [l.title, l.companies?.name, l.source_name, l.owner, l.project, l.geography]
        .some(v => v?.toLowerCase().includes(needle)))
    : leads
  const open = leads.find(l => l.id === openId) ?? (data?.linked?.id === openId ? data?.linked : null) ?? null

  return (
    <div className="p-6 max-w-6xl mx-auto space-y-4">
      <div className="flex flex-wrap items-end justify-between gap-3">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Leads</h1>
          <p className="text-zinc-400 text-sm mt-1">
            {visible.length} lead{visible.length === 1 ? '' : 's'} · re-capturing the same listing adds evidence instead of a new lead.
          </p>
        </div>
        <div className="flex flex-wrap gap-2">
          <div className="relative">
            <Search className="w-3.5 h-3.5 absolute left-2.5 top-1/2 -translate-y-1/2 text-zinc-500" />
            <input className={cn(FIELD, 'pl-8 w-56')} value={query} onChange={e => setQuery(e.target.value)} placeholder="Search title, company, source…" />
          </div>
          <Select size="sm" className="w-36" aria-label="Status" value={status} onValueChange={setStatus}
            options={[{ value: '', label: 'All statuses' }, ...labelled(Object.keys(STATUS_TONE))]} />
          <Button onClick={() => setAdding(a => !a)}><Plus className="w-4 h-4" /> Add lead</Button>
        </div>
      </div>

      {adding && <AddLead onDone={() => { setAdding(false); load() }} />}

      {error && <p className="text-sm text-red-400">Leads could not be loaded: {error}</p>}
      {loading ? <Spinner /> : (
        <div className="border border-zinc-800 rounded-xl overflow-x-auto">
          <table className="w-full text-sm">
            <thead className="bg-zinc-900 text-xs text-zinc-400">
              <tr>
                {['Lead', 'Company', 'Source', 'Owner', 'Intent', 'Evidence', 'Status', 'Deadline', 'Captured'].map(h => (
                  <th key={h} className="text-left font-medium px-3 py-2.5 whitespace-nowrap">{h}</th>
                ))}
              </tr>
            </thead>
            <tbody className="divide-y divide-zinc-800">
              {visible.map(l => (
                <tr key={l.id} onClick={() => setOpenId(l.id)} tabIndex={0}
                  onKeyDown={e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); setOpenId(l.id) } }}
                  className="cursor-pointer hover:bg-zinc-900/70 focus:outline-none focus:bg-zinc-900/70">
                  <td className="px-3 py-2.5 text-zinc-100 max-w-72 truncate" title={l.title}>{l.title}</td>
                  <td className="px-3 py-2.5 text-zinc-400 whitespace-nowrap">{l.companies?.name ?? '—'}</td>
                  <td className="px-3 py-2.5 text-zinc-400 whitespace-nowrap">{l.source_name}</td>
                  <td className="px-3 py-2.5 text-zinc-400">{l.owner ?? '—'}</td>
                  <td className={cn('px-3 py-2.5 whitespace-nowrap', l.vendor_intent === 'explicit' ? 'text-emerald-400' : 'text-zinc-400')}>{cap(l.vendor_intent)}</td>
                  <td className="px-3 py-2.5 text-zinc-400">{l.lead_evidence?.length ?? 0}</td>
                  <td className="px-3 py-2.5 whitespace-nowrap"><StatusBadge status={l.status} /></td>
                  <td className="px-3 py-2.5 text-zinc-400 whitespace-nowrap">{fmtDate(l.deadline_at)}</td>
                  <td className="px-3 py-2.5 text-zinc-500 whitespace-nowrap">{fmtDate(l.captured_at)}</td>
                </tr>
              ))}
              {visible.length === 0 && (
                <tr><td colSpan={9} className="px-3 py-8 text-center text-xs text-zinc-600">{leads.length ? 'No leads match.' : 'No leads yet.'}</td></tr>
              )}
            </tbody>
          </table>
        </div>
      )}

      <Dialog open={!!open} onOpenChange={o => { if (!o) setOpenId(null) }}>
        <DialogContent className="max-w-2xl max-h-[85vh]">
          {open && (
            <>
              <DialogHeader><DialogTitle className="pr-6">{open.title}</DialogTitle></DialogHeader>
              <LeadDetails key={`${open.id}-${open.version}`} lead={open} onDone={load} onDeleted={() => { setOpenId(null); load() }} />
            </>
          )}
        </DialogContent>
      </Dialog>
    </div>
  )
}

export default function LeadsPage() {
  return <Suspense fallback={<Spinner />}><LeadsView /></Suspense>
}
