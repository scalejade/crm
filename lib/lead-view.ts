import { ApiError, db, dbError } from '@/lib/api-v1'

const SELECT = `*, lead_evidence(*),
  company:companies(id, name, domain, country, industry, size_range),
  contact:contacts(id, full_name, email, job_title, linkedin_url, phone_e164, preferred_channel, language, time_zone, do_not_contact, dnc_scope, dnc_at),
  website_enquiries(intent, locale, service, origin_path, organization, budget_text, currency, timeline, received_at)`

/** One lead by id, following duplicate merges. Throws 404 when neither exists. */
export async function readLead(id: string) {
  const { data: current, error: idErr } = await db().rpc('resolve_lead', { p_id: id })
  if (idErr) throw dbError(idErr)
  if (!current) throw new ApiError(404, 'Lead not found')
  const { data, error } = await db().from('leads').select(SELECT).eq('id', current as unknown as string).single()
  if (error) throw dbError(error)
  // leads and deals reference each other, so the deal is read separately rather than embedded.
  const { data: deal, error: dealErr } = data.deal_id
    ? await db().from('deals').select('id, title, stage, owner, version').eq('id', data.deal_id).maybeSingle() : { data: null, error: null }
  if (dealErr) throw dbError(dealErr)
  const { data: handoffs, error: handErr } = await db().rpc('conversation_handoffs', { p_lead: data.id, p_deal: data.deal_id ?? null })
  if (handErr) throw dbError(handErr)
  const contact = data.contact as unknown as { do_not_contact: boolean; dnc_scope: string | null; dnc_at: string | null } | null
  return {
    ...data,
    deal,
    handoffs,
    suppression: { suppressed: !!contact?.do_not_contact, scope: contact?.do_not_contact ? contact.dnc_scope ?? 'all' : null, since: contact?.dnc_at ?? null },
    ...(data.id !== id && { resolved_from: id }),
  }
}
