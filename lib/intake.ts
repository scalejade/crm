// The website enquiry accepted by POST /api/v1/intake/website/. The limits match the website's
// own form rules. No imports, so tests can load this file directly.

const LIMITS = { email: 254, name: 120, organization: 160, description: 4000, budget_text: 60, timeline: 160, origin_path: 120 } as const
const MIN_DESCRIPTION = 20
/** Enough for every field at its limit, in any language. */
export const MAX_BODY_BYTES = 32_768

const INTENTS = ['project', 'partner']
const LOCALES = ['en', 'id']
export const INTAKE_SERVICES = ['enterprise_systems', 'applied_ai', 'data_integration', 'engineering_partnerships']
export const INTAKE_CURRENCIES = ['IDR', 'USD', 'SGD', 'MYR', 'AUD', 'EUR']
const FIELDS = ['submission_id', 'intent', 'locale', 'service', 'currency', ...Object.keys(LIMITS)]

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
const EMAIL = /^[^\s@<>"(),;:]+@[^\s@<>"(),;:]+\.[^\s@<>"(),;:.]{2,}$/
/** A page of the website without its locale prefix, query or fragment. */
const ORIGIN = /^\/(?:(?:about|blog|contact|insights|partners|portfolio|research|sectors|services)(?:\/[a-z0-9]+(?:-[a-z0-9]+)*)?)?$/

export type Intake = Record<string, string>
/** Field name → short reason. Never contains what the visitor typed. */
export type IntakeErrors = Record<string, string>

function clean(value: string, multiline: boolean): string {
  const text = value.replace(/\r\n?/g, '\n').replace(/[\u0000-\u0009\u000b-\u001f\u007f]/g, ' ')
  return (multiline ? text : text.replace(/\n/g, ' ')).trim()
}

export function validateIntake(body: Record<string, unknown>): { ok: true; intake: Intake } | { ok: false; errors: IntakeErrors } {
  const errors: IntakeErrors = {}
  const v: Intake = {}
  // Only known fields. An owner, stage, actor or price in here is refused, not ignored.
  if (Object.keys(body).some(k => !FIELDS.includes(k))) errors._ = 'unknown field'
  for (const k of FIELDS) {
    if (body[k] === undefined || body[k] === null) continue
    if (typeof body[k] !== 'string') { errors[k] = 'must be text'; continue }
    const text = clean(body[k], k === 'description')
    if (text) v[k] = text
  }
  if (v.submission_id) v.submission_id = v.submission_id.toLowerCase()
  if (v.email) v.email = v.email.toLowerCase()

  for (const k of ['submission_id', 'email', 'description', 'intent', 'locale']) if (!v[k] && !errors[k]) errors[k] = 'required'
  const check = (k: string, ok: boolean, reason: string) => { if (v[k] && !errors[k] && !ok) errors[k] = reason }
  check('submission_id', UUID.test(v.submission_id), 'must be a UUID')
  check('email', EMAIL.test(v.email), 'invalid')
  check('description', v.description?.length >= MIN_DESCRIPTION, 'too short')
  check('intent', INTENTS.includes(v.intent), 'invalid')
  check('locale', LOCALES.includes(v.locale), 'invalid')
  check('service', INTAKE_SERVICES.includes(v.service), 'invalid')
  check('currency', INTAKE_CURRENCIES.includes(v.currency), 'invalid')
  check('origin_path', ORIGIN.test(v.origin_path), 'invalid')
  if (v.budget_text && !v.currency && !errors.currency) errors.currency = 'required with budget_text'
  for (const [k, max] of Object.entries(LIMITS)) if (v[k]?.length > max) errors[k] = 'too long'

  return Object.keys(errors).length ? { ok: false, errors } : { ok: true, intake: v }
}
