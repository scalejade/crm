import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm, USERS } from './db.mjs'

let crm
before(async () => { crm = await openCrm() })
const summary = year => crm.call('admin', 'finance_summary', year)
const uuid = () => crypto.randomUUID()

test('Rp100m order, Rp50m invoice, Rp30m received, Rp20m earned', async () => {
  const c = await openCrm()                                                // its own database: totals are exact
  await c.call('admin', 'save_annual_goal', 2026, 1_000_000_000, 'IDR')
  const { contract, deal } = await c.won({ amount: 100_000_000, currency: 'IDR',
    milestones: [{ title: 'Start', amount: 50_000_000, expected_on: '2026-04-01' }, { title: 'End', amount: 50_000_000, expected_on: '2099-01-01' }] })
  const state = async () => {
    const s = await c.call('admin', 'finance_summary', 2026)
    return Object.fromEntries(['signed_orders', 'invoiced', 'cash_collected', 'outstanding', 'expected_collections', 'unapplied_deposits', 'earned']
      .map(k => [k, s[k].total]).concat([['remaining', s.target.remaining], ['overdue', s.expected_collections.overdue.length]]))
  }
  assert.deepEqual(await state(), { signed_orders: 1e8, invoiced: 0, cash_collected: 0, outstanding: 0, expected_collections: 1e8, unapplied_deposits: 0, earned: 0, remaining: 1e9, overdue: 1 })

  const m = (await c.call('admin', 'deal_finance', deal.id)).milestones[0]
  const draft = await c.call('admin', 'create_invoice', contract.id, { number: 'INV-1', amount: 50_000_000, milestone_id: m.id })
  assert.equal((await state()).invoiced, 0, 'a draft is in no total')
  await c.call('admin', 'update_invoice', draft.id, { status: 'issued', issued_on: '2026-04-01', due_on: '2026-05-01' })
  const receipt = { amount: 30_000_000, currency: 'IDR', settled_on: '2026-04-20', settlement_account: 'Bank', settlement_reference: 'TRX-1',
    allocations: [{ invoice_id: draft.id, amount: 30_000_000 }] }
  const first = await c.call('admin', 'record_receipt', contract.id, receipt)
  await c.call('admin', 'confirm_earned', contract.id, { amount: 20_000_000, earned_on: '2026-04-30', evidence: 'Signed acceptance', request_id: uuid() })

  const expected = { signed_orders: 1e8, invoiced: 5e7, cash_collected: 3e7, outstanding: 2e7, expected_collections: 7e7, unapplied_deposits: 0, earned: 2e7, remaining: 9.8e8, overdue: 1 }
  assert.deepEqual(await state(), expected)
  assert.equal((await c.call('admin', 'record_receipt', contract.id, receipt)).id, first.id)
  assert.deepEqual(await state(), expected, 'a replayed receipt changes nothing')
  await assert.rejects(c.call('admin', 'record_receipt', contract.id, { ...receipt, amount: 1 }), /different details/)
})

test('a win alone creates no financial entries', async () => {
  const deal = await crm.deal({ stage: 'Won', value: 900, currency: 'SGD', value_status: 'agreed' })
  const s = await summary(2026)
  assert.equal(s.signed_orders.records.filter(r => r.deal_id === deal.id).length, 0)
  assert.ok(s.won_without_contract.some(d => d.deal_id === deal.id))
  const open = await crm.deal()
  await assert.rejects(crm.call('admin', 'create_contract', open.id, { amount: 1, currency: 'SGD', signed_on: '2026-01-01', reference: 'x' }), /mark the deal Won/)
})

test('deposits, partial payments, withheld fees, credits, refunds and reversals', async () => {
  const { contract, deal } = await crm.won({ amount: 1000, currency: 'USD', reference: 'PO-2' })
  const fin = () => crm.call('admin', 'deal_finance', deal.id)
  // A US$500 payment with a US$50 marketplace fee arrives before any invoice.
  const deposit = await crm.call('admin', 'record_receipt', contract.id, { amount: 450, withheld_amount: 50, withheld_kind: 'platform_fee', currency: 'USD',
    settled_on: '2026-03-05', settlement_account: 'Market', settlement_reference: 'M-1' })
  let f = await fin()
  assert.equal(f.receipts[0].unapplied, 500)
  assert.equal(f.earned.length, 0, 'a deposit is not earned revenue')

  const issue = (number, amount) => crm.call('admin', 'create_invoice', contract.id, { number, amount, status: 'issued', issued_on: '2026-03-06', due_on: '2026-03-20' })
  const inv = await issue('A-1', 600)
  await assert.rejects(issue('A-2', 500), /exceed the contract amount/)
  await assert.rejects(crm.call('admin', 'create_invoice', contract.id, { number: 'A-3', amount: 1, currency: 'SGD' }), /contract currency/)
  const allocate = (amount, extra = {}) => crm.call('admin', 'allocate_receipt', deposit.id, { invoice_id: inv.id, amount, request_id: uuid(), ...extra })
  const cash = async () => (await summary(2026)).cash_collected.records.filter(r => r.deal_id === deal.id).reduce((a, r) => a + r.amount, 0)
  const before = await cash()
  const request_id = uuid()
  await allocate(500, { request_id }); await allocate(500, { request_id })   // double click
  assert.equal(await cash(), before, 'allocating creates no cash')
  assert.equal(before, 450)
  await assert.rejects(allocate(1), /left to apply/)
  await assert.rejects(crm.call('admin', 'record_receipt', contract.id, { amount: 200, currency: 'USD', settled_on: '2026-03-07', settlement_account: 'Market',
    settlement_reference: 'M-2', allocations: [{ invoice_id: inv.id, amount: 200 }] }), /still owes/)
  assert.equal((await fin()).receipts.length, 1, 'a refused allocation rolls the receipt back')

  await assert.rejects(crm.call('admin', 'credit_invoice', inv.id, { amount: 200, credited_on: '2026-03-10', reference: 'C-1', reason: 'x' }), /unpaid balance/)
  await crm.call('admin', 'credit_invoice', inv.id, { amount: 100, credited_on: '2026-03-10', reference: 'C-1', reason: 'Scope reduced', request_id: uuid() })
  await assert.rejects(crm.call('admin', 'refund_receipt', deposit.id, { amount: 100, settled_on: '2026-03-12', settlement_reference: 'R-1' }), /reverse the allocation/)
  await allocate(-100, { reason: 'Refund due' })
  await crm.call('admin', 'refund_receipt', deposit.id, { amount: 100, settled_on: '2026-03-12', settlement_reference: 'R-1' })
  f = await fin()
  assert.deepEqual([f.invoices[0].net, f.invoices[0].applied, f.invoices[0].outstanding, f.receipts[0].unapplied], [500, 400, 100, 0])
  assert.equal(await cash(), 350)

  // The withheld fee is a direct cost once; contribution waits until costs are confirmed.
  assert.deepEqual([f.actuals.direct_costs, f.actuals.contribution], [50, null])
  await crm.call('admin', 'confirm_costs', contract.id, true)
  assert.equal((await fin()).actuals.contribution, 950)
})

test('an invoice without a milestone never counts twice in expected collections', async () => {
  const { contract, deal } = await crm.won({ amount: 300, currency: 'EUR', reference: 'PO-3',
    milestones: [{ title: 'a', amount: 100, expected_on: '2026-05-01' }, { title: 'b', amount: 200, expected_on: '2026-06-01' }] })
  await crm.call('admin', 'create_invoice', contract.id, { number: 'B-1', amount: 150, status: 'issued', issued_on: '2026-05-01', due_on: '2026-05-15' })
  const f = await crm.call('admin', 'deal_finance', deal.id)
  assert.deepEqual(f.milestones.map(m => m.unbilled), [0, 150])
  const s = await summary(2026)
  assert.equal(s.expected_collections.by_currency.EUR, 300)
  assert.equal(s.unscheduled.by_currency.EUR, undefined)
})

test('a foreign receipt without a rate stays visible and marks the rollup incomplete', async () => {
  const c = await openCrm()
  const { contract, deal } = await c.won({ amount: 200, currency: 'SGD' })
  const r = await c.call('admin', 'record_receipt', contract.id, { amount: 200, currency: 'SGD', settled_on: '2026-03-09', settlement_account: 'Bank', settlement_reference: 'S-1' })
  let cash = (await c.call('admin', 'finance_summary', 2026)).cash_collected
  assert.deepEqual([cash.by_currency.SGD, cash.total, cash.complete, cash.missing.length], [200, 0, false, 1])

  const convert = rate => c.call('admin', 'record_conversion', { items: [{ entity: 'receipt', id: r.id }], from_currency: 'SGD', to_currency: 'IDR', rate,
    rate_date: '2026-03-09', source: 'Bank advice', basis: 'Rate on settlement' })
  await convert('12000'); await convert('12100.5')
  cash = (await c.call('admin', 'finance_summary', 2026)).cash_collected
  assert.deepEqual([cash.total, cash.complete, cash.records[0].rate, cash.records[0].rate_source], [2420100, true, 12100.5, 'Bank advice'])
  const history = await c.admin(`SELECT rate::float, superseded_at IS NOT NULL AS old FROM crm.money_conversions ORDER BY created_at, rate`)
  assert.deepEqual(history, [{ rate: 12000, old: true }, { rate: 12100.5, old: false }])
  assert.ok((await c.call('admin', 'deal_finance', deal.id)).audit.filter(a => a.action === 'conversion').length === 2)
  await assert.rejects(c.call('admin', 'record_conversion', { items: [{ entity: 'receipt', id: r.id }], from_currency: 'USD', to_currency: 'IDR', rate: 1, rate_date: '2026-03-09', source: 'x', basis: 'x' }), /in SGD/)
})

test('earned revenue: evidence, contract limit, corrections and product revenue', async () => {
  const c = await openCrm()
  await c.call('admin', 'save_annual_goal', 2026, 100, 'IDR')
  const { contract } = await c.won({ amount: 500, currency: 'IDR' })
  const earn = p => c.call('admin', 'confirm_earned', contract.id, { earned_on: '2026-03-31', evidence: 'Report', request_id: uuid(), ...p })
  await assert.rejects(earn({ amount: 10, evidence: ' ' }))
  await assert.rejects(earn({ amount: 501 }), /contract amount/)
  await assert.rejects(earn({ amount: 10, earned_on: '2099-01-01' }), /after the work/)
  await assert.rejects(earn({ amount: 10.005 }), /two decimal/)
  const e = await earn({ amount: 120 })
  await earn({ amount: 50, revenue_type: 'product' })
  let s = await c.call('admin', 'finance_summary', 2026)
  assert.deepEqual([s.earned.total, s.target.remaining, s.target.above_target], [120, 0, 20])
  await earn({ amount: -40, corrects_id: e.id })
  await assert.rejects(earn({ amount: -90, corrects_id: e.id }), /between zero/)
  s = await c.call('admin', 'finance_summary', 2026)
  assert.deepEqual([s.earned.total, s.target.remaining], [80, 20])
  await assert.rejects(c.call('admin', 'adjust_contract', contract.id, { amount: -400, effective_on: '2026-04-01', reference: 'A', reason: 'B' }), /smaller than/)
})

test('reopening a deal keeps its financial history and flags it', async () => {
  const { deal } = await crm.won({ amount: 70, currency: 'USD', reference: 'PO-4' })
  await crm.admin(`UPDATE crm.deals SET stage = 'Negotiation' WHERE id = $1`, [deal.id])
  assert.ok((await summary(2026)).needs_reconciliation.some(d => d.deal_id === deal.id))
  const f = await crm.call('admin', 'deal_finance', deal.id)
  assert.deepEqual([f.contract.amount, f.needs_reconciliation], [70, true])
  await assert.rejects(crm.admin(`DELETE FROM crm.deals WHERE id = $1`, [deal.id]), /foreign key/)
})

test('repeat partner: a lost third project preserves two paid engagements, through a merge too', async () => {
  const company = name => crm.one('admin', `INSERT INTO crm.companies (name, user_id) VALUES ($1, $2) RETURNING id`, [name, USERS.admin])
  const partner = await company('Partner'), twin = await company('Partner Pte')
  const engage = async (company_id, ref, payments) => {
    const { contract } = await crm.won({ amount: 500, currency: 'USD', reference: ref }, { company_id, buyer_type: 'agency_integrator' })
    for (let i = 0; i < payments; i++) await crm.call('admin', 'record_receipt', contract.id, { amount: 250, currency: 'USD', settled_on: '2026-03-10', settlement_account: 'Bank', settlement_reference: `${ref}-${i}` })
  }
  await crm.admin(`INSERT INTO crm.partner_relationships (company_id, status) VALUES ($1, 'introduced')`, [partner.id])
  const status = s => crm.member(`UPDATE crm.partner_relationships SET status = $2 WHERE company_id = $1`, [partner.id, s])
  await assert.rejects(status('first_paid_engagement'), /needs 1 paid/)
  await engage(partner.id, 'E1', 2)                                        // two payments, one engagement
  await status('first_paid_engagement')
  await assert.rejects(status('repeat_partner'), /needs 2 paid/)

  await engage(twin.id, 'E2', 1)
  await crm.admin(`INSERT INTO crm.partner_relationships (company_id, permitted_work) VALUES ($1, 'APIs')`, [twin.id])
  await crm.call('admin', 'save_partner_terms', twin.id, 'Net 30')
  const [a, b] = [partner.id, twin.id].sort()
  const review = await crm.one('service', `INSERT INTO crm.duplicate_reviews (entity, record_a, record_b) VALUES ('company', $1, $2) RETURNING id`, [a, b])
  await assert.rejects(crm.call('member', 'merge_linked_records', 'company', partner.id, twin.id), /only an admin/)
  await crm.call('service', 'resolve_duplicate', review.id, 'merged', partner.id, 'clara')
  await status('repeat_partner')

  const third = await crm.deal({ company_id: partner.id })
  await crm.admin(`UPDATE crm.deals SET stage = 'Lost', closed_reason = 'Budget cut', loss_category = 'budget_unavailable' WHERE id = $1`, [third.id])
  const row = await crm.one('admin', `SELECT status, permitted_work FROM crm.partner_relationships WHERE company_id = $1`, [partner.id])
  assert.deepEqual(row, { status: 'repeat_partner', permitted_work: 'APIs' })
  const r = (await crm.call('admin', 'partner_receipts'))[partner.id]
  assert.deepEqual([r.paid_engagements, r.receipts.USD, r.terms], [2, 750, 'Net 30'])
  const alias = await crm.one('service', `SELECT snapshot FROM crm.record_aliases WHERE merged_id = $1`, [twin.id])
  assert.ok(!JSON.stringify(alias).includes('Net 30'), 'terms stay out of the shared snapshot')
})

test('an overloaded week is flagged by proposed work without changing confirmed work', async () => {
  const f = await crm.call('admin', 'save_founder', { name: 'Founder A' })
  const won = await crm.deal({ stage: 'Won' }), open = await crm.deal()
  const week = async i => (await crm.call('admin', 'capacity_overview', '2027-01-04', 3)).founders.find(x => x.id === f.id).weeks[i]
  assert.equal((await week(0)).free_hours, null, 'no hours entered: availability is unknown')
  await crm.call('admin', 'save_capacity', { founder_id: f.id, from_week: '2027-01-06', available_hours: 25, sales_hours: 5, admin_hours: 3, other_hours: 2 })
  const add = (deal_id, status, hours_per_week) => crm.call('admin', 'save_allocation', { deal_id, founder_id: f.id, status, from_week: '2027-01-04', to_week: '2027-01-11', hours_per_week })
  await add(won.id, 'confirmed', 10)
  await assert.rejects(add(open.id, 'confirmed', 1), /only work on a won deal/)
  await add(open.id, 'proposed', 8)
  const w = await week(0)
  assert.deepEqual([w.confirmed, w.proposed, w.free_hours, w.over_confirmed, w.over_proposed], [10, 8, 5, false, true])
  assert.deepEqual([(await week(2)).confirmed, (await week(2)).free_hours], [0, 15])
})

test('efficiency reports unknown costs as unknown, and follows a lead into its deal', async () => {
  const c = await openCrm()
  const f = await c.call('admin', 'save_founder', { name: 'Founder B' })
  const { lead_id } = await c.capture({ title: 'Listing', source_type: 'marketplace', source_name: 'market' })
  await c.call('admin', 'add_time', { founder_id: f.id, lead_id, kind: 'sales', hours: 2.5, worked_on: '2026-03-01', request_id: uuid() })
  const deal = await c.convert(lead_id)
  await c.call('admin', 'add_time', { founder_id: f.id, deal_id: deal.id, kind: 'sales', hours: 1, worked_on: '2026-03-02', request_id: uuid() })
  let [g] = await c.call('admin', 'acquisition_efficiency', '2026-01-01', '2026-12-31', 'acquisition_channel')
  assert.deepEqual([g.key, g.sales_hours, g.acquisition_expenses, g.cash_collected], ['marketplace', 3.5, null, null])
  await c.call('admin', 'add_cost', { deal_id: deal.id, kind: 'acquisition', amount: 12, currency: 'USD', incurred_on: '2026-03-02', description: 'Connects', request_id: uuid() });
  [g] = await c.call('admin', 'acquisition_efficiency', '2026-01-01', '2026-12-31', 'acquisition_channel')
  assert.deepEqual(g.acquisition_expenses, { USD: 12 })
  const h = await c.call('admin', 'business_health', 2026)
  assert.deepEqual([h.time_by_source[0].source, h.time_by_source[0].sales], ['marketplace', 3.5])
})
