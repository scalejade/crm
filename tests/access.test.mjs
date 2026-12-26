// Commercial records are for signed-in human admins only, at the database level.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm } from './db.mjs'

const TABLES = ['finance_settings', 'annual_goals', 'founders', 'deal_estimates', 'contracts', 'contract_adjustments', 'payment_milestones', 'invoices',
  'invoice_credits', 'receipts', 'receipt_allocations', 'earned_entries', 'cost_entries', 'time_entries', 'money_conversions', 'planning_scenarios',
  'partner_terms', 'finance_audit', 'founder_capacity', 'delivery_allocations']
let crm, deal, contract
before(async () => {
  crm = await openCrm();
  ({ deal, contract } = await crm.won({ amount: 4242, currency: 'USD', reference: 'SECRET-REF' }))
  await crm.call('admin', 'save_finance_settings', { reporting_currency: 'IDR', hourly_cost: 77, hourly_currency: 'USD' })
  await crm.call('admin', 'save_estimate', deal.id, { currency: 'USD', fee: 4242, hourly_cost: 77 })
})

test('no other caller can read a commercial table, and nobody can write one directly', async () => {
  for (const t of TABLES) {
    assert.deepEqual(await crm.member(`SELECT * FROM crm.${t}`), [], `member reads ${t}`)
    for (const who of ['service', 'anon']) await assert.rejects(crm[who](`SELECT * FROM crm.${t}`), /permission denied/, `${who} reads ${t}`)
    for (const who of ['admin', 'member', 'service', 'anon']) await assert.rejects(crm[who](`DELETE FROM crm.${t}`), /permission denied/, `${who} deletes ${t}`)
  }
  assert.equal((await crm.admin(`SELECT * FROM crm.contracts`)).length, 1)
})

test('no other caller can run a commercial function', async () => {
  const receipt = { amount: 1, currency: 'USD', settled_on: '2026-03-03', settlement_account: 'a', settlement_reference: 'b' }
  const calls = [['finance_summary', 2026], ['deal_finance', deal.id], ['business_health', 2026], ['partner_receipts'], ['capacity_overview'],
    ['acquisition_efficiency', '2026-01-01', '2026-12-31'], ['record_receipt', contract.id, receipt],
    ['confirm_earned', contract.id, { amount: 1, earned_on: '2026-03-03', evidence: 'x' }], ['save_estimate', deal.id, { currency: 'USD' }],
    ['save_annual_goal', 2026, 1, 'USD'], ['add_cost', { deal_id: deal.id }], ['save_scenario', {}], ['create_contract', deal.id, {}]]
  for (const [fn, ...args] of calls) {
    for (const who of ['member', 'service', 'anon']) await assert.rejects(crm.call(who, fn, ...args), e => e.code === '42501', `${who} runs ${fn}`)
  }
  for (const who of ['admin', 'member', 'service']) {
    for (const helper of ['contract_actuals()', 'invoice_balances()', `lock_contract('${contract.id}')`, `paid_engagements('${deal.id}')`]) {
      await assert.rejects(crm[who](`SELECT * FROM crm.${helper}`), /permission denied/, `${who} runs ${helper}`)
    }
  }
})

test('every function in Part 7 that returns commercial data is covered by the access list', async () => {
  const open = await crm.pg.query(`
    SELECT p.proname FROM pg_proc p
     WHERE p.pronamespace = 'crm'::regnamespace AND p.prosecdef
       AND (has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('service_role', p.oid, 'EXECUTE'))
       AND pg_get_functiondef(p.oid) ~ 'crm\\.(contracts|invoices|receipts|earned_entries|cost_entries|time_entries|deal_estimates|finance_settings|annual_goals|partner_terms)'`)
  // merge_linked_records moves rows and returns no commercial data.
  assert.deepEqual(open.rows.map(r => r.proname), ['merge_linked_records'])
})

test('commercial details do not leak through shared reports, the audit log or events', async () => {
  const shared = await Promise.all([
    crm.call('service', 'sales_report'), crm.call('service', 'sales_funnel'),
    crm.member(`SELECT * FROM crm.audit_log`), crm.member(`SELECT * FROM crm.outbox_events`), crm.member(`SELECT * FROM crm.deals`),
    crm.member(`SELECT * FROM crm.delivery_handoffs`),
  ])
  const text = JSON.stringify(shared)
  for (const secret of ['4242', 'SECRET-REF', 'hourly_cost']) assert.ok(!text.includes(secret), secret)
})
