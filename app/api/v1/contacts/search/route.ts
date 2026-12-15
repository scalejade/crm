import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'

type Candidate = {
  contact: Record<string, unknown>
  match_reasons: string[]
  strength: 'strong' | 'weak'
}

/**
 * Resolve a person from identifiers. Strong matches: normalized email, E.164 phone,
 * WhatsApp id. Weak matches: company domain, name. A shared domain alone is never
 * treated as the same person; callers escalate when `ambiguous` is true.
 */
export const GET = route('contacts.search', async (req) => {
  await authenticate(req)
  const url = new URL(req.url)
  const email = url.searchParams.get('email')?.trim().toLowerCase()
  const phone = url.searchParams.get('phone')?.trim()
  const whatsapp = url.searchParams.get('whatsapp_id')?.trim()
  const domain = url.searchParams.get('domain')?.trim().toLowerCase().replace(/^(https?:\/\/)?(www\.)?/, '').split('/')[0]
  const name = url.searchParams.get('name')?.trim()
  if (!email && !phone && !whatsapp && !domain && !name) {
    throw new ApiError(422, 'Provide at least one of email, phone, whatsapp_id, domain, name')
  }

  const select = 'id, full_name, email, normalized_email, job_title, phone_e164, whatsapp_id, preferred_channel, language, time_zone, do_not_contact, dnc_scope, company_id, companies(id, name, domain, normalized_domain, country)'
  const found = new Map<string, Candidate>()
  const add = (rows: Record<string, unknown>[] | null, reason: string, strength: Candidate['strength']) => {
    for (const row of rows ?? []) {
      const id = row.id as string
      const c = found.get(id) ?? { contact: row, match_reasons: [], strength: 'weak' }
      c.match_reasons.push(reason)
      if (strength === 'strong') c.strength = 'strong'
      found.set(id, c)
    }
  }

  const client = db()
  const run = async (q: PromiseLike<{ data: unknown; error: { message: string; code?: string } | null }>) => {
    const { data, error } = await q
    if (error) throw dbError(error)
    return data as Record<string, unknown>[]
  }

  if (email) add(await run(client.from('contacts').select(select).eq('normalized_email', email).limit(20)), 'email', 'strong')
  if (phone) add(await run(client.from('contacts').select(select).eq('phone_e164', phone).limit(20)), 'phone', 'strong')
  if (whatsapp) add(await run(client.from('contacts').select(select).eq('whatsapp_id', whatsapp).limit(20)), 'whatsapp_id', 'strong')
  // Identifiers of contacts merged away in duplicate review still resolve to the kept contact.
  for (const [field, value, reason] of [['normalized_email', email, 'previous_email'], ['phone_e164', phone, 'previous_phone']] as const) {
    if (!value) continue
    const aliases = await run(client.from('record_aliases').select('kept_id').eq('entity', 'contact').eq(`snapshot->>${field}`, value).limit(20))
    const ids = [...new Set(aliases.map(a => a.kept_id as string))]
    if (ids.length) add(await run(client.from('contacts').select(select).in('id', ids)), reason, 'strong')
  }
  if (domain) {
    const companies = await run(client.from('companies').select('id').eq('normalized_domain', domain).limit(20))
    const ids = companies.map(c => c.id as string)
    if (ids.length) add(await run(client.from('contacts').select(select).in('company_id', ids).limit(50)), 'company_domain', 'weak')
  }
  if (name) {
    const safe = name.replace(/[%_\\]/g, m => '\\' + m)
    add(await run(client.from('contacts').select(select).ilike('full_name', `%${safe}%`).limit(20)), 'name', 'weak')
  }

  const candidates = [...found.values()].sort((a, b) =>
    (a.strength === b.strength ? b.match_reasons.length - a.match_reasons.length : a.strength === 'strong' ? -1 : 1))
  const strong = candidates.filter(c => c.strength === 'strong')
  const ambiguous = strong.length !== 1
  return {
    body: {
      data: candidates,
      resolved_contact_id: ambiguous ? null : (strong[0].contact.id as string),
      ambiguous,
      // Escalate to duplicate review when identifiers point at more than one person.
      escalate: strong.length > 1,
    },
  }
})
