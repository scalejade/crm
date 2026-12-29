// Who writes to buyers and who owns a conversation (setup.sql, Part 12). Every person and message is fictional.
import { test, before } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { openCrm } from './db.mjs'

let crm
let seq = 0
const NOW = '2027-01-05T02:00:00Z'
const call = (fn, ...args) => crm.call('service', fn, ...args)
const refused = (promise, pattern, code) => assert.rejects(promise, e => { assert.match(e.message, pattern); if (code) assert.equal(e.code, code); return true })
const signed = (owner, text) => `${text}\n\n${crm.identity(owner).signature}`
const ORDINARY = { adrian: 'adrian.lim@own.example', nadia: 'nadia.tan@own.example', raka: 'raka.wijaya@own.example' }
const mid = id => `<draft-${id}-r1@own.example>`

/** A lead owned by `owner`. `wrote`: this person wrote to us first. */
async function lead(owner, { wrote = true, email } = {}) {
  const n = ++seq
  email ??= `person${n}@buyer${n}.example`
  const { lead_id } = await crm.capture({ title: `Permission ${n}`, source_type: 'discovery', source_name: 'web', source_url: `https://buyer${n}.example/news`, acquisition_channel: 'outbound',
    company: { name: `Buyer ${n}`, domain: `buyer${n}.example`, country: 'SG' }, contact: { name: `Person ${n}`, email }, market_country: 'SG', market_time_zone: 'Asia/Singapore' })
  const l = await crm.one('service', 'SELECT * FROM crm.leads WHERE id = $1', [lead_id])
  await crm.owns(l, owner)
  if (wrote) await answer(l, 'neutral')
  return { ...l, email }
}
const answer = (l, signal) => crm.service(`INSERT INTO crm.activities (user_id, kind, direction, visibility, lead_id, contact_id, actor, body, provider, provider_account, provider_message_id, buyer_signal) VALUES ($1, 'email', 'inbound', 'delivered', $2, $3, 'nadia', 'Fictional', 'mailbox', 'teams@own.example', $4, $5)`,
  [l.user_id, l.id, l.contact_id, `<in${++seq}@buyer.example>`, signal])
async function write(l, owner, body, { by = owner, subject = 'Our next step', asked = null, terms = null, deal = null } = {}) {
  const d = await crm.one('service', 'INSERT INTO crm.sales_drafts (user_id, lead_id, deal_id, owner, asked_by) VALUES ($1, $2, $3, $4, $5) RETURNING *', [l.user_id, deal ? null : l.id, deal, owner, asked])
  await crm.service(`INSERT INTO crm.sales_draft_revisions (draft_id, revision, channel, recipients, subject, body, created_by, commercial_terms) VALUES ($1, 1, 'email', $2, $3, $4, $5, $6)`,
    [d.id, JSON.stringify([{ address: l.email }]), subject, body, by, terms && JSON.stringify(terms)])
  return d
}
const request = (d, by = d.owner) => crm.one('service', 'INSERT INTO crm.approvals (user_id, draft_id, revision, requested_by) VALUES ($1, $2, 1, $3) RETURNING *', [d.user_id, d.id, by])
const decide = (a, by = 'admin') => call('decide_draft', a.id, 1, 'approved', by, 'crm', null, null)
const reserve = async d => call('reserve_split_send', d.id, 1, d.owner, 'admin', ORDINARY[d.owner], mid(d.id), null)
const send = async d => { await decide(await request(d)); const a = await reserve(d); await call('finalize_draft_send', a.id, d.id, 1, a.provider_message_id, d.owner, 'accepted', NOW, null, false); return d }
const state = d => crm.one('service', 'SELECT d.status, a.status AS approval, a.expired_reason FROM crm.sales_drafts d LEFT JOIN crm.approvals a ON a.draft_id = d.id WHERE d.id = $1', [d.id])
const owner = async l => (await crm.one('service', 'SELECT owner FROM crm.leads WHERE id = $1', [l.id])).owner
const hand = (l, to, by, extra = {}) => call('transfer_conversation', { lead_id: l.id, to, kind: 'executive', reason: 'Fictional reason', ...extra }, by, null, 'T-1')

before(async () => { crm = await openCrm(); await crm.openSplit({ mode: 'off' }) })

test('Nadia writes to people she is in conversation with, and only after approval does anything leave', async () => {
  const d = await write(await lead('nadia'), 'nadia', signed('nadia', 'Thank you for the introduction. Shall we speak next week?'))
  await refused(reserve(d), /not approved/)
  const a = await request(d)
  assert.equal(a.signature, crm.identity('nadia').signature)
  assert.deepEqual([a.purpose, a.send_route], ['correspondence', 'correspondence'])
  for (const who of ['nadia', 'adrian', 'member']) await refused(decide(a, who), /./)
  await decide(a)
  assert.equal((await reserve(d)).state, 'reserved')
})

test('Nadia starts no contact: a stranger is Raka\'s, also when it is called strategic', async () => {
  const l = await lead('nadia', { wrote: false })
  await refused(write(l, 'nadia', signed('nadia', 'I would like to discuss a partnership.')), /first contact follows the rules for cold email and belongs to Raka, also when it is strategic/, '23514')
  // Bisma may ask for the text. It still does not leave until he has said how this person knows us.
  const d = await write(l, 'nadia', signed('nadia', 'I would like to discuss a partnership.'), { asked: 'admin' })
  await assert.rejects((async () => { await decide(await request(d)); await reserve(d) })(), /nothing shows that this person|first approach|another route|cold/)
  await call('save_cold_settings', { enabled: true }, 'admin')
  await refused(call('propose_cold_outreach', { lead_id: l.id, segment: 'startup_sme', signal: 'Opened a warehouse', signal_url: 'https://buyer.example/news' }, 'nadia'), /may not start/)
})

test('nobody writes for somebody else, and the technical and finance agents do not write at all', async () => {
  const l = await lead('adrian')
  await refused(write(l, 'adrian', 'Hello', { by: 'nadia' }), /nadia does not write in the name of adrian/)
  for (const who of ['maya', 'clara']) await refused(write(await lead(who), who, 'Hello'), /has no permission to write to buyers/)
  await refused(write(await lead('nadia'), 'nadia', 'Good morning\n\nShall we speak?\n\nMember'), /signed with the name of Member/)
  await write({ ...await lead('nadia') }, 'nadia', signed('nadia', 'Maya,\n\nshall we speak?')) // a buyer may be called Maya
  const d = await write(l, 'adrian', signed('adrian', 'Hello'))
  await refused(request(d, 'raka'), /raka did not write this draft/)
  assert.equal((await request(d, 'nadia')).status, 'pending') // she may put a colleague's draft forward
  await write(l, 'admin', 'A person writes what they like')
})

test('one owner per conversation, across the records of the same person', async () => {
  const l = await lead('adrian')
  await refused(write(l, 'nadia', signed('nadia', 'Hello')), /this conversation belongs to adrian; it has to be handed over first/)
  await send(await write(l, 'adrian', signed('adrian', 'Thank you for your question.')))
  const twin = await lead('nadia', { email: l.email.replace('person', 'other') })
  await refused(write({ ...twin, email: l.email }, 'nadia', signed('nadia', 'Hello')), /adrian is already in conversation with this person/)
})

test('Nadia commits to no price, discount, date or scope; Adrian drafts terms', async () => {
  const cases = JSON.parse(readFileSync(new URL('../docs/commitment-phrases.json', import.meta.url)))
  for (const [text, expected] of [...cases.commits.map(x => [x, true]), ...cases.harmless.map(x => [x, false])])
    assert.equal((await crm.pg.query('SELECT crm.commits_terms($1) AS r', [text])).rows[0].r, expected, text)
  const l = await lead('nadia')
  await refused(write(l, 'nadia', signed('nadia', cases.commits[0])), /commits to a price, a discount, a date or a result/)
  await refused(write(l, 'nadia', signed('nadia', 'Hello'), { terms: { currency: 'USD', total: 9000 } }), /does not draft commercial terms/)
  await write(await lead('adrian'), 'adrian', signed('adrian', cases.commits[0]), { terms: { currency: 'USD', total: 9000 } })
})

test('a handover moves the conversation, is recorded, and withdraws what the previous owner had open', async () => {
  const l = await lead('adrian')
  const d = await write(l, 'adrian', signed('adrian', 'Thank you.'))
  await decide(await request(d))
  await refused(hand(l, 'nadia', 'raka'), /raka hands his own conversations to adrian/, '42501')
  for (const who of ['maya', 'clara']) await refused(hand(l, 'nadia', who), /does not change who owns/, '42501')
  await refused(hand(l, 'maya', 'nadia'), /only an active agent that writes to buyers/, '42501')
  await refused(hand(l, 'nadia', 'adrian', { reason: ' ' }), /say why/)
  assert.deepEqual((({ from, to, changed, kind }) => ({ from, to, changed, kind }))(await hand(l, 'nadia', 'adrian')), { from: 'adrian', to: 'nadia', changed: true, kind: 'executive' })
  assert.equal((await hand(l, 'nadia', 'adrian')).changed, false) // a retry changes nothing
  assert.deepEqual(await state(d), { status: 'cancelled', approval: 'expired', expired_reason: 'the conversation moved to nadia' })
  await refused(reserve(d), /cannot send|not approved/)
  const history = await call('conversation_handoffs', l.id, null)
  assert.deepEqual(history.map(h => [h.from, h.to, h.by, h.kind, h.reason]), [['adrian', 'nadia', 'adrian', 'executive', 'Fictional reason']])
  assert.equal((await crm.pg.query(`SELECT count(*)::int AS n FROM crm.outbox_events WHERE type = 'lead.owner_changed' AND lead_id = $1 AND data->>'to' = 'nadia'`, [l.id])).rows[0].n, 1)
})

test('the new owner tells the buyer who wrote before', async () => {
  const l = await lead('adrian')
  await send(await write(l, 'adrian', signed('adrian', 'Thank you for your question.')))
  await hand(l, 'nadia', 'nadia')
  await refused(request(await write(l, 'nadia', signed('nadia', 'Shall we speak?'))), /take over from Adrian/)
  await request(await write(l, 'nadia', signed('nadia', 'I am Nadia, an AI representative of ScaleJade, and I take over from Adrian. Shall we speak?')))
})

test('a friendly answer goes to Adrian, unless Nadia already has the conversation', async () => {
  const cold = await lead('raka')
  await answer(cold, 'positive')
  assert.equal(await owner(cold), 'adrian')
  assert.deepEqual((await call('conversation_handoffs', cold.id, null)).map(h => [h.from, h.to]), [['raka', 'adrian']])
  const hers = await lead('nadia')
  await answer(hers, 'positive')
  assert.equal(await owner(hers), 'nadia')
})

test('the same rules hold for the owner of a deal', async () => {
  const l = await lead('adrian')
  const deal = await crm.deal({ lead_id: l.id, contact_id: l.contact_id, owner: 'adrian' })
  const patch = (by, to) => crm.one('service', 'SELECT version FROM crm.deals WHERE id = $1', [deal.id]).then(({ version }) => call('change_deal', deal.id, version, by, null, 'T-1', 'Fictional reason', { owner: to }))
  await refused(patch('clara', 'nadia'), /does not change who owns/, '42501')
  const d = await write(l, 'adrian', signed('adrian', 'Thank you.'), { deal: deal.id })
  await patch('nadia', 'nadia')
  assert.equal((await state(d)).status, 'cancelled')
  assert.equal((await crm.pg.query('SELECT crm.conversation_owner($1, NULL) AS o', [l.id])).rows[0].o, 'nadia')
})

test('the signature that was approved is the signature that leaves', async () => {
  const l = await lead('adrian')
  await refused(request(await write(l, 'adrian', 'Thank you.\n\nAdrian')), /not signed as Adrian Example/)
  const [waiting, approved] = [await write(l, 'adrian', signed('adrian', 'First.')), await write(l, 'adrian', signed('adrian', 'Second.'))]
  await request(waiting)
  await decide(await request(approved))
  await crm.pg.exec(`ALTER TABLE crm.outreach_senders DISABLE TRIGGER outreach_senders_signature; UPDATE crm.outreach_senders SET signature = signature || E'\\nJakarta' WHERE owner = 'adrian'; ALTER TABLE crm.outreach_senders ENABLE TRIGGER outreach_senders_signature`)
  await refused(reserve(approved), /the signature changed after the approval/) // even if nothing had withdrawn it
  await call('save_outreach_sender', { owner: 'adrian', signature: `${crm.identity('adrian').signature}\nSingapore` }, 'admin')
  for (const d of [waiting, approved]) assert.deepEqual(await state(d), { status: 'draft', approval: 'expired', expired_reason: 'the signature changed' })
  await call('save_outreach_sender', { owner: 'adrian', signature: crm.identity('adrian').signature }, 'admin')
})

test('the status of a sender answers each question by itself', async () => {
  const all = Object.fromEntries((await call('outreach_sender_status', 'outreach')).map(s => [s.owner, s]))
  assert.deepEqual(['raka', 'adrian', 'nadia', 'maya', 'clara'].map(k => all[k].purposes), [['cold_outreach', 'correspondence'], ['correspondence', 'commercial_terms'], ['correspondence', 'strategic'], [], []])
  assert.deepEqual([all.raka.role, all.raka.enabled, all.raka.verified, all.raka.ready, all.raka.live], ['Research', true, true, true, false]) // ready, and the route is off
  assert.deepEqual([all.nadia.enabled, all.nadia.ready], [false, false])
  assert.ok(all.raka.verified_at && all.raka.version >= 1 && all.raka.updated_at)
  const { version } = all.nadia
  await call('save_outreach_sender', { ...crm.identity('nadia') }, 'admin')
  const again = async () => (await call('outreach_sender_status', 'outreach')).find(s => s.owner === 'nadia').version
  assert.equal(await again(), version)
  await call('save_outreach_sender', { owner: 'nadia', signature: `${crm.identity('nadia').signature}\nSingapore` }, 'admin')
  assert.equal(await again(), version + 1)
  assert.equal((await call('capabilities')).conversation_ownership, true)
})
