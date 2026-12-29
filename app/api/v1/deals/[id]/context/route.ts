import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, requireDeliveryDeal, route, ApiError } from '@/lib/api-v1'
import { isDelivery } from '@/lib/agent-scope'

/** Everything an agent needs to act on one opportunity, plus the version to send back on writes. */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/deals/[id]/context'>) {
  const { id } = await ctx.params
  return route('deals.context', async () => {
    const caller = await authenticate(req)
    await requireDeliveryDeal(caller, id)
    const client = db()
    const activityLimit = Math.min(Number(new URL(req.url).searchParams.get('activities') ?? 20) || 20, 100)

    const { data: deal, error } = await client
      .from('deals')
      .select('*, companies(*), deal_participants(role, is_primary, contacts(id, full_name, email, job_title, phone_e164, preferred_channel, language, time_zone, do_not_contact, dnc_scope))')
      .eq('id', id).maybeSingle()
    if (error) throw dbError(error)
    if (!deal) throw new ApiError(404, 'Deal not found')

    const [activities, followUps, drafts, assessments, proposals, history, lead, handoff, handoffs] = await Promise.all([
      client.from('activities').select('*').eq('deal_id', id).order('occurred_at', { ascending: false }).limit(activityLimit),
      client.from('follow_ups').select('*').eq('deal_id', id).in('status', ['open', 'paused']).order('due_at'),
      client.from('sales_drafts').select('*, sales_draft_revisions(*), approvals(*)').eq('deal_id', id).not('status', 'in', '(sent,cancelled)'),
      client.from('deal_assessments').select('*').eq('deal_id', id).order('revision', { ascending: false }),
      client.from('proposals').select('*').eq('deal_id', id).order('revision', { ascending: false }),
      client.from('deal_stage_history').select('*').eq('deal_id', id).order('changed_at'),
      deal.lead_id
        ? client.from('leads').select('*, lead_evidence(*), website_enquiries(intent, locale, service, origin_path, organization, budget_text, currency, timeline, received_at)').eq('id', deal.lead_id).maybeSingle()
        : Promise.resolve({ data: null, error: null }),
      client.from('delivery_handoffs').select('*').eq('deal_id', id).maybeSingle(),
      client.rpc('conversation_handoffs', { p_lead: deal.lead_id ?? null, p_deal: id }),
    ])
    for (const r of [activities, followUps, drafts, assessments, proposals, history, lead, handoff, handoffs]) if (r.error) throw dbError(r.error)

    // Keep only the current revision of each draft and the latest assessment per kind.
    const currentDrafts = (drafts.data ?? []).map((d: Record<string, unknown> & { sales_draft_revisions: { revision: number }[]; approvals: { revision: number }[] }) => ({
      ...d,
      sales_draft_revisions: undefined,
      current: d.sales_draft_revisions.find(r => r.revision === d.current_revision) ?? null,
      approvals: d.approvals.filter(a => a.revision === d.current_revision),
    }))
    const latest = new Map<string, unknown>()
    for (const a of assessments.data ?? []) if (!latest.has(a.kind)) latest.set(a.kind, a)

    // Delivery needs what was agreed, not the price, the sales conversation or the lead behind it.
    if (isDelivery(caller)) {
      return {
        body: {
          data: {
            deal: { id: deal.id, title: deal.title, stage: deal.stage, company: deal.companies && { id: deal.companies.id, name: deal.companies.name } },
            version: deal.version,
            activities: (activities.data ?? []).filter(a => a.direction === 'internal' && a.kind === 'note'),
            open_follow_ups: (followUps.data ?? []).filter(f => f.owner === 'daniel'),
            assessments: latest.has('technical') ? { technical: latest.get('technical') } : {},
            delivery_handoff: handoff.data,
          },
        },
      }
    }

    return {
      body: {
        data: {
          deal,
          version: deal.version,
          lead: lead.data,
          activities: activities.data,
          open_follow_ups: followUps.data,
          drafts: currentDrafts,
          assessments: Object.fromEntries(latest),
          proposals: proposals.data,
          stage_history: history.data,
          handoffs: handoffs.data,
          delivery_handoff: handoff.data,
        },
      },
    }
  })(req)
}
