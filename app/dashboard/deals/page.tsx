'use client'

import { Suspense, useCallback, useEffect, useState } from 'react'
import Link from 'next/link'
import { useSearchParams } from 'next/navigation'
import { crmDb as db, type Row } from '@/lib/crm-db'
import {
  ACQUISITION_CHANNELS, BUYER_TYPES, ENGAGEMENTS, INTERACTION_CHANNELS, LOSS_CATEGORIES, OWNERS, SERVICES, VALUE_STATUSES,
  countryName, dealValue, isPriced, labelOf, missingSteps,
} from '@/lib/commercial'
import { useIsAdmin } from '@/lib/role-context'
import { DealForm, LostDialog, STAGES } from '@/components/crm/deal-form'
import { Handovers } from '@/components/crm/handovers'
import { DealMoney } from '@/components/crm/deal-money'
import { BriefSummary } from '@/components/crm/classification'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { useAuth } from '@/lib/auth-context'
import { callV1 } from '@/lib/v1-client'
import { cn } from '@/lib/utils'
import { toast } from 'sonner'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Select, opts, type SelectOption } from '@/components/ui/select'
import { Loader2, ArrowLeft, MessageSquarePlus, AlarmClockPlus, Pencil } from 'lucide-react'

const TZ = 'Asia/Jakarta'
const when = (iso?: string | null) =>
  iso ? new Date(iso).toLocaleString('en-GB', { timeZone: TZ, dateStyle: 'medium', timeStyle: 'short' }) : '—'

type TimelineEntry = { at: string; kind: string; tone: string; title: string; detail?: string; badge?: string; confirms?: string }

const VISIBILITY_TONE: Record<string, string> = {
  delivered: 'border-emerald-600', draft: 'border-violet-600', internal: 'border-zinc-600',
}

function Basis({ basis }: { basis: string }) {
  const tone = basis === 'buyer_confirmed' ? 'text-emerald-400' : basis === 'estimate' ? 'text-amber-400' : 'text-zinc-500'
  return <span className={cn('text-[10px] uppercase', tone)}>{basis.replace('_', ' ')}</span>
}

const FIELD = 'h-9 rounded-lg border border-zinc-700 bg-zinc-900 px-2 text-xs text-zinc-200 focus:outline-none focus:ring-2 focus:ring-indigo-500'
const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1).replace(/_/g, ' ')
const labelled = (values: string[]): SelectOption[] => values.map(v => ({ value: v, label: cap(v) }))
const contactOptions = (deal: Row): SelectOption[] => [
  { value: '', label: 'No contact' },
  ...deal.deal_participants.map((p: Row) => ({ value: p.contacts.id, label: p.contacts.full_name, hint: p.role ?? p.contacts.job_title })),
]

/** What people pick → how it is stored. LinkedIn and marketplace messages keep their channel under kind "other". */
const INTERACTIONS: Record<string, { label: string; kind: string; channel?: string }> = {
  email: { label: 'Email', kind: 'email' }, whatsapp: { label: 'WhatsApp', kind: 'whatsapp' },
  linkedin: { label: 'LinkedIn', kind: 'other', channel: 'linkedin' }, marketplace: { label: 'Marketplace', kind: 'other', channel: 'marketplace' },
  call: { label: 'Call', kind: 'call' }, meeting: { label: 'Meeting', kind: 'meeting' }, note: { label: 'Note', kind: 'note' },
  document: { label: 'Document', kind: 'document' }, other: { label: 'Other', kind: 'other' },
}
const channelOf = (a: Row) => (a.kind === 'other' && a.channel ? labelOf(INTERACTION_CHANNELS, a.channel) : cap(a.kind))

/** Log an interaction by hand, e.g. a WhatsApp reply. Inbound replies pause outreach on every channel. */
function LogActivity({ deal, onDone }: { deal: Row; onDone: () => void }) {
  const { user } = useAuth()
  const [f, setF] = useState({ kind: 'whatsapp', direction: 'inbound', signal: '', contact: '', subject: '', body: '', at: '', reconnect: '' })
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(p => ({ ...p, [k]: v }))
  const save = async () => {
    if (!user) return
    if (f.direction === 'inbound' && f.signal === 'opt_out' && !f.contact && !deal.contact_id) { toast.error('Pick the contact who opted out'); return }
    setBusy(true)
    const { error } = await db().from('activities').insert({
      user_id: user.id, deal_id: deal.id, contact_id: f.contact || null, kind: INTERACTIONS[f.kind].kind, channel: INTERACTIONS[f.kind].channel ?? null, direction: f.direction,
      visibility: f.kind === 'note' ? 'internal' : 'delivered', buyer_signal: f.direction === 'inbound' ? (f.signal || null) : null,
      subject: f.subject || null, body: f.body || null, provider: 'manual',
      occurred_at: f.at ? new Date(f.at).toISOString() : new Date().toISOString(),
      reconnect_at: f.signal === 'reconnect_later' && f.reconnect ? new Date(f.reconnect).toISOString() : null,
    })
    setBusy(false)
    if (error) { toast.error(error.message); return }
    toast.success(f.direction === 'inbound' ? 'Logged. Open outreach for this buyer is paused.' : 'Logged')
    onDone()
  }
  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-lg p-3 space-y-2">
      <div className="flex flex-wrap gap-2">
        <Select size="sm" className="w-36" aria-label="Channel" value={f.kind} onValueChange={v => set('kind', v)}
          options={Object.entries(INTERACTIONS).map(([value, i]) => ({ value, label: i.label }))} />
        <Select size="sm" className="w-32" aria-label="Direction" value={f.direction} onValueChange={v => set('direction', v)}
          options={[{ value: 'inbound', label: 'From buyer' }, { value: 'outbound', label: 'To buyer' }, { value: 'internal', label: 'Internal' }]} />
        {f.direction === 'inbound' && (
          <Select size="sm" className="w-52" aria-label="Buyer signal" value={f.signal} onValueChange={v => set('signal', v)} placeholder="No signal"
            options={[
              { value: '', label: 'No signal' },
              { value: 'positive', label: 'Positive', hint: 'hand to Adrian' },
              { value: 'neutral', label: 'Neutral' },
              { value: 'ambiguous', label: 'Ambiguous', hint: 'pause for review' },
              { value: 'rejection', label: 'Rejection', hint: 'close deal' },
              { value: 'reconnect_later', label: 'Reconnect later', hint: 'reminder' },
              { value: 'opt_out', label: 'Opt-out', hint: 'stop contact' },
            ]} />
        )}
        <Select size="sm" className="w-44" aria-label="Contact" value={f.contact} onValueChange={v => set('contact', v)} placeholder="No contact"
          options={contactOptions(deal)} />
        <input type="datetime-local" className={FIELD} value={f.at} onChange={e => set('at', e.target.value)} title="When (default now)" />
        {f.signal === 'reconnect_later' && (
          <input type="datetime-local" className={FIELD} value={f.reconnect} onChange={e => set('reconnect', e.target.value)} title="Reconnect on" />
        )}
      </div>
      <Input value={f.subject} onChange={e => set('subject', e.target.value)} placeholder="Subject (optional)" />
      <Textarea value={f.body} onChange={e => set('body', e.target.value)} placeholder="What was said" rows={3} />
      <Button size="sm" onClick={save} disabled={busy}>{busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Log activity</Button>
    </div>
  )
}

function AddFollowUp({ deal, onDone }: { deal: Row; onDone: () => void }) {
  const { user } = useAuth()
  const [f, setF] = useState({ action: '', owner: deal.owner ?? 'adrian', kind: 'reply', due: '', contact: '' })
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(p => ({ ...p, [k]: v }))
  const save = async () => {
    if (!user || !f.action.trim() || !f.due) { toast.error('Action and due time are required'); return }
    setBusy(true)
    const { error } = await db().from('follow_ups').insert({
      user_id: user.id, deal_id: deal.id, contact_id: f.contact || null, action: f.action.trim(),
      owner: f.owner, kind: f.kind, due_at: new Date(f.due).toISOString(),
      time_zone: Intl.DateTimeFormat().resolvedOptions().timeZone || TZ,
    })
    setBusy(false)
    if (error) { toast.error(error.message); return }
    toast.success('Follow-up added')
    onDone()
  }
  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-lg p-3 space-y-2">
      <Input value={f.action} onChange={e => set('action', e.target.value)} placeholder="e.g. Reply to the CTO" />
      <div className="flex flex-wrap gap-2">
        <Select size="sm" className="w-32" aria-label="Owner" value={f.owner} onValueChange={v => set('owner', v)} options={labelled(OWNERS)} />
        <Select size="sm" className="w-32" aria-label="Kind" value={f.kind} onValueChange={v => set('kind', v)}
          options={labelled(['reply', 'outreach', 'reminder', 'internal'])} />
        <Select size="sm" className="w-44" aria-label="Contact" value={f.contact} onValueChange={v => set('contact', v)} placeholder="No contact"
          options={contactOptions(deal)} />
        <input type="datetime-local" className={FIELD} value={f.due} onChange={e => set('due', e.target.value)} />
      </div>
      <Button size="sm" onClick={save} disabled={busy}>{busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Add follow-up</Button>
    </div>
  )
}

function DealDetail() {
  const id = useSearchParams().get('id')
  const [loading, setLoading] = useState(true)
  const [d, setD] = useState<Row | null>(null)
  const [siblings, setSiblings] = useState<Row[]>([])
  const [panel, setPanel] = useState<'' | 'activity' | 'follow-up'>('')
  const [dialog, setDialog] = useState<'' | 'edit' | 'lost'>('')
  const isAdmin = useIsAdmin()

  const load = useCallback(async () => {
    if (!id) return
    const c = db()
    const [deal, activities, history, followUps, drafts, approvals, assessments, proposals, handoff] = await Promise.all([
      c.from('deals').select('*, companies(*), leads!deals_lead_id_fkey(*, lead_evidence(*)), deal_participants(role, is_primary, contacts(id, full_name, email, job_title, do_not_contact))').eq('id', id).maybeSingle(),
      c.from('activities').select('*, contacts(full_name)').eq('deal_id', id).order('occurred_at', { ascending: false }).limit(200),
      c.from('deal_stage_history').select('*').eq('deal_id', id).order('changed_at'),
      c.from('follow_ups').select('*').eq('deal_id', id).order('due_at'),
      c.from('sales_drafts').select('*, sales_draft_revisions(revision, channel, subject, created_by, created_at, change_note)').eq('deal_id', id).order('created_at', { ascending: false }),
      c.from('approvals').select('*, sales_drafts!inner(deal_id, purpose)').eq('sales_drafts.deal_id', id),
      c.from('deal_assessments').select('*').eq('deal_id', id).order('revision', { ascending: false }),
      c.from('proposals').select('*').eq('deal_id', id).order('revision', { ascending: false }),
      c.from('delivery_handoffs').select('*').eq('deal_id', id).maybeSingle(),
    ])
    const err = [deal, activities, history, followUps, drafts, approvals, assessments, proposals, handoff].find(r => r.error)
    if (err) toast.error(err.error.message)
    setD({
      deal: deal.data, activities: activities.data ?? [], history: history.data ?? [], followUps: followUps.data ?? [],
      drafts: drafts.data ?? [], approvals: approvals.data ?? [], assessments: assessments.data ?? [], proposals: proposals.data ?? [],
      handoff: handoff.data,
    })
    setLoading(false)
    // Earlier or later work for the same customer, to link repeat business.
    if (deal.data?.company_id) {
      const { data: rows } = await c.from('deals').select('id, title, stage, created_at').eq('company_id', deal.data.company_id).neq('id', id).order('created_at', { ascending: false })
      setSiblings(rows ?? [])
    } else setSiblings([])
  }, [id])

  useEffect(() => { load() }, [load])

  if (!id) return <p className="p-6 text-zinc-400">No deal selected.</p>
  if (loading || !d) return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
  if (!d.deal) return <p className="p-6 text-zinc-400">Deal not found.</p>

  const deal = d.deal
  const timeline: TimelineEntry[] = [
    ...d.activities.map((a: Row) => ({
      at: a.occurred_at, kind: `${channelOf(a)} · ${a.direction}`, tone: VISIBILITY_TONE[a.visibility] ?? 'border-zinc-600',
      title: a.subject || `${channelOf(a)} ${a.direction === 'inbound' ? 'from' : a.direction === 'outbound' ? 'to' : 'about'} ${a.contacts?.full_name ?? 'buyer'}`,
      detail: a.body ?? undefined, badge: a.visibility === 'delivered' ? 'delivered' : a.visibility === 'draft' ? 'draft' : 'internal note',
      // Only a buyer's own message or a meeting can confirm a scope.
      confirms: a.visibility !== 'draft' && (a.kind === 'meeting' || (a.direction === 'inbound' && a.kind !== 'note')) ? a.id : undefined,
    })),
    ...d.history.map((h: Row) => ({
      at: h.changed_at, kind: 'stage', tone: 'border-blue-600',
      title: h.from_stage ? `${h.from_stage} → ${h.to_stage}` : `Created in ${h.to_stage}`,
      detail: h.seconds_in_previous_stage ? `${Math.round(h.seconds_in_previous_stage / 86400)} days in previous stage` : undefined,
    })),
    ...d.drafts.flatMap((dr: Row) => dr.sales_draft_revisions.map((r: Row) => ({
      at: r.created_at, kind: 'draft', tone: 'border-violet-600',
      title: `${dr.purpose ?? 'Draft'} · revision ${r.revision} by ${r.created_by}`, detail: r.change_note ?? r.subject ?? undefined, badge: 'draft',
    }))),
    ...d.approvals.filter((a: Row) => a.decided_at).map((a: Row) => ({
      at: a.decided_at, kind: 'approval', tone: 'border-amber-500',
      title: `${a.sales_drafts?.purpose ?? 'Draft'} revision ${a.revision}: ${a.status.replace('_', ' ')} by ${a.decided_by} via ${a.decided_via}`,
      detail: a.comment ?? undefined,
    })),
  ].sort((a, b) => Date.parse(b.at) - Date.parse(a.at))

  const patchDeal = async (patch: Row, done: string) => {
    const { data: rows, error } = await db().from('deals').update(patch).eq('id', deal.id).eq('version', deal.version).select('id')
    if (error) toast.error(error.message)
    else if (!rows?.length) toast.error('Someone else changed this deal. It has been reloaded.')
    else toast.success(done)
    load()
  }
  const gaps = missingSteps(deal)
  const confirmedBy = d.activities.find((a: Row) => a.id === deal.scope_confirmed_activity_id)
  const facts = [
    ['Buyer type', labelOf(BUYER_TYPES, deal.buyer_type)], ['Market', deal.market_country ? `${countryName(deal.market_country)}${deal.market_time_zone ? ` (${deal.market_time_zone})` : ''}` : 'Unknown'],
    ['Service', labelOf(SERVICES, deal.service)], ['Engagement', labelOf(ENGAGEMENTS, deal.engagement_type)], ['Found through', labelOf(ACQUISITION_CHANNELS, deal.acquisition_channel)],
    ...(deal.secondary_capabilities?.length ? [['Other capabilities', deal.secondary_capabilities.join(', ')]] : []),
  ]

  const latestAssessment = (kind: string) => d.assessments.find((a: Row) => a.kind === kind)
  const tech = latestAssessment('technical')
  const comm = latestAssessment('commercial')

  return (
    <div className="p-6 max-w-6xl mx-auto space-y-6">
      <Link href="/dashboard/pipeline" className="inline-flex items-center gap-1 text-sm text-zinc-400 hover:text-zinc-200">
        <ArrowLeft className="w-4 h-4" /> Pipeline
      </Link>

      <header className="space-y-1">
        <h1 className="text-2xl font-bold text-zinc-100">{deal.title}</h1>
        <p className="text-sm text-zinc-400">
          {deal.stage} · owner {deal.owner ?? 'unassigned'} · {isPriced(deal) ? `${labelOf(VALUE_STATUSES, deal.value_status).toLowerCase()} ${dealValue(deal)}` : 'unpriced'}
          {deal.forecast_status !== 'active' && ` · ${cap(deal.forecast_status)}`}
          {deal.companies ? ` · ${deal.companies.name}` : ''} · v{deal.version}
        </p>
        <p className="text-sm text-indigo-300">
          {deal.next_action ? `Next: ${deal.next_action} · review ${when(deal.next_review_at)}` : deal.waiting_reason ? `Waiting: ${deal.waiting_reason}` : 'No next action recorded'}
        </p>
        {gaps.length > 0 && <p className="text-sm text-amber-400">Needs {gaps.join(', ')}</p>}
        {deal.value_review && <p className="text-sm text-amber-400">The fee was recorded as 0. Edit the deal to enter it or confirm that it is unpriced.</p>}
        {deal.scope_confirmed_activity_id && (
          <p className="text-sm text-emerald-400">
            Buyer confirmed{confirmedBy ? ` in ${channelOf(confirmedBy)}, ${when(confirmedBy.occurred_at)}` : ''}
            <button className="ml-2 text-xs text-zinc-400 hover:underline" onClick={() => patchDeal({ scope_confirmed_activity_id: null }, 'Confirmation removed')}>Remove</button>
          </p>
        )}
        {deal.stage === 'Lost' && deal.closed_reason && <p className="text-sm text-red-400">Lost: {labelOf(LOSS_CATEGORIES, deal.loss_category, 'no category')} · {deal.closed_reason}</p>}
        <div className="flex flex-wrap gap-2 pt-2">
          <Select size="sm" className="w-40" aria-label="Stage" value={deal.stage} options={opts(STAGES)}
            onValueChange={v => v === 'Lost' ? setDialog('lost') : patchDeal({ stage: v }, `Moved to ${v}`)} />
          <Button size="sm" variant="outline" onClick={() => setDialog('edit')}><Pencil className="w-3.5 h-3.5" /> Edit deal</Button>
          <Button size="sm" variant={panel === 'activity' ? 'default' : 'outline'} onClick={() => setPanel(p => p === 'activity' ? '' : 'activity')}>
            <MessageSquarePlus className="w-3.5 h-3.5" /> Log activity
          </Button>
          <Button size="sm" variant={panel === 'follow-up' ? 'default' : 'outline'} onClick={() => setPanel(p => p === 'follow-up' ? '' : 'follow-up')}>
            <AlarmClockPlus className="w-3.5 h-3.5" /> Add follow-up
          </Button>
          {!['Won', 'Lost'].includes(deal.stage) && <Button size="sm" variant="ghost" onClick={() => setDialog('lost')}>Close as lost</Button>}
        </div>
        <Dialog open={dialog === 'edit'} onOpenChange={o => { if (!o) setDialog('') }}>
          <DialogContent className="max-w-2xl">
            <DialogHeader><DialogTitle className="pr-6">Edit deal</DialogTitle></DialogHeader>
            {dialog === 'edit' && <DealForm deal={deal} onSave={() => { setDialog(''); load() }} onClose={() => setDialog('')} />}
          </DialogContent>
        </Dialog>
        <LostDialog deal={dialog === 'lost' ? deal : null} onClose={() => setDialog('')} onDone={load} />
        {panel === 'activity' && <LogActivity deal={deal} onDone={() => { setPanel(''); load() }} />}
        {panel === 'follow-up' && <AddFollowUp deal={deal} onDone={() => { setPanel(''); load() }} />}
      </header>

      <Handovers path={`/deals/${deal.id}/context?activities=1`} version={deal.version} />

      {d.handoff && (
        <section className="bg-emerald-950/30 border border-emerald-800/50 rounded-xl p-4 space-y-2 text-sm">
          <h2 className="font-semibold text-emerald-300">Delivery handoff</h2>
          <p className="text-zinc-300">{d.handoff.scope ?? 'Scope not recorded in a proposal'}</p>
          {d.handoff.delivery_date && <p className="text-xs text-zinc-400">Delivery date: {d.handoff.delivery_date}</p>}
          {d.handoff.exclusions?.length > 0 && <p className="text-xs text-zinc-400">Exclusions: {d.handoff.exclusions.join(', ')}</p>}
          {d.handoff.milestones?.length > 0 && <p className="text-xs text-zinc-400">Milestones: {d.handoff.milestones.map((m: Row) => m.name ?? m.title ?? JSON.stringify(m)).join(' · ')}</p>}
          <p className="text-xs text-zinc-400">Contacts: {d.handoff.contacts.map((c: Row) => `${c.name}${c.role ? ` (${c.role})` : ''}`).join(', ') || '—'}</p>
          {d.handoff.open_risks?.length > 0 && (
            <div className="text-xs text-amber-300">Open risks: {d.handoff.open_risks.map((r: Row) => r.statement).join(' · ')}</div>
          )}
        </section>
      )}

      {isAdmin && <DealMoney key={deal.id} deal={deal} handoff={d.handoff} />}

      <div className="grid lg:grid-cols-3 gap-6">
        <section className="lg:col-span-2 space-y-3">
          <h2 className="text-sm font-semibold text-zinc-300">Timeline</h2>
          {timeline.length === 0 && <p className="text-xs text-zinc-600">No activity yet.</p>}
          {timeline.map((t, i) => (
            <div key={i} className={cn('bg-zinc-900 border border-zinc-800 border-l-2 rounded-lg p-3', t.tone)}>
              <div className="flex items-center gap-2 text-xs text-zinc-500">
                <span>{when(t.at)}</span><span>·</span><span>{t.kind}</span>
                {t.badge && <span className="ml-auto uppercase text-[10px] bg-zinc-800 rounded px-1.5 py-0.5">{t.badge}</span>}
              </div>
              <p className="text-sm text-zinc-100 mt-1">{t.title}</p>
              {t.detail && <p className="text-xs text-zinc-400 mt-1 whitespace-pre-wrap line-clamp-6">{t.detail}</p>}
              {t.confirms && t.confirms === deal.scope_confirmed_activity_id && <p className="text-xs text-emerald-400 mt-1">Confirms a current scope or purchase discussion</p>}
              {t.confirms && t.confirms !== deal.scope_confirmed_activity_id && !['Won', 'Lost'].includes(deal.stage) && (
                <button className="text-xs text-indigo-400 hover:underline mt-1" title="The buyer describes a current scope or a decision to buy"
                  onClick={() => patchDeal({ scope_confirmed_activity_id: t.confirms }, 'Marked as buyer confirmed')}>Buyer confirms the scope here</button>
              )}
            </div>
          ))}
        </section>

        <aside className="space-y-6">
          <div>
            <h2 className="text-sm font-semibold text-zinc-300 mb-2">Commercial brief</h2>
            <dl className="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-xs mb-3">
              {facts.map(([label, value]) => <div key={label} className="contents"><dt className="text-zinc-500">{label}</dt><dd className={value === 'Unknown' ? 'text-zinc-500' : 'text-zinc-200'}>{value}</dd></div>)}
            </dl>
            <BriefSummary row={deal} />
          </div>

          {siblings.length > 0 && (
            <div>
              <h2 className="text-sm font-semibold text-zinc-300 mb-2">Same customer</h2>
              {siblings.map(x => <Link key={x.id} href={`/dashboard/deals?id=${x.id}`} className="block text-xs text-zinc-200 hover:text-indigo-300 py-0.5">{x.title} <span className="text-zinc-500">{x.stage}</span></Link>)}
              <label className="block mt-2 space-y-1">
                <span className="block text-xs text-zinc-500">Repeat business from</span>
                <Select size="sm" aria-label="Repeat business from" value={deal.repeat_of_deal_id ?? ''}
                  onValueChange={v => patchDeal({ repeat_of_deal_id: v || null }, 'Saved')}
                  options={[{ value: '', label: 'Not repeat business' }, ...siblings.map(x => ({ value: x.id, label: x.title, hint: x.stage }))]} />
              </label>
            </div>
          )}

          <div>
            <h2 className="text-sm font-semibold text-zinc-300 mb-2">People</h2>
            {deal.deal_participants.map((p: Row) => (
              <Link key={p.contacts.id} href={`/dashboard/contacts/profile?id=${p.contacts.id}`} className="block text-sm text-zinc-200 hover:text-indigo-300">
                {p.contacts.full_name} <span className="text-zinc-500 text-xs">{p.role ?? p.contacts.job_title ?? ''}{p.is_primary ? ' · primary' : ''}</span>
                {p.contacts.do_not_contact && <span className="ml-1 text-xs text-red-400">opted out</span>}
              </Link>
            ))}
          </div>

          <div>
            <h2 className="text-sm font-semibold text-zinc-300 mb-2">Follow-ups</h2>
            {d.followUps.map((f: Row) => (
              <div key={f.id} className="text-xs py-1 border-b border-zinc-800">
                <p className={cn('text-zinc-200', f.status !== 'open' && 'line-through text-zinc-500')}>{f.action}</p>
                <p className="text-zinc-500">{f.owner} · {f.status} · due {when(f.due_at)}{f.status_reason ? ` · ${f.status_reason}` : ''}</p>
              </div>
            ))}
          </div>

          {[['Technical review', tech], ['Commercial review', comm]].map(([label, a]) => a && (
            <div key={label as string}>
              <h2 className="text-sm font-semibold text-zinc-300 mb-2">{label as string} · rev {(a as Row).revision}</h2>
              {(a as Row).summary && <p className="text-xs text-zinc-400 mb-2">{(a as Row).summary}</p>}
              {['requirements', 'assumptions', 'risks', 'open_questions'].map(k => ((a as Row)[k] ?? []).length > 0 && (
                <div key={k} className="mb-2">
                  <p className="text-[11px] uppercase text-zinc-500">{k.replace('_', ' ')}</p>
                  {(a as Row)[k].map((it: Row, i: number) => (
                    <p key={i} className="text-xs text-zinc-300">• {it.statement} <Basis basis={it.basis} /></p>
                  ))}
                </div>
              ))}
              {(a as Row).kind === 'commercial' && (
                <p className="text-xs text-zinc-400">
                  Budget: {(a as Row).budget_amount == null ? 'unknown' : `${(a as Row).budget_currency} ${(a as Row).budget_amount} (${(a as Row).budget_basis})`}
                </p>
              )}
            </div>
          ))}

          {d.proposals.length > 0 && (
            <div>
              <h2 className="text-sm font-semibold text-zinc-300 mb-2">Proposals</h2>
              {d.proposals.map((p: Row) => (
                <div key={p.id} className="flex items-center gap-2 text-xs text-zinc-300 py-0.5">
                  <span className="flex-1">rev {p.revision} · {p.currency} {p.amount ?? '—'} · {p.status}{p.sent_at ? ` ${when(p.sent_at)}` : ''}</span>
                  {p.status === 'approved' && (
                    <button className="text-emerald-400 hover:underline" onClick={async () => {
                      if (!confirm(`Confirm you submitted proposal revision ${p.revision} to the buyer?`)) return
                      try { await callV1(`/proposals/${p.id}/sent`, {}); toast.success('Proposal marked as submitted'); load() }
                      catch (e) { toast.error((e as Error).message) }
                    }}>I submitted it</button>
                  )}
                </div>
              ))}
            </div>
          )}

          {deal.leads && (
            <div>
              <h2 className="text-sm font-semibold text-zinc-300 mb-2">Source</h2>
              <p className="text-xs text-zinc-400">{deal.leads.source_name} · captured {when(deal.leads.captured_at)}</p>
              {deal.leads.source_url && <a href={deal.leads.source_url} target="_blank" rel="noreferrer" className="text-xs text-indigo-400 break-all">{deal.leads.source_url}</a>}
              {deal.leads.lead_evidence.map((e: Row) => (
                <p key={e.id} className="text-xs text-zinc-400 mt-1">[{e.kind}, {e.strength}] {e.excerpt ?? e.url}</p>
              ))}
            </div>
          )}
        </aside>
      </div>
    </div>
  )
}

export default function DealPage() {
  return (
    <Suspense fallback={<div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>}>
      <DealDetail />
    </Suspense>
  )
}
