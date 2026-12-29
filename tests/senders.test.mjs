// Sender identities (setup.sql, 11.1 and 11.3): every agent has its own, only a permitted one is switched on, a
// conversation keeps its sender, and a buyer hears about a change of person. All names and addresses are fictional.
import { test, before, beforeEach } from 'node:test'
import assert from 'node:assert/strict'
import { openCrm } from './db.mjs'
import { proposedSender } from '../lib/outreach.ts'

let crm
let seq = 0
const NOW = '2027-01-05T02:00:00Z'
const at = iso => crm.pg.exec(`CREATE OR REPLACE FUNCTION crm.cold_now() RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $f$ SELECT '${iso}'::timestamptz $f$`)
const RAKA = 'raka@team.example'
const call = (fn, ...args) => crm.call('service', fn, ...args)
const sender = p => call('save_outreach_sender', p, 'admin')
const route = p => call('save_outreach_route', { key: 'outreach', ...p }, 'admin')
const refused = (promise, pattern) => assert.rejects(promise, e => { assert.match(e.message, pattern); return true })
const words = v => String(v).replace(/\d/g, n => 'abcdefghij'[n])
const status = async owner => (await call('outreach_sender_status', 'outreach')).find(s => s.owner === owner)
const mid = id => `<draft-${id}-r1@team.example>`

async function person() {
  const n = ++seq
  const email = `person${n}@buyer${n}.example`
  const { lead_id } = await crm.capture({ title: `Sender ${n}`, source_type: 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`, company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country: 'SG' },
    contact: { name: `Person ${n}`, email }, market_country: 'SG', market_time_zone: 'Asia/Singapore', acquisition_channel: 'outbound' })
  const lead = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  await call('record_outreach_contact', { contact_id: lead.contact_id, source_url: `https://buyer${n}.example/team` }, 'raka')
  return { lead, email }
}
const write = async (p, owner, body, thread = null) => {
  const d = await crm.one('service', 'INSERT INTO crm.sales_drafts (user_id, lead_id, owner, cold_thread_id) VALUES ($1, $2, $3, $4) RETURNING *', [p.lead.user_id, p.lead.id, owner, thread])
  await crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, cold_rationale) VALUES ($1, 1, 'email', $2, 'warehouse', $3, $4, $5)`,
    [d.id, JSON.stringify([{ address: p.email }]), body, owner, thread ? JSON.stringify({ signal: 'Opened a second warehouse', signal_url: 'https://buyer.example/news', whats_new: 'First email', why_now: 'It is new' }) : null])
  return d
}
const cold = async (p, signature = crm.identity('raka').signature) => {
  const t = await call('propose_cold_outreach', { lead_id: p.lead.id, segment: 'startup_sme', signal: 'Opened a second warehouse', signal_url: 'https://buyer.example/news' }, 'raka')
  return write(p, 'raka', `Your second warehouse, ${words(p.email)}. Reply "no" and I will not write again.\n\n${signature}`, t.id)
}
const request = d => crm.one('service', `INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) SELECT user_id, id, 1, owner FROM crm.sales_drafts WHERE id = $1 RETURNING *`, [d.id])
const decide = a => call('decide_draft', a.id, 1, 'approved', 'admin', 'crm', null, {})
const reserve = async (d, account = RAKA, extra = {}) => call('reserve_split_send', d.id, 1, d.owner, 'admin', account, mid(d.id), await crm.transport(extra))
const send = async d => { await decide(await request(d)); const a = await reserve(d); await call('finalize_draft_send', a.id, d.id, 1, a.provider_message_id, d.owner, 'accepted', NOW, null, false); return d }
const approval = d => crm.one('service', 'SELECT * FROM crm.approvals WHERE draft_id = $1 ORDER BY requested_at DESC LIMIT 1', [d.id])

before(async () => {
  crm = await openCrm()
  await at(NOW)
  await call('save_cold_calendar', { country: 'SG', covered_from: '2027-01-01', covered_through: '2027-12-31', holidays: [] }, 'admin')
  await call('save_cold_settings', { enabled: true }, 'admin')
})
beforeEach(async () => { await at(NOW); await crm.openSplit() })

test('every agent has its own identity, and all answers go to one mailbox', async () => {
  const all = await call('outreach_sender_status', 'outreach')
  assert.deepEqual(all.map(s => [s.owner, s.address, s.enabled]).sort(), [['adrian', 'adrian@team.example', false], ['clara', 'clara@team.example', false], ['maya', 'maya@team.example', false], ['nadia', 'nadia@team.example', false], ['raka', RAKA, true]])
  assert.ok(all.every(s => s.reply_to === 'teams@own.example' && s.signature.startsWith(s.display_name) && /\bAI\b/.test(s.signature)))
  assert.equal(new Set(all.map(s => s.signature)).size, all.length)
  assert.deepEqual([(await status('raka')).refused, (await status('raka')).differs, (await status('raka')).checks], [null, null, { sender_identity: null, direct_reply: null }])
})

test('an identity gives no permission: only Raka can be switched on, and only for himself', async () => {
  await refused(sender({ owner: 'adrian', enabled: true }), /cannot be switched on: answers interested buyers from the ordinary address/)
  await refused(sender({ owner: 'nadia', enabled: true }), /cannot be switched on: writes strategic correspondence from the ordinary address and no cold emails/)
  for (const owner of ['maya', 'clara']) await refused(sender({ owner, enabled: true }), /cannot be switched on: has no permission to write to buyers/)
  await refused(route({ senders: [crm.identity('raka'), { ...crm.identity('nadia'), enabled: true }] }), /nadia cannot be switched on/)
  const { d } = { d: await cold(await person()) }
  await decide(await request(d))
  for (const other of ['nadia@team.example', 'adrian@team.example', 'bisma@team.example', 'hello@team.example']) await refused(reserve(d, other), /not approved for outreach/)
  await refused(call('save_outreach_sender', { owner: 'raka', enabled: false }, 'nadia'), /only an admin/)
  await refused(call('save_outreach_sender', { owner: 'raka', enabled: false }, 'member'), /only an admin/)
})

test('no agent takes a reserved address, the name of somebody else or the look of a person', async () => {
  for (const [change, why] of [
    [{ address: 'bisma@team.example' }, /is reserved; no agent sends from it/], [{ address: 'hello@team.example' }, /is reserved/], [{ address: 'nadia@team.example' }, /already belongs to another sender/],
    [{ display_name: 'Bisma from ScaleJade' }, /under its own name/], [{ display_name: 'Nadia Example' }, /under its own name/], [{ signature: 'Raka Example\nScaleJade' }, /has to say that this is an AI/],
    [{ signature: 'Bisma\nAI assistant' }, /does not carry the name/], [{ signature: '' }, /name and the signature/], [{ address: 'raka@own.example' }, /outside the verified sending domain/],
    [{ reply_to: 'raka@own.example' }, /every reply address is that mailbox/],
  ]) await refused(sender({ owner: 'raka', ...change }), why)
  await refused(sender({ ...crm.identity('raka'), owner: 'admin' }), /belongs to one of the agents/)
  await refused(route({ reserved_addresses: ['bisma@team.example', RAKA] }), /raka@team\.example is reserved/)
})

test('a new identity starts switched off, with the text the screen proposes', async () => {
  await route({ senders: [] })
  assert.deepEqual([(await status('raka')).address ?? null, (await status('raka')).refused], [null, null])
  for (const [owner, name] of [['raka', 'Raka'], ['nadia', 'Nadia'], ['maya', 'Maya'], ['adrian', 'Adrian'], ['clara', 'Clara']]) {
    const s = await sender(proposedSender({ owner, name }, { sender_domain: 'team.example' }))
    assert.deepEqual([s.enabled, s.address, s.reply_to], [false, `${owner}@team.example`, 'teams@own.example'])
  }
  assert.equal((await status('raka')).display_name, 'Raka Wijaya')
  assert.equal((await status('nadia')).signature, 'Nadia Tan\nAI Head of Sales\nScaleJade\n\nscalejade.com\nJakarta · Singapore')
  // The proposed signature passes the rules for a cold email.
  await sender({ owner: 'raka', enabled: true })
  assert.equal((await request(await cold(await person(), (await status('raka')).signature))).send_from, RAKA)
  await sender({ owner: 'raka', enabled: false })
  assert.match((await crm.service(`SELECT problem FROM crm.outreach_requirements('outreach') WHERE key = 'route'`).catch(() => crm.pg.query(`SELECT problem FROM crm.outreach_requirements('outreach') WHERE key = 'route'`).then(r => r.rows)))[0].problem, /Raka is switched off/)
})

test('changing one identity withdraws its approvals and needs evidence for the new address, not for the others', async () => {
  const d = await cold(await person())
  await decide(await request(d))
  await sender({ owner: 'nadia', signature: 'Nadia Example\nAI sales coordinator, ScaleJade' })
  assert.equal((await approval(d)).status, 'approved') // another sender
  const before = (await call('outreach_state')).routes.find(r => r.key === 'outreach')
  await sender({ owner: 'raka', address: 'raka.example@team.example' })
  assert.deepEqual([(await approval(d)).status, (await approval(d)).expired_reason], ['expired', 'the sender changed'])
  const after = (await call('outreach_state')).routes.find(r => r.key === 'outreach')
  assert.deepEqual([after.version, after.mode], [before.version, 'live'])
  assert.deepEqual((await status('raka')).checks, { sender_identity: 'nobody has checked this', direct_reply: 'nobody has checked this' })
  assert.match((await status('raka')).differs, /another sender address/)
  await decide(await request(d))
  await refused(reserve(d, 'raka.example@team.example'), /not ready: /)
})

test('a sender that is switched off sends nothing, also what was approved before', async () => {
  const d = await cold(await person())
  await decide(await request(d))
  await crm.pg.exec(`UPDATE crm.outreach_senders SET enabled = false WHERE owner = 'raka'`) // past the function that withdraws approvals
  await refused(reserve(d), /not ready: |switched off/)
  await crm.pg.exec(`UPDATE crm.outreach_senders SET enabled = true WHERE owner = 'raka'`)
  await sender({ owner: 'raka', enabled: false })
  assert.equal((await approval(d)).status, 'expired')
  await refused(request(await cold(await person())), /raka@team\.example is switched off as a sender/)
})

test('a follow-up comes from the sender that started the conversation', async () => {
  const p = await person()
  const first = await send(await cold(p))
  await at('2027-01-11T02:00:00Z')
  const say = signature => `Something new about the warehouse, ${words(p.email)}. Reply "no" and I will not write again.\n\n${signature}`
  const second = await write(p, 'raka', say(crm.identity('raka').signature), first.cold_thread_id)
  const other = 'Raka of ScaleJade\nAI assistant, ScaleJade'
  await refused(sender({ owner: 'raka', display_name: 'Raka of ScaleJade' }), /the first line of the signature is the name the recipient sees: Raka of ScaleJade/)
  await sender({ owner: 'raka', display_name: 'Raka of ScaleJade', signature: other })
  await refused(request(second), /started by Raka Example <raka@team\.example>; a follow-up cannot come from another sender/)
  await sender({ owner: 'raka', display_name: 'Raka Example', signature: crm.identity('raka').signature })
  assert.equal((await request(second)).send_from, RAKA)
  await sender({ owner: 'raka', address: 'raka.example@team.example' })
  await refused(request(second), /cannot come from another sender/)
})

test('whoever takes over from Raka says so once, and ordinary mail stays as it was', async () => {
  const p = await person()
  await send(await cold(p))
  await crm.service(`INSERT INTO crm.activities (user_id, kind, direction, visibility, lead_id, contact_id, actor, body, provider, provider_account, provider_message_id, buyer_signal) VALUES ($1, 'email', 'inbound', 'delivered', $2, $3, 'raka', 'Asked for a call', 'mailbox', 'teams@own.example', '<answer@buyer.example>', 'positive')`,
    [p.lead.user_id, p.lead.id, p.lead.contact_id])
  await refused(request(await write(p, 'adrian', `Thank you. Does Tuesday suit you?\n\n${crm.identity('adrian').signature}`)), /Raka wrote to this person before\. Say in the email who you are and that you take over from Raka/)
  const a = await request(await write(p, 'adrian', `I am Adrian, an AI representative of ScaleJade, and I take over from Raka. Does Tuesday suit you?\n\n${crm.identity('adrian').signature}`))
  assert.deepEqual([a.purpose, a.send_route], ['correspondence', 'correspondence'])
  const stranger = await person()
  await crm.service(`INSERT INTO crm.activities (user_id, kind, direction, visibility, lead_id, contact_id, actor, body, provider, provider_account, provider_message_id) VALUES ($1, 'email', 'inbound', 'delivered', $2, $3, 'nadia', 'Wrote first', 'mailbox', 'teams@own.example', '<first@buyer.example>')`,
    [stranger.lead.user_id, stranger.lead.id, stranger.lead.contact_id])
  await crm.owns(stranger.lead, 'adrian')
  assert.equal((await request(await write(stranger, 'adrian', `Thank you for your question.\n\n${crm.identity('adrian').signature}`))).purpose, 'correspondence')
})

test('limits and stops count for all senders together', async () => {
  const { n } = await crm.one('service', `SELECT count(*)::int AS n FROM crm.draft_send_attempts WHERE route_key = 'outreach' AND state <> 'failed'`)
  await route({ daily_limit: n + 1 })
  await send(await cold(await person()))
  const next = await cold(await person())
  await decide(await request(next))
  await assert.rejects(reserve(next), e => e.code === 'PT425' && /^the limit of \d+ emails in 24 hours is reached/.test(e.message))
  await route({ daily_limit: 500 })
  const p = await person()
  await call('outreach_suppress', p.email, 'unsubscribed', 'test', NOW).catch(() => crm.pg.query(`SELECT crm.outreach_suppress($1, 'unsubscribed', 'test', $2)`, [p.email, NOW]))
  await refused(cold(p).then(async d => { await decide(await request(d)); return reserve(d) }), /./)
  await refused(call('record_outreach_check', { route_key: 'outreach', key: 'direct_reply', status: 'pass', basis: 'observed', evidence: 'Fictional evidence for a test' }, 'admin'), /which sender address/)
})

test('a new domain or mailbox moves every identity, and all evidence starts again', async () => {
  await route({ sender_domain: 'mail.example', reserved_addresses: ['hello@mail.example'] })
  const all = await call('outreach_sender_status', 'outreach')
  assert.ok(all.every(s => s.address === `${s.owner}@mail.example`))
  assert.equal((await call('outreach_state')).routes.find(r => r.key === 'outreach').mode, 'off')
})
