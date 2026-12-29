import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, pick, readJson, requireInt, route, ApiError } from '@/lib/api-v1'
import { CLASSIFICATION_FIELDS } from '@/lib/commercial'
import { deleteBlocker, erasedWith, HAS_MONEY, leadFacts, refusedForMoney } from '@/lib/lead-delete'
import { readLead } from '@/lib/lead-view'

const EDITABLE = [
  'title', 'company_id', 'contact_id', 'owner', 'project', 'geography', 'buyer_role', 'vendor_intent',
  'technical_fit', 'procurement_route', 'eligibility', 'deadline_at', 'unknowns', 'decision', 'decision_reason',
  'company_size', 'decision_maker_name', 'buying_signals', 'inferred_needs', 'relevant_service',
  'qualification_score', 'score_reasoning', 'recommended_action',
  ...CLASSIFICATION_FIELDS,
] as const

const STATUS_FOR_DECISION: Record<string, string> = {
  pursue: 'qualified', research: 'qualifying', monitor: 'monitor', skip: 'skipped',
}

/**
 * One exact lead with its evidence, contact, company, suppression and conversion. The id of a
 * lead merged away returns the lead it was merged into, with `resolved_from`.
 */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/leads/[id]'>) {
  const { id } = await ctx.params
  return route('leads.get', async () => {
    await authenticate(req)
    return { body: { data: await readLead(id) } }
  })(req)
}

/** Update qualification. Requires expected_version (optimistic concurrency). */
export async function PATCH(req: NextRequest, ctx: RouteContext<'/api/v1/leads/[id]'>) {
  const { id } = await ctx.params
  return route('leads.update', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    const expected = requireInt(body.expected_version, 'expected_version')
    const patch: Record<string, unknown> = pick(body, EDITABLE)
    if (!Object.keys(patch).length) throw new ApiError(422, `Provide at least one of ${EDITABLE.join(', ')}`)
    if (typeof patch.decision === 'string') {
      if (!body.decision_reason) throw new ApiError(422, 'decision_reason is required with decision')
      patch.status = STATUS_FOR_DECISION[patch.decision] ?? 'new'
    }

    // The brief is merged key by key, like deals. The version check below makes this safe.
    if (patch.commercial_brief !== undefined) {
      const brief = patch.commercial_brief
      if (!brief || typeof brief !== 'object' || Array.isArray(brief)) throw new ApiError(422, 'commercial_brief must be an object')
      const { data: cur, error: readErr } = await db().from('leads').select('commercial_brief').eq('id', id).maybeSingle()
      if (readErr) throw dbError(readErr)
      patch.commercial_brief = Object.fromEntries(Object.entries({ ...cur?.commercial_brief, ...brief }).filter(([, v]) => v !== null))
    }

    // An owner changes through one door, which moves the drafts and follow-ups and keeps the history.
    let from: string | null | undefined
    if ('owner' in patch) {
      from = (await db().from('leads').select('owner').eq('id', id).maybeSingle()).data?.owner
      if (from === patch.owner) from = undefined
      else if (caller.kind === 'service') throw new ApiError(403, 'Agents hand a conversation over with POST /conversations/transfer')
    }

    const { data, error } = await db().from('leads').update(patch).eq('id', id).eq('version', expected).select().maybeSingle()
    if (error) throw dbError(error)
    if (!data) {
      const { data: cur } = await db().from('leads').select('version').eq('id', id).maybeSingle()
      if (!cur) throw new ApiError(404, 'Lead not found')
      throw new ApiError(409, `Version conflict: expected ${expected}, current ${cur.version}`, { current_version: cur.version })
    }
    await audit(caller, 'lead', id, 'update', patch, body.reason as string | undefined)
    if (from !== undefined) await audit(caller, 'lead', id, 'handoff', { owner: { from, to: patch.owner } }, body.reason as string | undefined)
    return { body: { data } }
  })(req)
}

/**
 * Delete a lead with its evidence, activities, follow-ups and drafts. Admins only, never an agent.
 * The company, the contact and any opt-out stay. One statement, so it goes completely or not at all.
 */
export async function DELETE(req: NextRequest, ctx: RouteContext<'/api/v1/leads/[id]'>) {
  const { id } = await ctx.params
  return route('leads.delete', async () => {
    const caller = await authenticate(req)
    if (caller.kind !== 'human' || !caller.canApprove) throw new ApiError(403, 'Only an admin can delete a lead')
    const expected = requireInt((await readJson(req)).expected_version, 'expected_version')
    const facts = await leadFacts(db(), id).catch(e => { throw dbError(e) })
    if (!facts) throw new ApiError(404, 'Lead not found')
    const blocker = deleteBlocker(facts, Date.now())
    if (blocker) throw new ApiError(422, blocker)

    const { data, error } = await db().from('leads').delete().eq('id', id).eq('version', expected).is('deal_id', null).select('id').maybeSingle()
    // Costs and hours are not readable here; their foreign keys refuse the delete.
    if (error && refusedForMoney(error)) throw new ApiError(422, HAS_MONEY)
    if (error) throw dbError(error)
    if (!data) throw new ApiError(409, 'This lead changed in the meantime. Refresh and try again.')

    const erased = erasedWith(facts)
    const { title, status, source_name } = facts.lead
    await audit(caller, 'lead', id, 'delete', { title, status, source_name, erased })
    // An open question whether this lead is a duplicate has nothing left to decide.
    const { error: reviewErr } = await db().from('duplicate_reviews').delete()
      .eq('entity', 'lead').eq('status', 'open').or(`record_a.eq.${id},record_b.eq.${id}`)
    if (reviewErr) console.error('duplicate_reviews cleanup failed', reviewErr)
    return { body: { data: { id, erased } } }
  })(req)
}
