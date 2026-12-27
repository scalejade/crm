// Who sends an approved email: the agents, or a person with "I sent it".
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { AGENT_SEND_WINDOW, agentsSend, sendState } from '../lib/agent-email.ts'

const agents = ['raka', 'adrian']
const at = Date.parse('2027-01-04T03:00:00Z')
const rev = over => ({ revision: 1, channel: 'email', created_by: 'raka', recipients: [{ address: 'dana@example.test' }], ...over })
const draft = (r, approvals = [{ status: 'approved', revision: 1, decided_at: '2027-01-04T03:00:00Z' }]) => ({ current_revision: 1, sales_draft_revisions: [r], approvals })

test('an approved agent email is left to the agents, then handed to a person', () => {
  assert.equal(sendState(draft(rev()), agents, at + 13_000), 'sending')
  assert.equal(sendState(draft(rev()), agents, at + AGENT_SEND_WINDOW - 1), 'sending')
  assert.equal(sendState(draft(rev()), agents, at + AGENT_SEND_WINDOW), 'late')
})

test('other channels, text by a person and recipients without an address are sent by hand', () => {
  for (const over of [{ channel: 'linkedin' }, { created_by: 'admin' }, { recipients: [{ contact_id: 'c1' }] }]) {
    assert.equal(agentsSend(rev(over), agents), false)
    assert.equal(sendState(draft(rev(over)), agents, at), 'manual')
  }
  assert.equal(agentsSend(undefined, agents), false)
})

test('only the approval of the current revision counts', () => {
  assert.equal(sendState(draft(rev(), []), agents, at), 'late')
  assert.equal(sendState(draft(rev(), [{ status: 'approved', revision: 2, decided_at: '2027-01-04T03:00:00Z' }]), agents, at), 'late')
  assert.equal(sendState(draft(rev(), [{ status: 'expired', revision: 1, decided_at: null }]), agents, at), 'late')
})
