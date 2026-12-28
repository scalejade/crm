// Replays docs/contract-fixtures.json against a running CRM and compares every answer.
//
//   CRM_URL=http://127.0.0.1:3400 CRM_API_TOKEN=… CRM_WEBSITE_INTAKE_TOKEN=… CRM_LARK_GATEWAY_TOKEN=… \
//   CRM_HUMAN_TOKEN=<admin access token> BULKO_WEBHOOK_SECRET=… CRM_ADMIN_KEY=admin node tests/contract-check.mjs
//
// It creates records, so it refuses anything but a local address. Use an empty throwaway database.
import { createHmac } from 'node:crypto'
import { readFileSync } from 'node:fs'

const env = process.env
const base = new URL(env.CRM_URL ?? 'http://127.0.0.1:3400')
if (!['127.0.0.1', 'localhost', '[::1]'].includes(base.hostname)) {
  console.error('Only a local, disposable CRM can be checked: this creates and changes records.')
  process.exit(2)
}
const { cases } = JSON.parse(readFileSync(new URL('../docs/contract-fixtures.json', import.meta.url), 'utf8'))

const saved = {}
const fill = v => typeof v === 'string' ? v.replace(/\{\{(\w+)\}\}/g, (_, k) => saved[k] ?? `<missing ${k}>`)
  : Array.isArray(v) ? v.map(fill) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, fill(x)])) : v

function headers({ auth, idempotency_key, body }) {
  const h = { 'content-type': 'application/json' }
  const [kind, actor] = auth.split(':')
  const token = { agent: env.CRM_API_TOKEN, website: env.CRM_WEBSITE_INTAKE_TOKEN, lark: env.CRM_LARK_GATEWAY_TOKEN, human: env.CRM_HUMAN_TOKEN }[kind]
  if (kind === 'bulko') {
    const t = Math.floor(Date.now() / 1000) - (actor === 'stale' ? 360 : 0)
    const v1 = createHmac('sha256', actor === 'wrong' ? 'whsec_other' : env.BULKO_WEBHOOK_SECRET ?? '').update(`${t}.${JSON.stringify(body)}`).digest('hex')
    return { ...h, 'bulko-signature': `t=${t},v1=${v1}`, 'bulko-event': body.type, 'bulko-event-id': body.id }
  }
  if (token) h.authorization = `Bearer ${token}`
  if (actor) Object.assign(h, { 'x-actor': actor, 'x-initiator': env.CRM_ADMIN_KEY ?? 'admin' })
  if (idempotency_key) h['idempotency-key'] = idempotency_key
  return h
}

const KINDS = {
  '<uuid>': v => /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(v),
  '<time>': v => typeof v === 'string' && !Number.isNaN(Date.parse(v)),
  '<int>': Number.isInteger,
  '<any>': v => v !== undefined,
}
/** Paths where `got` differs from `want`. */
function differences(want, got, path = 'body') {
  if (typeof want === 'string' && KINDS[want]) return KINDS[want](got) ? [] : [`${path}: ${JSON.stringify(got)} is not ${want}`]
  if (Array.isArray(want)) {
    if (!Array.isArray(got) || got.length !== want.length) return [`${path}: expected ${want.length} items, got ${JSON.stringify(got)?.slice(0, 200)}`]
    return want.flatMap((w, i) => differences(w, got[i], `${path}[${i}]`))
  }
  if (want && typeof want === 'object') {
    if (!got || typeof got !== 'object') return [`${path}: expected an object, got ${JSON.stringify(got)}`]
    const known = Object.keys(want).filter(k => k !== '...')
    const extra = '...' in want ? [] : Object.keys(got).filter(k => !known.includes(k)).map(k => `${path}.${k}: not in the fixture`)
    return [...known.flatMap(k => differences(want[k], got[k], `${path}.${k}`)), ...extra]
  }
  return Object.is(want, got) ? [] : [`${path}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`]
}

let failed = 0
for (const c of cases) {
  const r = fill(c.request)
  const response = await fetch(new URL(`/api/v1${r.path}`, base), { method: r.method, headers: headers(r), body: r.body && JSON.stringify(r.body) })
  const body = await response.json().catch(() => null)
  const problems = [
    ...(response.status === c.response.status ? [] : [`status: expected ${c.response.status}, got ${response.status}`]),
    ...differences(fill(c.response.body), body),
  ]
  for (const [name, path] of Object.entries(c.save ?? {})) saved[name] = path.split('.').reduce((v, k) => v?.[k], body)
  if (problems.length) failed++
  console.log(`${problems.length ? '✖' : '✔'} ${c.id}${problems.map(p => `\n    ${p}`).join('')}`)
}
console.log(`\n${cases.length - failed} of ${cases.length} match`)
process.exit(failed ? 1 : 0)
