'use client'

import { useCallback, useEffect, useMemo, useState } from 'react'
import Link from 'next/link'
import { supabase } from '@/lib/supabase'
import { callV1 } from '@/lib/v1-client'
import { Button } from '@/components/ui/button'
import { Textarea } from '@/components/ui/textarea'
import { toast } from 'sonner'
import { cn } from '@/lib/utils'
import {
  Loader2, CheckCircle2, XCircle, MessageSquareWarning, Send, AlarmClock,
  MessageCircle, PauseCircle, CalendarClock, Copy, RefreshCw,
} from 'lucide-react'

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>

const db = () => supabase.schema('crm' as never) as any

const TZ = 'Asia/Jakarta'
function when(iso: string | null | undefined) {
  if (!iso) return '—'
  return new Date(iso).toLocaleString('en-GB', { timeZone: TZ, dateStyle: 'medium', timeStyle: 'short' })
}

function recordLink(r: Row) {
  if (r.deal_id) return { href: `/dashboard/deals?id=${r.deal_id}`, label: r.deals?.title ?? 'Open deal' }
  if (r.contact_id) return { href: `/dashboard/contacts/profile?id=${r.contact_id}`, label: r.contacts?.full_name ?? 'Open contact' }
  return null
}

function Section({ title, icon: Icon, count, tone, children }: {
  title: string; icon: React.ElementType; count: number; tone: string; children: React.ReactNode
}) {
  return (
    <section className="bg-zinc-900 border border-zinc-800 rounded-xl">
      <header className="flex items-center gap-2 px-4 py-3 border-b border-zinc-800">
        <Icon className={cn('w-4 h-4', tone)} />
        <h2 className="text-sm font-semibold text-zinc-100">{title}</h2>
        <span className="ml-auto text-xs text-zinc-500 bg-zinc-800 rounded-full px-2 py-0.5">{count}</span>
      </header>
      <div className="divide-y divide-zinc-800">
        {count === 0 ? <p className="px-4 py-4 text-xs text-zinc-600">Nothing here.</p> : children}
      </div>
    </section>
  )
}

function Item({ title, meta, why, link, children }: {
  title: string; meta?: string; why?: string; link?: { href: string; label: string } | null; children?: React.ReactNode
}) {
  return (
    <div className="px-4 py-3 space-y-1.5">
      <div className="flex items-start gap-2">
        <p className="text-sm text-zinc-100 flex-1">{title}</p>
        {link && <Link href={link.href} className="text-xs text-indigo-400 hover:underline shrink-0">{link.label} →</Link>}
      </div>
      {meta && <p className="text-xs text-zinc-500">{meta}</p>}
      {why && <p className="text-xs text-amber-300/80">{why}</p>}
      {children}
    </div>
  )
}

const recipientsText = (r?: Row) => (r?.recipients ?? []).map((x: Row) => x.address ?? x.name ?? x.contact_id).join(', ')
const termsText = (t?: Row | null) => t ? [t.currency && `${t.currency} ${t.amount ?? '—'}`, t.delivery_date && `delivery ${t.delivery_date}`, t.scope].filter(Boolean).join(' · ') : '—'

/** "Show changes": what differs from the previous revision. */
function RevisionChanges({ rev, prev }: { rev?: Row; prev?: Row }) {
  const [open, setOpen] = useState(false)
  if (!rev || !prev) return null
  const changes: [string, string, string][] = []
  if (recipientsText(prev) !== recipientsText(rev)) changes.push(['Recipients', recipientsText(prev), recipientsText(rev)])
  if (prev.channel !== rev.channel) changes.push(['Channel', prev.channel, rev.channel])
  if ((prev.subject ?? '') !== (rev.subject ?? '')) changes.push(['Subject', prev.subject ?? '—', rev.subject ?? '—'])
  if (JSON.stringify(prev.commercial_terms ?? null) !== JSON.stringify(rev.commercial_terms ?? null)) changes.push(['Terms', termsText(prev.commercial_terms), termsText(rev.commercial_terms)])
  if (JSON.stringify(prev.attachments ?? []) !== JSON.stringify(rev.attachments ?? [])) {
    const names = (a: Row[]) => (a ?? []).map(x => x.name ?? x.url).join(', ') || 'none'
    changes.push(['Attachments', names(prev.attachments), names(rev.attachments)])
  }
  const bodyChanged = prev.body !== rev.body
  if (!changes.length && !bodyChanged) return <p className="text-xs text-zinc-500">No changes from revision {prev.revision}.</p>
  return (
    <div className="rounded-lg border border-amber-800/40 bg-amber-950/20 p-2 text-xs space-y-1">
      <p className="text-amber-300">Changed since revision {prev.revision}: {[...changes.map(c => c[0]), ...(bodyChanged ? ['Body'] : [])].join(', ')}</p>
      {changes.map(([field, from, to]) => (
        <p key={field} className="text-zinc-400"><span className="text-zinc-300">{field}:</span> <s className="text-red-400/80">{from}</s> → <span className="text-emerald-300">{to}</span></p>
      ))}
      {bodyChanged && (
        <>
          <button className="text-indigo-400 hover:underline" onClick={() => setOpen(o => !o)}>{open ? 'Hide' : 'Show'} previous body</button>
          {open && <p className="whitespace-pre-wrap text-zinc-500 line-through decoration-zinc-700 max-h-40 overflow-y-auto">{prev.body}</p>}
        </>
      )}
    </div>
  )
}

function DecisionButtons({ approval, onDone, approveLabel }: { approval: Row; onDone: () => void; approveLabel: string }) {
  const [comment, setComment] = useState('')
  const [busy, setBusy] = useState<string | null>(null)
  const decide = async (decision: 'approved' | 'changes_requested' | 'rejected') => {
    if (decision !== 'approved' && !comment.trim()) { toast.error('Add a comment so the owner knows what to change'); return }
    setBusy(decision)
    try {
      await callV1(`/approvals/${approval.id}/decision`, { decision, revision: approval.revision, comment: comment.trim() || undefined })
      toast.success(decision === 'approved' ? 'Approved — ready for you to send' : 'Decision recorded')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(null)
    }
  }
  return (
    <>
      <Textarea value={comment} onChange={e => setComment(e.target.value)} placeholder="Comment (required to request changes or reject)" rows={2} />
      <div className="flex gap-2">
        <Button size="sm" onClick={() => decide('approved')} disabled={!!busy}>
          {busy === 'approved' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <CheckCircle2 className="w-3.5 h-3.5" />} {approveLabel}
        </Button>
        <Button size="sm" variant="outline" onClick={() => decide('changes_requested')} disabled={!!busy}>Request changes</Button>
        <Button size="sm" variant="ghost" onClick={() => decide('rejected')} disabled={!!busy}>
          <XCircle className="w-3.5 h-3.5" /> Reject
        </Button>
      </div>
    </>
  )
}

function ProposalApprovalCard({ approval, onDone }: { approval: Row; onDone: () => void }) {
  const p = approval.proposals
  return (
    <Item
      title={`Proposal revision ${p?.revision} · ${p?.currency} ${p?.amount ?? 'amount TBD'}`}
      meta={`Requested by ${approval.requested_by} ${when(approval.requested_at)}${p?.delivery_date ? ` · delivery ${p.delivery_date}` : ''}`}
      link={recordLink({ deal_id: p?.deal_id, deals: p?.deals })}
    >
      <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
        <p className="text-zinc-300 whitespace-pre-wrap">{p?.scope}</p>
        {p?.assumptions?.length > 0 && <p className="text-zinc-500">Assumptions: {p.assumptions.join('; ')}</p>}
        {p?.exclusions?.length > 0 && <p className="text-zinc-500">Exclusions: {p.exclusions.join('; ')}</p>}
        {p?.document_url && <a href={p.document_url} target="_blank" rel="noreferrer" className="text-indigo-400 underline">Open document</a>}
      </div>
      <DecisionButtons approval={approval} onDone={onDone} approveLabel="Approve proposal" />
    </Item>
  )
}

function DuplicateCard({ review, records, onDone }: { review: Row; records: Record<string, Row>; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const a = records[review.record_a]
  const b = records[review.record_b]
  const label = (r?: Row) => r ? (r.full_name ? `${r.full_name} <${r.email}>` : r.name ?? r.title) : 'record no longer exists'
  const decide = async (decision: 'merged' | 'distinct', keep?: string) => {
    if (decision === 'merged' && !confirm(`Keep "${label(records[keep!])}" and merge the other into it? Its original id and fields are kept in the merge history.`)) return
    setBusy(true)
    try {
      await callV1(`/duplicates/${review.id}/decision`, { decision, keep })
      toast.success(decision === 'merged' ? 'Merged' : 'Marked as different records')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item title={`Possible duplicate ${review.entity}`} meta={`Flagged by ${review.flagged_by ?? 'system'} · match: ${(review.match_reasons ?? []).join(', ') || 'unspecified'}`}>
      <div className="text-xs text-zinc-300 space-y-0.5">
        <p>A: {label(a)}</p>
        <p>B: {label(b)}</p>
      </div>
      <div className="flex flex-wrap gap-2">
        <Button size="sm" variant="outline" disabled={busy || !a || !b} onClick={() => decide('merged', review.record_a)}>Keep A, merge B</Button>
        <Button size="sm" variant="outline" disabled={busy || !a || !b} onClick={() => decide('merged', review.record_b)}>Keep B, merge A</Button>
        <Button size="sm" variant="ghost" disabled={busy} onClick={() => decide('distinct')}>Not duplicates</Button>
      </div>
    </Item>
  )
}

function ApprovalCard({ approval, onDone }: { approval: Row; onDone: () => void }) {
  const draft = approval.sales_drafts
  const rev = draft?.sales_draft_revisions?.find((r: Row) => r.revision === approval.revision)
  const prev = draft?.sales_draft_revisions?.find((r: Row) => r.revision === approval.revision - 1)

  const terms = rev?.commercial_terms
  return (
    <Item
      title={draft?.purpose ?? 'Draft for approval'}
      meta={`Revision ${approval.revision} · ${rev?.channel ?? ''} · owner ${draft?.owner} · requested by ${approval.requested_by} ${when(approval.requested_at)}`}
      link={recordLink({ deal_id: draft?.deal_id, deals: draft?.deals })}
    >
      {rev && (
        <div className="rounded-lg bg-zinc-950 border border-zinc-800 p-3 text-xs space-y-1">
          <p className="text-zinc-400">To: {rev.recipients.map((r: Row) => r.address ?? r.name ?? r.contact_id).join(', ')}</p>
          {rev.subject && <p className="text-zinc-300 font-medium">{rev.subject}</p>}
          <p className="text-zinc-300 whitespace-pre-wrap max-h-48 overflow-y-auto">{rev.body}</p>
          {terms && (
            <p className="text-amber-300">
              Terms: {terms.currency} {terms.amount ?? '—'}{terms.delivery_date ? ` · delivery ${terms.delivery_date}` : ''}{terms.scope ? ` · ${terms.scope}` : ''}
            </p>
          )}
          {rev.attachments?.length > 0 && <p className="text-zinc-500">Attachments: {rev.attachments.map((a: Row) => a.name ?? a.url).join(', ')}</p>}
        </div>
      )}
      <RevisionChanges rev={rev} prev={prev} />
      <DecisionButtons approval={approval} onDone={onDone} approveLabel="Approve draft" />
    </Item>
  )
}

function ReadyToSend({ draft, onDone }: { draft: Row; onDone: () => void }) {
  const rev = draft.sales_draft_revisions?.find((r: Row) => r.revision === draft.current_revision)
  const [busy, setBusy] = useState(false)
  const copy = async () => {
    await navigator.clipboard.writeText([rev?.subject, rev?.body].filter(Boolean).join('\n\n'))
    toast.success('Copied')
  }
  const markSent = async () => {
    if (!confirm('Confirm you have sent this exact revision to the buyer?')) return
    setBusy(true)
    try {
      await callV1(`/drafts/${draft.id}/sent`, { revision: draft.current_revision })
      toast.success('Marked as sent')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item
      title={draft.purpose ?? 'Approved draft'}
      meta={`Revision ${draft.current_revision} · ${rev?.channel ?? ''} to ${rev?.recipients?.map((r: Row) => r.address ?? r.name).join(', ')}`}
      why="Approved but not sent yet. The linked follow-up stays open until you confirm the send."
      link={recordLink(draft)}
    >
      <div className="flex gap-2">
        <Button size="sm" variant="outline" onClick={copy}><Copy className="w-3.5 h-3.5" /> Copy text</Button>
        <Button size="sm" onClick={markSent} disabled={busy}>
          {busy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />} I sent it
        </Button>
      </div>
    </Item>
  )
}

function ReadyProposal({ proposal, onDone }: { proposal: Row; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const markSent = async () => {
    if (!confirm(`Confirm you submitted proposal revision ${proposal.revision} to the buyer?`)) return
    setBusy(true)
    try {
      await callV1(`/proposals/${proposal.id}/sent`, {})
      toast.success('Proposal marked as submitted')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Item title={`Proposal revision ${proposal.revision} · ${proposal.currency} ${proposal.amount ?? 'TBD'}`}
      why="Approved but not submitted yet. The deal moves to Proposal sent when you confirm."
      link={recordLink({ deal_id: proposal.deal_id, deals: proposal.deals })}>
      <Button size="sm" onClick={markSent} disabled={busy}>
        {busy ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <Send className="w-3.5 h-3.5" />} I submitted it
      </Button>
    </Item>
  )
}

export default function InboxPage() {
  const [loading, setLoading] = useState(true)
  const [data, setData] = useState<Record<string, Row[]>>({})
  const [dupeRecords, setDupeRecords] = useState<Record<string, Row>>({})

  const load = useCallback(async () => {
    const now = new Date()
    const in7 = new Date(now.getTime() + 7 * 86400_000).toISOString()
    const since = new Date(now.getTime() - 30 * 86400_000).toISOString()
    const c = db()
    const [approvals, ready, overdue, paused, upcoming, deadlines, inbound, outbound, dupes, staleDeals, propApprovals, readyProps] = await Promise.all([
      c.from('approvals').select('*, sales_drafts(*, deals(id, title), sales_draft_revisions(*))').eq('status', 'pending').not('draft_id', 'is', null).order('requested_at'),
      c.from('sales_drafts').select('*, deals(id, title), sales_draft_revisions(*)').eq('status', 'approved'),
      c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'open').lt('due_at', now.toISOString()).order('due_at'),
      c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'paused').order('updated_at', { ascending: false }).limit(50),
      c.from('follow_ups').select('*, deals(id, title), contacts(id, full_name)').eq('status', 'open').gte('due_at', now.toISOString()).lte('due_at', in7).order('due_at'),
      c.from('leads').select('id, title, deadline_at, deal_id').in('status', ['new', 'qualifying', 'qualified']).gte('deadline_at', now.toISOString()).lte('deadline_at', in7).order('deadline_at'),
      c.from('activities').select('*, deals(id, title), contacts(id, full_name)').eq('direction', 'inbound').gte('occurred_at', since).order('occurred_at', { ascending: false }).limit(200),
      c.from('activities').select('deal_id, contact_id, occurred_at').eq('direction', 'outbound').gte('occurred_at', since).limit(1000),
      c.from('duplicate_reviews').select('*').eq('status', 'open').limit(50),
      c.from('deals').select('id, title, stage, owner, next_action, next_review_at, waiting_reason').not('stage', 'in', '(Won,Lost)').eq('forecast_status', 'active'),
      c.from('approvals').select('*, proposals(*, deals(id, title))').eq('status', 'pending').not('proposal_id', 'is', null).order('requested_at'),
      c.from('proposals').select('*, deals(id, title)').eq('status', 'approved'),
    ])
    const err = [approvals, ready, overdue, paused, upcoming, deadlines, inbound, outbound, dupes, staleDeals, propApprovals, readyProps].find(r => r.error)
    if (err) toast.error(err.error.message)

    // Unanswered: latest inbound per deal/contact with no outbound after it.
    const lastOut = new Map<string, number>()
    for (const o of outbound.data ?? []) {
      const t = Date.parse(o.occurred_at)
      for (const k of [o.deal_id && `d:${o.deal_id}`, o.contact_id && `c:${o.contact_id}`]) {
        if (k) lastOut.set(k, Math.max(lastOut.get(k) ?? 0, t))
      }
    }
    const seen = new Set<string>()
    const unanswered = (inbound.data ?? []).filter((a: Row) => {
      const key = a.deal_id ? `d:${a.deal_id}` : `c:${a.contact_id}`
      if (seen.has(key)) return false
      seen.add(key)
      if (a.buyer_signal === 'opt_out' || a.buyer_signal === 'rejection') return false
      return (lastOut.get(key) ?? 0) < Date.parse(a.occurred_at)
    })

    // Deals without a next action, or whose review date has passed.
    const needsNextStep = (staleDeals.data ?? []).filter((d: Row) =>
      (!d.next_action && !d.waiting_reason) || (d.next_review_at && Date.parse(d.next_review_at) < now.getTime()))

    // Names for records in duplicate reviews.
    const dupeRows: Row[] = dupes.data ?? []
    const idsFor = (entity: string) => dupeRows.filter(r => r.entity === entity).flatMap(r => [r.record_a, r.record_b])
    const [dc, dco, dl] = await Promise.all([
      idsFor('contact').length ? c.from('contacts').select('id, full_name, email').in('id', idsFor('contact')) : { data: [] },
      idsFor('company').length ? c.from('companies').select('id, name').in('id', idsFor('company')) : { data: [] },
      idsFor('lead').length ? c.from('leads').select('id, title').in('id', idsFor('lead')) : { data: [] },
    ])
    setDupeRecords(Object.fromEntries([...(dc.data ?? []), ...(dco.data ?? []), ...(dl.data ?? [])].map((r: Row) => [r.id, r])))

    setData({
      propApprovals: propApprovals.data ?? [], readyProps: readyProps.data ?? [],
      approvals: approvals.data ?? [], ready: ready.data ?? [], overdue: overdue.data ?? [],
      paused: paused.data ?? [], upcoming: upcoming.data ?? [], deadlines: deadlines.data ?? [],
      unanswered, dupes: dupes.data ?? [], needsNextStep,
    })
    setLoading(false)
  }, [])

  useEffect(() => { load() }, [load])

  const total = useMemo(() =>
    (data.approvals?.length ?? 0) + (data.propApprovals?.length ?? 0) + (data.ready?.length ?? 0) + (data.readyProps?.length ?? 0) +
    (data.overdue?.length ?? 0) + (data.unanswered?.length ?? 0),
  [data])

  if (loading) {
    return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
  }

  return (
    <div className="p-6 max-w-5xl mx-auto space-y-4">
      <div className="flex items-end justify-between">
        <div>
          <h1 className="text-2xl font-bold text-zinc-100">Founder inbox</h1>
          <p className="text-zinc-400 text-sm mt-1">
            {total === 0 ? 'Nothing needs a decision right now.' : `${total} item${total === 1 ? '' : 's'} need you today.`} Times in {TZ}.
          </p>
        </div>
        <Button variant="ghost" size="sm" onClick={() => { setLoading(true); load() }}><RefreshCw className="w-4 h-4" /> Refresh</Button>
      </div>

      <Section title="Decisions" icon={CheckCircle2} tone="text-indigo-400" count={data.approvals.length + data.propApprovals.length}>
        {data.approvals.map(a => <ApprovalCard key={a.id} approval={a} onDone={load} />)}
        {data.propApprovals.map(a => <ProposalApprovalCard key={a.id} approval={a} onDone={load} />)}
      </Section>

      <Section title="Approved, not sent" icon={Send} tone="text-emerald-400" count={data.ready.length + data.readyProps.length}>
        {data.ready.map(d => <ReadyToSend key={d.id} draft={d} onDone={load} />)}
        {data.readyProps.map(p => <ReadyProposal key={p.id} proposal={p} onDone={load} />)}
      </Section>

      <Section title="Unanswered buyer messages" icon={MessageCircle} tone="text-sky-400" count={data.unanswered.length}>
        {data.unanswered.map(a => (
          <Item key={a.id} title={a.subject || (a.body ?? '').slice(0, 120) || `${a.kind} message`}
            meta={`${a.kind} from ${a.contacts?.full_name ?? 'buyer'} · ${when(a.occurred_at)}`}
            why={a.buyer_signal === 'ambiguous' ? 'Ambiguous reply: outreach is paused until someone reviews it.' : undefined}
            link={recordLink(a)} />
        ))}
      </Section>

      <Section title="Overdue actions" icon={AlarmClock} tone="text-red-400" count={data.overdue.length}>
        {data.overdue.map(f => (
          <Item key={f.id} title={f.action} meta={`Owner ${f.owner} · was due ${when(f.due_at)}`}
            why={f.escalated_at ? `Escalated to Nadia ${when(f.escalated_at)}` : undefined} link={recordLink(f)} />
        ))}
      </Section>

      <Section title="Deals without a next step" icon={MessageSquareWarning} tone="text-amber-400" count={data.needsNextStep.length}>
        {data.needsNextStep.map(d => (
          <Item key={d.id} title={d.title} meta={`${d.stage} · owner ${d.owner ?? 'unassigned'}`}
            why={d.next_action ? `Review date passed (${when(d.next_review_at)})` : 'No next action or waiting reason recorded'}
            link={{ href: `/dashboard/deals?id=${d.id}`, label: 'Open deal' }} />
        ))}
      </Section>

      <Section title="Blocked or paused" icon={PauseCircle} tone="text-zinc-400" count={data.paused.length + data.dupes.length}>
        {data.paused.map(f => (
          <Item key={f.id} title={f.action} meta={`Owner ${f.owner}`} why={f.status_reason} link={recordLink(f)} />
        ))}
        {data.dupes.map(d => <DuplicateCard key={d.id} review={d} records={dupeRecords} onDone={load} />)}
      </Section>

      <Section title="Next 7 days" icon={CalendarClock} tone="text-violet-400" count={data.upcoming.length + data.deadlines.length}>
        {data.deadlines.map(l => (
          <Item key={l.id} title={`Deadline: ${l.title}`} meta={when(l.deadline_at)}
            link={l.deal_id ? { href: `/dashboard/deals?id=${l.deal_id}`, label: 'Open deal' } : null} />
        ))}
        {data.upcoming.map(f => (
          <Item key={f.id} title={f.action} meta={`Owner ${f.owner} · due ${when(f.due_at)}`} link={recordLink(f)} />
        ))}
      </Section>
    </div>
  )
}
