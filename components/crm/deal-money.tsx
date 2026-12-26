'use client'

import { useCallback, useState } from 'react'
import Link from 'next/link'
import { toast } from 'sonner'
import { Loader2 } from 'lucide-react'
import { rpc, useLoad, type Row } from '@/lib/crm-db'
import { CURRENCIES, REPORT_TZ, addMoney, formatMoney, jakartaDate } from '@/lib/commercial'
import { estimateResult } from '@/lib/estimate'
import { cn } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Select, opts, type SelectOption } from '@/components/ui/select'
import { Empty, FormDialog, Labeled, Panel, Spinner, parseAmount, type FormField, type FormSpec } from '@/components/crm/ui'

const WITHHELD: Record<string, string> = { platform_fee: 'Platform fee', bank_fee: 'Bank or transfer fee', tax: 'Withholding tax' }
export const COST_KINDS: SelectOption[] = [
  { value: 'other_direct', label: 'Other direct expense' }, { value: 'contractor', label: 'Contractor' },
  { value: 'platform_fee', label: 'Platform fee, paid separately' }, { value: 'acquisition', label: 'Cost of winning the work' },
]
export const TIME_KINDS: SelectOption[] = [{ value: 'delivery', label: 'Delivery' }, { value: 'sales', label: 'Sales' }, { value: 'coordination', label: 'Coordination' }]
const lower = (s: string) => s.replace(/_/g, ' ')

/** Admin only. Everything here comes from crm.deal_finance(), which refuses other callers. */
export function DealMoney({ deal, handoff }: { deal: Row; handoff: Row | null }) {
  const load = useCallback(() => rpc('deal_finance', { p_deal: deal.id }), [deal.id])
  const { data: f, error, reload } = useLoad(load)
  const [form, setForm] = useState<FormSpec | null>(null)
  if (error && !f) return <Panel title="Money"><Empty>Unavailable: {error}</Empty></Panel>
  if (!f) return <Panel title="Money"><Spinner /></Panel>
  return (
    <div className="space-y-4">
      <Estimate key={f.estimates[0]?.id ?? 'none'} deal={deal} f={f} reload={reload} />
      {f.contract
        ? <Contract f={f} open={setForm} />
        : <NoContract deal={deal} handoff={handoff} open={setForm} />}
      <Effort deal={deal} f={f} open={setForm} />
      <FormDialog spec={form} onClose={() => setForm(null)} onDone={reload} />
    </div>
  )
}

// ── Estimate ─────────────────────────────────────────────────────────────────

const ESTIMATE_FIELDS = [
  ['fee', 'Our fee'], ['platform_fees', 'Platform fees'], ['other_expenses', 'Other direct expenses'], ['delivery_hours', 'Delivery hours'],
  ['sales_hours', 'Sales hours'], ['coordination_hours', 'Coordination hours'], ['hourly_cost', 'Internal cost per founder hour'],
] as const

function Estimate({ deal, f, reload }: { deal: Row; f: Row; reload: () => void }) {
  const last: Row | undefined = f.estimates[0]
  const [editing, setEditing] = useState(false)
  const [busy, setBusy] = useState(false)
  const [v, setV] = useState<Record<string, string>>(() => {
    const currency = last?.currency ?? deal.currency ?? ''
    const own = f.settings?.hourly_currency === currency && f.settings?.hourly_cost != null ? String(f.settings.hourly_cost) : ''
    return {
      currency, payment_terms: last?.payment_terms ?? '', first_payment_on: last?.first_payment_on ?? '', repeat_potential: last?.repeat_potential ?? '', note: '',
      ...Object.fromEntries(ESTIMATE_FIELDS.map(([k]) => [k, last?.[k] != null ? String(last[k]) : ''])),
      fee: last?.fee != null ? String(last.fee) : deal.value_status !== 'unknown' && deal.value != null ? String(deal.value) : '',
      hourly_cost: last?.hourly_cost != null ? String(last.hourly_cost) : own,
    }
  })
  const set = (k: string, x: string) => setV(p => ({ ...p, [k]: x }))
  const parsed = Object.fromEntries(ESTIMATE_FIELDS.map(([k]) => [k, v[k] ? parseAmount(v[k]) : '']))
  const shown = editing ? estimateResult(parsed) : last ? estimateResult(last) : null
  const currency = editing ? v.currency : last?.currency

  const save = async () => {
    const bad = ESTIMATE_FIELDS.find(([k]) => parsed[k] === null)
    if (bad) { toast.error(`${bad[1]} must be a plain number, for example 1250.50`); return }
    if (!v.currency) { toast.error('Choose a currency'); return }
    setBusy(true)
    try {
      await rpc('save_estimate', { p_deal: deal.id, p: { ...v, ...parsed } })
      toast.success('Estimate saved as a new version')
      reload()
    } catch (e) { toast.error((e as Error).message); setBusy(false) }
  }

  const a = f.actuals
  return (
    <Panel title="Should we quote this?" hint="An estimate, not a recorded cost. Every version is kept."
      action={!editing && <Button size="sm" variant="outline" onClick={() => setEditing(true)}>{last ? 'Revise estimate' : 'Add estimate'}</Button>}>
      {editing && (
        <div className="p-4 space-y-3 border-b border-zinc-800">
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3">
            <Labeled label="Currency *"><Select size="sm" aria-label="Currency" value={v.currency} onValueChange={x => set('currency', x)} options={opts(CURRENCIES)} placeholder="Choose…" /></Labeled>
            {ESTIMATE_FIELDS.map(([k, label]) => (
              <Labeled key={k} label={label}><Input className="h-9 text-xs" inputMode="decimal" value={v[k]} onChange={e => set(k, e.target.value)} placeholder="Unknown" /></Labeled>
            ))}
            <Labeled label="First payment expected"><Input className="h-9 text-xs" type="date" value={v.first_payment_on} onChange={e => set('first_payment_on', e.target.value)} /></Labeled>
            <Labeled label="Payment terms"><Input className="h-9 text-xs" value={v.payment_terms} onChange={e => set('payment_terms', e.target.value)} /></Labeled>
            <Labeled label="Repeat potential"><Input className="h-9 text-xs" value={v.repeat_potential} onChange={e => set('repeat_potential', e.target.value)} /></Labeled>
            <Labeled label="What changed"><Input className="h-9 text-xs" value={v.note} onChange={e => set('note', e.target.value)} /></Labeled>
          </div>
          <p className="text-[11px] text-zinc-500">Leave a field empty if it is not known, and enter 0 if there is none. Enter a platform fee here only, not under other expenses.</p>
          <div className="flex gap-2">
            <Button size="sm" onClick={save} disabled={busy}>{busy && <Loader2 className="w-3.5 h-3.5 animate-spin" />} Save version {(last?.revision ?? 0) + 1}</Button>
            <Button size="sm" variant="ghost" onClick={() => setEditing(false)}>Cancel</Button>
          </div>
        </div>
      )}
      {!shown ? <Empty>No estimate yet.</Empty> : (
        <div className="p-4 space-y-3">
          <dl className="grid grid-cols-2 lg:grid-cols-4 gap-4">
            {([
              ['Contribution before our time', formatMoney(shown.contribution, currency)],
              ['Contribution per founder hour', shown.contributionPerHour === null ? 'Unavailable' : formatMoney(shown.contributionPerHour, currency)],
              ['Result after our time', shown.result === null ? 'Unavailable' : formatMoney(shown.result, currency)],
              ['Margin after our time', shown.margin === null ? 'Unavailable' : `${Math.round(shown.margin * 100)}%`],
            ]).map(([label, value]) => (
              <div key={label}><dt className="text-xs text-zinc-400">{label}</dt><dd className={cn('text-sm font-semibold tabular-nums mt-0.5', value.startsWith('-') ? 'text-red-400' : 'text-zinc-100')}>{value}</dd></div>
            ))}
          </dl>
          {shown.missing.length > 0 && <p className="text-xs text-amber-300">Missing: {shown.missing.join(', ')}.</p>}
          {last && !editing && (
            <p className="text-xs text-zinc-500">
              Version {last.revision} by {last.created_by}. Fee {formatMoney(last.fee, last.currency)}, {shown.hours ?? '?'} hours
              {last.payment_terms && `, terms: ${last.payment_terms}`}{last.first_payment_on && `, first payment ${last.first_payment_on}`}
              {last.repeat_potential && `, repeat potential: ${last.repeat_potential}`}.
            </p>
          )}
        </div>
      )}
      {f.contract && last && !editing && (
        <div className="border-t border-zinc-800 overflow-x-auto">
          <table className="w-full text-xs">
            <thead className="text-zinc-400"><tr>{['Estimate against actual', `Estimate v${f.estimates[f.estimates.length - 1].revision} (first)`, `Estimate v${last.revision}`, 'Actual so far'].map(h => <th key={h} scope="col" className="text-left font-medium px-4 py-2">{h}</th>)}</tr></thead>
            <tbody className="divide-y divide-zinc-800 text-zinc-300">
              {([
                ['Fee', (e: Row) => formatMoney(e.fee, e.currency), formatMoney(a.total, a.currency)],
                ['Direct costs', (e: Row) => formatMoney(estimateResult(e).expenses, e.currency), `${formatMoney(a.direct_costs, a.currency)}${a.costs_complete ? '' : ' recorded, not complete'}`],
                ['Contribution', (e: Row) => formatMoney(estimateResult(e).contribution, e.currency), a.contribution === null ? 'Unknown until costs are complete' : formatMoney(a.contribution, a.currency)],
                ['Hours', (e: Row) => String(estimateResult(e).hours ?? '—'), [a.delivery_hours, a.sales_hours, a.coordination_hours].every((h: unknown) => h === null) ? 'None logged' : String([a.delivery_hours, a.sales_hours, a.coordination_hours].reduce((s: number, h: number | null) => s + Number(h ?? 0), 0))],
              ] as [string, (e: Row) => string, string][]).map(([label, est, actual]) => (
                <tr key={label}><th scope="row" className="text-left font-medium px-4 py-2 text-zinc-400">{label}</th>
                  <td className="px-4 py-2">{est(f.estimates[f.estimates.length - 1])}</td><td className="px-4 py-2">{est(last)}</td><td className="px-4 py-2">{actual}</td></tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Panel>
  )
}

// ── Contract and payments ────────────────────────────────────────────────────

function NoContract({ deal, handoff, open }: { deal: Row; handoff: Row | null; open: (s: FormSpec) => void }) {
  if (deal.stage !== 'Won') return <Panel title="Contract and payments"><Empty>Available once the deal is won. Winning alone does not record any money.</Empty></Panel>
  const suggestions = (handoff?.milestones ?? []).map((m: Row) => [m.name ?? m.title, m.amount, m.date ?? m.due].filter(Boolean).join(' ')).filter(Boolean)
  const today = jakartaDate()
  const spec: FormSpec = {
    title: 'Record the signed order', submit: 'Record order', done: 'Order recorded',
    note: <>ScaleJade&apos;s own fee, excluding VAT. For a partner job, leave out the partner&apos;s contract with their client.
      {suggestions.length > 0 && <> Milestones in the handoff, for reference: {suggestions.join('; ')}.</>}</>,
    fields: [
      { key: 'amount', label: 'Amount', type: 'number', required: true, initial: deal.value != null && deal.value_status === 'agreed' ? String(deal.value) : '' },
      { key: 'currency', label: 'Currency', type: 'select', required: true, options: opts(CURRENCIES), initial: deal.currency ?? '' },
      { key: 'signed_on', label: 'Signed on', type: 'date', required: true, initial: today },
      { key: 'reference', label: 'Order or agreement reference', required: true },
      { key: 'deposit', label: 'Deposit', type: 'number', hint: 'Leave empty if there is one payment' },
      { key: 'deposit_on', label: 'Deposit expected on', type: 'date', when: v => !!v.deposit, required: true },
      { key: 'final_on', label: 'Final payment expected on', type: 'date', hint: 'Leave empty to add the payment plan later' },
      { key: 'notes', label: 'Notes', type: 'textarea' },
    ],
    run: async v => {
      const rest = addMoney(Number(v.amount), -Number(v.deposit || 0))
      if (v.deposit && rest < 0) throw new Error('The deposit is larger than the contract')
      const milestones = [
        ...(v.deposit ? [{ title: 'Deposit', amount: v.deposit, expected_on: v.deposit_on }] : []),
        ...(v.final_on && rest > 0 ? [{ title: v.deposit ? 'Final payment' : 'Full payment', amount: String(rest), expected_on: v.final_on }] : []),
      ]
      await rpc('create_contract', { p_deal: deal.id, p: { title: deal.title, amount: v.amount, currency: v.currency, signed_on: v.signed_on, reference: v.reference, notes: v.notes, milestones } })
    },
  }
  return (
    <Panel title="Contract and payments" action={<Button size="sm" onClick={() => open(spec)}>Record order</Button>}>
      <Empty>No order recorded for this win, so it is in no financial total yet.</Empty>
    </Panel>
  )
}

function Table({ head, children, empty }: { head: string[]; children: React.ReactNode[]; empty: string }) {
  if (!children.length) return <Empty>{empty}</Empty>
  return (
    <div className="overflow-x-auto">
      <table className="w-full text-xs">
        <thead className="text-zinc-400"><tr>{head.map((h, i) => <th key={i} scope="col" className="text-left font-medium px-4 py-2 whitespace-nowrap">{h || <span className="sr-only">Actions</span>}</th>)}</tr></thead>
        <tbody className="divide-y divide-zinc-800 text-zinc-300">{children}</tbody>
      </table>
    </div>
  )
}
const Td = ({ children, className }: { children?: React.ReactNode; className?: string }) => <td className={cn('px-4 py-2 align-top', className)}>{children}</td>
const Act = ({ onClick, children }: { onClick: () => void; children: React.ReactNode }) => <button onClick={onClick} className="text-xs text-indigo-400 hover:underline mr-3 whitespace-nowrap">{children}</button>
const Heading = ({ children, action }: { children: React.ReactNode; action?: React.ReactNode }) => (
  <div className="flex items-center justify-between gap-3 px-4 pt-4"><h3 className="text-xs font-semibold text-zinc-200">{children}</h3>{action}</div>
)

function Contract({ f, open }: { f: Row; open: (s: FormSpec) => void }) {
  const k: Row = f.contract
  const cur: string = k.currency
  const m = (n: unknown) => formatMoney(n as number, cur)
  const today = jakartaDate()
  const sum = (rows: Row[], key: string) => rows.reduce((t, r) => addMoney(t, Number(r[key])), 0)
  const issued: Row[] = f.invoices.filter((i: Row) => i.status === 'issued')
  const owing = issued.filter(i => Number(i.outstanding) > 0)
  const received: Row[] = f.receipts.filter((r: Row) => r.kind === 'receipt')
  const cash = received.reduce((t, r) => addMoney(t, Number(r.amount)), 0) - f.receipts.filter((r: Row) => r.kind === 'refund').reduce((t: number, r: Row) => addMoney(t, Number(r.amount)), 0)
  const owingOptions = owing.map(i => ({ value: i.id as string, label: i.number as string, hint: `${m(i.outstanding)} unpaid` }))
  const date = (key: string, label: string): FormField => ({ key, label, type: 'date', required: true, initial: today })
  const amount = (label = `Amount (${cur})`, initial = ''): FormField => ({ key: 'amount', label, type: 'number', required: true, initial })

  const addMilestone = () => open({
    title: 'Add an expected payment', submit: 'Add', fields: [{ key: 'title', label: 'What is it for?', required: true }, amount(), date('expected_on', 'Expected on')],
    run: v => rpc('add_milestone', { p_contract: k.id, p: v }),
  })
  const moveMilestone = (x: Row) => open({
    title: `Move “${x.title}”`, submit: 'Save', fields: [{ ...date('expected_on', 'Expected on'), initial: x.expected_on }],
    run: v => rpc('update_milestone', { p_milestone: x.id, p: v }),
  })
  const cancelMilestone = (x: Row) => open({
    title: `Remove “${x.title}”?`, submit: 'Remove', note: 'It leaves the payment plan. The change stays in the history.', fields: [],
    run: () => rpc('update_milestone', { p_milestone: x.id, p: { cancel: true } }),
  })
  const invoice = (x?: Row) => open({
    title: 'Create an invoice record', submit: 'Save invoice', note: 'This records an invoice you send yourself. Nothing is sent from here.',
    fields: [
      { key: 'number', label: 'Invoice number', required: true }, amount(undefined, x ? String(x.unbilled) : ''),
      { key: 'milestone_id', label: 'For payment', type: 'select', initial: x?.id ?? '', options: [{ value: '', label: 'No specific payment' }, ...f.milestones.map((y: Row) => ({ value: y.id, label: y.title, hint: m(y.amount) }))] },
      { key: 'status', label: 'Status', type: 'select', initial: 'issued', options: [{ value: 'issued', label: 'Issued' }, { value: 'draft', label: 'Draft' }] },
      { ...date('issued_on', 'Issued on'), when: v => v.status === 'issued' }, { key: 'due_on', label: 'Due on', type: 'date', required: true, when: v => v.status === 'issued' },
    ],
    run: v => rpc('create_invoice', { p_contract: k.id, p: { ...v, currency: cur } }),
  })
  const issue = (i: Row) => open({
    title: `Mark ${i.number} as issued`, submit: 'Mark as issued', fields: [date('issued_on', 'Issued on'), { key: 'due_on', label: 'Due on', type: 'date', required: true }],
    run: v => rpc('update_invoice', { p_invoice: i.id, p: { ...v, status: 'issued' } }),
  })
  const discard = (i: Row) => open({
    title: `Discard draft ${i.number}?`, submit: 'Discard draft', note: 'The draft is hidden and its number stays used.', fields: [],
    run: () => rpc('update_invoice', { p_invoice: i.id, p: { status: 'discarded' } }),
  })
  const credit = (i: Row) => open({
    title: `Credit ${i.number}`, submit: 'Record credit', note: `Reduces what the customer owes. ${m(i.outstanding)} is unpaid.`,
    fields: [amount(), date('credited_on', 'Credit date'), { key: 'reference', label: 'Credit note reference', required: true }, { key: 'reason', label: 'Reason', required: true }],
    run: (v, request_id) => rpc('credit_invoice', { p_invoice: i.id, p: { ...v, request_id } }),
  })
  const receipt = () => open({
    title: 'Record a payment received', submit: 'Record payment', done: 'Payment recorded',
    fields: [
      amount(`Amount that arrived (${cur})`), date('settled_on', 'Settled on'),
      { key: 'settlement_account', label: 'Received in', required: true, hint: 'Bank or marketplace account' },
      { key: 'settlement_reference', label: 'Bank or payout reference', required: true, hint: 'The same reference can only be recorded once' },
      { key: 'withheld_amount', label: 'Withheld before it reached us', type: 'number', hint: 'A platform fee, bank fee or tax. Not entered again as a cost.' },
      { key: 'withheld_kind', label: 'What was withheld', type: 'select', options: Object.entries(WITHHELD).map(([value, label]) => ({ value, label })), when: v => !!v.withheld_amount, required: true },
      { key: 'invoice_id', label: 'Pays invoice', type: 'select', initial: owing[0]?.id ?? '', options: [{ value: '', label: 'None yet (advance deposit)' }, ...owingOptions] },
      { key: 'applied', label: 'Amount applied to the invoice', type: 'number', hint: 'Leave empty to apply as much as possible', when: v => !!v.invoice_id },
    ],
    run: async ({ invoice_id, applied, ...v }, request_id) => {
      // The database ignores an identical repeat, so say so instead of reporting a second payment.
      if (f.receipts.some((r: Row) => r.settlement_account === v.settlement_account && r.settlement_reference === v.settlement_reference)) {
        throw new Error(`${v.settlement_reference} is already recorded for ${v.settlement_account}`)
      }
      const gross = addMoney(Number(v.amount), Number(v.withheld_amount || 0))
      const most = Math.min(gross, Number(owing.find(i => i.id === invoice_id)?.outstanding ?? 0))
      return rpc('record_receipt', { p_contract: k.id, p: { ...v, currency: cur, allocations: invoice_id ? [{ invoice_id, amount: applied || String(most), request_id }] : [] } })
    },
  })
  const allocate = (r: Row) => open({
    title: 'Apply a deposit to an invoice', submit: 'Apply', note: `${m(r.unapplied)} is left on ${r.settlement_reference}. This does not count as new cash.`,
    fields: [{ key: 'invoice_id', label: 'Invoice', type: 'select', required: true, options: owingOptions, initial: owing[0]?.id ?? '' },
      amount(undefined, String(Math.min(Number(r.unapplied), Number(owing[0]?.outstanding ?? r.unapplied))))],
    run: (v, request_id) => rpc('allocate_receipt', { p_receipt: r.id, p: { ...v, request_id } }),
  })
  const unapply = (r: Row) => {
    const applied = new Map<string, { number: string; amount: number }>()
    for (const a of r.allocations as Row[]) applied.set(a.invoice_id, { number: a.number, amount: addMoney(applied.get(a.invoice_id)?.amount ?? 0, Number(a.amount)) })
    const options = [...applied].filter(([, a]) => a.amount > 0)
    open({
      title: 'Take a payment off an invoice', submit: 'Reverse', note: 'Adds a reversing entry. The original stays in the history.',
      fields: [{ key: 'invoice_id', label: 'Invoice', type: 'select', required: true, initial: options[0]?.[0] ?? '', options: options.map(([id, a]) => ({ value: id, label: a.number, hint: m(a.amount) })) },
        amount(undefined, String(options[0]?.[1].amount ?? '')), { key: 'reason', label: 'Reason', required: true, wide: true }],
      run: (v, request_id) => rpc('allocate_receipt', { p_receipt: r.id, p: { ...v, amount: `-${v.amount}`, request_id } }),
    })
  }
  const refund = (r: Row) => open({
    title: 'Record a refund', submit: 'Record refund', note: `Paid back from ${r.settlement_account}. Take the payment off its invoice first if it is applied.`,
    fields: [amount(), date('settled_on', 'Paid back on'), { key: 'settlement_reference', label: 'Bank reference', required: true }, { key: 'reason', label: 'Reason' }],
    run: v => rpc('refund_receipt', { p_receipt: r.id, p: v }),
  })
  const earn = () => open({
    title: 'Confirm earned revenue', submit: 'Confirm', done: 'Earned revenue confirmed',
    note: 'Only for work that is complete. A signature, invoice or deposit is not enough. By confirming, you take responsibility for this amount.',
    fields: [amount(), date('earned_on', 'Work completed on'), { key: 'evidence', label: 'Evidence', required: true, wide: true, hint: 'For example the signed acceptance or the delivery report, and where it is kept' },
      { key: 'revenue_type', label: 'Type', type: 'select', initial: 'services', options: [{ value: 'services', label: 'Services' }, { value: 'product', label: 'Product (not in the target)' }] }],
    run: (v, request_id) => rpc('confirm_earned', { p_contract: k.id, p: { ...v, request_id } }),
  })
  const correctEarned = (e: Row) => open({
    title: 'Reduce a confirmed amount', submit: 'Record correction', note: `Corrects ${m(e.amount)} confirmed on ${e.earned_on}. Both entries are kept.`,
    fields: [amount('Reduce by'), date('earned_on', 'Correction date'), { key: 'evidence', label: 'Why?', required: true, wide: true }],
    run: (v, request_id) => rpc('confirm_earned', { p_contract: k.id, p: { ...v, amount: `-${v.amount}`, corrects_id: e.id, request_id } }),
  })
  const adjust = () => open({
    title: 'Change the contract amount', submit: 'Record change', note: 'For an approved change with a document behind it. Use a minus sign for a reduction.',
    fields: [amount('Change in amount'), date('effective_on', 'Effective on'), { key: 'reference', label: 'Change order reference', required: true }, { key: 'reason', label: 'Reason', required: true }],
    run: (v, request_id) => rpc('adjust_contract', { p_contract: k.id, p: { ...v, request_id } }),
  })

  const overdue = (d: string) => d < today
  return (
    <Panel title="Contract and payments" hint={`Amounts in ${cur}, excluding VAT. Dates in ${REPORT_TZ}.`}
      action={<div className="flex flex-wrap gap-2">
        <Button size="sm" onClick={receipt}>Record payment</Button>
        <Button size="sm" variant="outline" onClick={() => invoice()}>Add invoice</Button>
        <Button size="sm" variant="outline" onClick={earn}>Confirm earned</Button>
      </div>}>
      {f.needs_reconciliation && <p className="px-4 py-2 text-xs text-amber-300 border-b border-zinc-800">This deal is no longer marked Won. Its financial records are kept: check whether the contract, invoices and payments still stand.</p>}
      <dl className="grid grid-cols-2 lg:grid-cols-3 gap-4 p-4">
        {([
          ['Signed', m(k.total)], ['Invoiced, less credits', m(sum(issued, 'net'))], ['Outstanding', m(sum(issued, 'outstanding'))],
          ['Cash received, less refunds', m(cash)], ['Deposits not applied', m(sum(received, 'unapplied'))], ['Earned', m(sum(f.earned, 'amount'))],
        ]).map(([label, value]) => <div key={label}><dt className="text-xs text-zinc-400">{label}</dt><dd className="text-sm font-semibold text-zinc-100 tabular-nums mt-0.5">{value}</dd></div>)}
      </dl>
      <p className="px-4 pb-3 text-xs text-zinc-500">
        {k.reference}, signed {k.signed_on}. {f.adjustments.map((a: Row) => `${a.effective_on}: ${m(a.amount)} (${a.reference}, ${a.reason}).`).join(' ')} <Act onClick={adjust}>Change amount</Act>
      </p>

      <div className="border-t border-zinc-800"><Heading action={<Act onClick={addMilestone}>Add</Act>}>Expected payments</Heading>
        <Table head={['Payment', 'Expected', 'Amount', 'Not invoiced', '']} empty="No payment plan yet.">
          {f.milestones.map((x: Row) => (
            <tr key={x.id}><Td>{x.title}</Td><Td className={cn('whitespace-nowrap', overdue(x.expected_on) && Number(x.unbilled) > 0 && 'text-red-400')}>{x.expected_on}{overdue(x.expected_on) && Number(x.unbilled) > 0 && ' · overdue'}</Td>
              <Td>{m(x.amount)}</Td><Td>{m(x.unbilled)}</Td><Td>{Number(x.unbilled) > 0 && <><Act onClick={() => invoice(x)}>Invoice</Act><Act onClick={() => moveMilestone(x)}>Move</Act></>}{Number(x.unbilled) === Number(x.amount) && <Act onClick={() => cancelMilestone(x)}>Remove</Act>}</Td></tr>
          ))}
        </Table>
      </div>
      <div className="border-t border-zinc-800"><Heading>Invoices</Heading>
        <Table head={['Number', 'Issued', 'Due', 'Amount', 'Credited', 'Paid', 'Outstanding', '']} empty="No invoices yet.">
          {f.invoices.map((i: Row) => (
            <tr key={i.id}><Td>{i.number}{i.status === 'draft' && <span className="text-zinc-500"> · draft</span>}</Td><Td className="whitespace-nowrap">{i.issued_on ?? '—'}</Td>
              <Td className={cn('whitespace-nowrap', i.overdue && 'text-red-400')}>{i.due_on ?? '—'}{i.overdue && ' · overdue'}</Td><Td>{m(i.amount)}</Td><Td>{m(sum(i.credits, 'amount'))}</Td><Td>{m(i.applied)}</Td>
              <Td>{i.status === 'issued' ? m(i.outstanding) : '—'}</Td>
              <Td>{i.status === 'draft' ? <><Act onClick={() => issue(i)}>Mark issued</Act><Act onClick={() => discard(i)}>Discard</Act></> : Number(i.outstanding) > 0 && <Act onClick={() => credit(i)}>Credit</Act>}</Td></tr>
          ))}
        </Table>
      </div>
      <div className="border-t border-zinc-800"><Heading>Payments</Heading>
        <Table head={['Reference', 'Settled', 'Received', 'Withheld', 'Not applied', '']} empty="No payments yet.">
          {f.receipts.map((r: Row) => (
            <tr key={r.id}><Td>{r.settlement_reference}<span className="block text-zinc-500">{r.settlement_account}{r.kind === 'refund' && ' · refund'}</span></Td><Td className="whitespace-nowrap">{r.settled_on}</Td>
              <Td>{r.kind === 'refund' ? `−${m(r.amount)}` : m(r.amount)}</Td><Td>{Number(r.withheld_amount) > 0 ? <>{m(r.withheld_amount)}<span className="block text-zinc-500">{WITHHELD[r.withheld_kind]}</span></> : '—'}</Td>
              <Td>{r.kind === 'receipt' ? m(r.unapplied) : '—'}</Td>
              <Td>{r.kind === 'receipt' && <>{Number(r.unapplied) > 0 && owing.length > 0 && <Act onClick={() => allocate(r)}>Apply</Act>}{sum(r.allocations, 'amount') > 0 && <Act onClick={() => unapply(r)}>Take off invoice</Act>}<Act onClick={() => refund(r)}>Refund</Act></>}</Td></tr>
          ))}
        </Table>
      </div>
      <div className="border-t border-zinc-800"><Heading>Earned revenue</Heading>
        <Table head={['Date', 'Amount', 'Evidence', 'Confirmed by', '']} empty="Nothing confirmed as earned yet.">
          {f.earned.map((e: Row) => (
            <tr key={e.id}><Td className="whitespace-nowrap">{e.earned_on}</Td><Td>{m(e.amount)}{e.revenue_type === 'product' && <span className="block text-zinc-500">product</span>}</Td><Td>{e.evidence}</Td><Td>{e.confirmed_by}</Td>
              <Td>{Number(e.amount) > 0 && <Act onClick={() => correctEarned(e)}>Correct</Act>}</Td></tr>
          ))}
        </Table>
      </div>
      <details className="border-t border-zinc-800">
        <summary className="px-4 py-3 text-xs text-zinc-400 cursor-pointer">History ({f.audit.length})</summary>
        <ul className="px-4 pb-4 space-y-1 text-xs text-zinc-400">
          {f.audit.map((a: Row) => <li key={a.id}>{new Date(a.occurred_at).toLocaleString('en-GB', { timeZone: REPORT_TZ, dateStyle: 'medium', timeStyle: 'short' })} · {a.actor} · {lower(a.action)}{a.details?.amount != null && ` ${m(a.details.amount)}`}</li>)}
        </ul>
      </details>
      <p className="px-4 pb-4 text-xs text-zinc-500">Exchange rates are recorded in <Link href="/dashboard/finance" className="text-indigo-400 hover:underline">Finance</Link>.</p>
    </Panel>
  )
}

// ── Costs and hours ──────────────────────────────────────────────────────────

export const costSpec = (target: { deal_id?: string; lead_id?: string }, currency: string, kind = 'other_direct'): FormSpec => ({
  title: 'Add a cost', submit: 'Add cost', note: 'A fee withheld from a payment is already counted there. Do not enter it here too.',
  fields: [
    { key: 'kind', label: 'Kind', type: 'select', required: true, initial: kind, options: target.lead_id ? COST_KINDS.filter(k => k.value === 'acquisition') : COST_KINDS },
    { key: 'incurred_on', label: 'Date', type: 'date', required: true, initial: jakartaDate() },
    { key: 'amount', label: 'Amount', type: 'number', required: true }, { key: 'currency', label: 'Currency', type: 'select', required: true, options: opts(CURRENCIES), initial: currency },
    { key: 'description', label: 'What was it for?', required: true, wide: true },
  ],
  run: (v, request_id) => rpc('add_cost', { p: { ...v, ...target, request_id } }),
})
export const timeSpec = (target: { deal_id?: string; lead_id?: string }, founders: Row[], kind = 'delivery'): FormSpec => ({
  title: 'Log hours', submit: 'Log hours', note: founders.length ? undefined : 'Add the founders in Capacity first.',
  fields: [
    { key: 'founder_id', label: 'Founder', type: 'select', required: true, options: founders.map(x => ({ value: x.id, label: x.name })) },
    { key: 'kind', label: 'Kind', type: 'select', required: true, initial: kind, options: target.lead_id ? TIME_KINDS.filter(k => k.value === 'sales') : TIME_KINDS },
    { key: 'hours', label: 'Hours', type: 'number', required: true }, { key: 'worked_on', label: 'Date', type: 'date', required: true, initial: jakartaDate() },
    { key: 'note', label: 'Note', wide: true },
  ],
  run: (v, request_id) => rpc('add_time', { p: { ...v, ...target, request_id } }),
})

function Effort({ deal, f, open }: { deal: Row; f: Row; open: (s: FormSpec) => void }) {
  const today = jakartaDate()
  const reduceCost = (c: Row) => open({
    title: 'Reduce a cost', submit: 'Record correction', note: `Corrects ${formatMoney(c.amount, c.currency)}, ${c.description}. Both entries are kept.`,
    fields: [{ key: 'amount', label: `Reduce by (${c.currency})`, type: 'number', required: true }, { key: 'incurred_on', label: 'Date', type: 'date', required: true, initial: today }, { key: 'description', label: 'Why?', required: true, wide: true }],
    run: (v, request_id) => rpc('add_cost', { p: { ...v, amount: `-${v.amount}`, corrects_id: c.id, request_id } }),
  })
  const reduceTime = (t: Row) => open({
    title: 'Reduce logged hours', submit: 'Record correction', note: `Corrects ${t.hours} hours by ${t.founder}. Both entries are kept.`,
    fields: [{ key: 'hours', label: 'Reduce by (hours)', type: 'number', required: true }, { key: 'worked_on', label: 'Date', type: 'date', required: true, initial: today }, { key: 'note', label: 'Why?', required: true, wide: true }],
    run: (v, request_id) => rpc('add_time', { p: { ...v, hours: `-${v.hours}`, corrects_id: t.id, request_id } }),
  })
  const complete = !!f.contract?.costs_confirmed_at
  const confirmCosts = () => open({
    title: complete ? 'Mark costs as incomplete?' : 'Are all direct costs recorded?', submit: complete ? 'Mark incomplete' : 'Yes, all recorded', fields: [],
    note: complete ? 'Contribution becomes unknown again until you confirm the costs.' : 'Contribution is shown as unknown until you confirm this.',
    run: () => rpc('confirm_costs', { p_contract: f.contract.id, p_complete: !complete }),
  })
  const label = (options: SelectOption[], value: string) => options.find(o => o.value === value)?.label ?? value
  return (
    <Panel title="Costs and hours" hint="What this work really cost, including the cost of winning it."
      action={<div className="flex gap-2">
        <Button size="sm" variant="outline" onClick={() => open(costSpec({ deal_id: deal.id }, f.contract?.currency ?? deal.currency ?? '', deal.stage === 'Won' ? 'other_direct' : 'acquisition'))}>Add cost</Button>
        <Button size="sm" variant="outline" onClick={() => open(timeSpec({ deal_id: deal.id }, f.founders, deal.stage === 'Won' ? 'delivery' : 'sales'))}>Log hours</Button>
      </div>}>
      <Table head={['Date', 'Cost', 'Amount', '']} empty="No costs recorded.">
        {f.costs.map((c: Row) => <tr key={c.id}><Td className="whitespace-nowrap">{c.incurred_on}</Td><Td>{c.description}<span className="block text-zinc-500">{label(COST_KINDS, c.kind)}</span></Td><Td>{formatMoney(c.amount, c.currency)}</Td><Td>{Number(c.amount) > 0 && <Act onClick={() => reduceCost(c)}>Correct</Act>}</Td></tr>)}
      </Table>
      <div className="border-t border-zinc-800">
        <Table head={['Date', 'Founder', 'Hours', '']} empty="No hours logged.">
          {f.time.map((t: Row) => <tr key={t.id}><Td className="whitespace-nowrap">{t.worked_on}</Td><Td>{t.founder}<span className="block text-zinc-500">{label(TIME_KINDS, t.kind)}{t.note && ` · ${t.note}`}</span></Td><Td>{t.hours}</Td><Td>{Number(t.hours) > 0 && <Act onClick={() => reduceTime(t)}>Correct</Act>}</Td></tr>)}
        </Table>
      </div>
      {f.contract && (
        <p className="px-4 py-3 border-t border-zinc-800 text-xs text-zinc-400">
          {complete ? `All direct costs confirmed. Contribution: ${formatMoney(f.actuals.contribution, f.actuals.currency)}. ` : 'Contribution is unknown until all direct costs are confirmed. '}
          {complete && f.actuals.contribution === null && 'A cost in another currency keeps the contribution unknown. '}
          <Act onClick={confirmCosts}>{complete ? 'Mark incomplete' : 'Confirm costs'}</Act>
        </p>
      )}
    </Panel>
  )
}
