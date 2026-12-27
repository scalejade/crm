// The lists and labels of cold email in the dashboard. No database, fictional data.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { coldNext, coldRationale, coldViews, localTime, parseHolidays } from '../lib/cold-outreach.ts'

const t = (status, extra = {}) => ({ status, due: false, next_step: 'day4', reason_code: null, day0_at: '2027-01-04T02:00:00Z', can_reconsider: false, draft: null, ...extra })

test('each thread is in the list that says who has to act', () => {
  assert.deepEqual(coldViews(t('proposed')), ['today'])
  assert.deepEqual(coldViews(t('active')), ['waiting'])
  assert.ok(coldViews(t('active', { due: true, draft: { status: 'pending_approval' } })).includes('today'))
  assert.ok(coldViews(t('paused', { reason_code: 'reply_unclear' })).includes('today'))
  assert.deepEqual(coldViews(t('paused', { reason_code: 'out_of_office' })), ['paused'])
  assert.ok(coldViews(t('archived', { reason_code: 'no_response', archived_at: '2027-01-25T01:00:00Z' })).includes('archived'))
  assert.deepEqual(coldViews(t('stopped', { reason_code: 'opt_out' })), ['stopped'])
})

test('one next action, in words', () => {
  assert.match(coldNext(t('active', { due: true })), /Raka prepares the first follow-up/)
  assert.match(coldNext(t('active', { due: true, next_step: 'day10' })), /second follow-up/)
  assert.match(coldNext(t('active', { due: true, draft: { status: 'pending_approval' } })), /Decide/)
  assert.match(coldNext(t('paused', { reason_code: 'send_uncertain' })), /whether the last email left/)
  assert.equal(coldNext(t('stopped')), 'Nothing planned')
})

test('times are shown in the recipient\'s zone', () => {
  assert.match(localTime('2027-01-08T01:00:00Z', 'Asia/Singapore'), /8 Jan 2027, 09:00 \(Singapore\)/)
  assert.match(localTime('2027-01-08T01:00:00Z', null), /08:00 \(Jakarta\)/)
  assert.match(localTime('2027-01-08T01:00:00Z', 'Not/AZone'), /\(Jakarta\)/)
  assert.equal(localTime(null, 'Asia/Singapore'), '—')
})

test('a holiday list is read line by line and refuses what is not a date', () => {
  assert.deepEqual(parseHolidays('2027-01-01 New Year\n\n2027-03-10'), [{ day: '2027-01-01', name: 'New Year' }, { day: '2027-03-10', name: 'Holiday' }])
  assert.match(parseHolidays('2027-02-30 Not a day'), /2027-02-30/)
  assert.match(parseHolidays('New Year 2027-01-01'), /does not start with a date/)
})

test('the explanation for the approver needs a signal', () => {
  assert.equal(coldRationale(undefined), null)
  assert.match(coldRationale({ whats_new: 'x' }), /signal is required/)
  assert.match(coldRationale('text'), /must be an object/)
  assert.deepEqual(coldRationale({ signal: ' A ', other: 1 }), { signal: 'A' })
})
