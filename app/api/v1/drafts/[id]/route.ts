import type { NextRequest } from 'next/server'
import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/**
 * A draft with its current revision. The coordinator reads it to send a cold email that was edited
 * in the dashboard, so the text that leaves is exactly the text that was approved.
 */
export async function GET(req: NextRequest, ctx: RouteContext<'/api/v1/drafts/[id]'>) {
  const { id } = await ctx.params
  return route('drafts.get', async () => {
    requireKinds(await authenticate(req), 'human', 'service')
    const { data: draft, error } = await db().from('sales_drafts').select('*').eq('id', id).single()
    if (error) throw dbError(error)
    const { data: current, error: revErr } = await db().from('sales_draft_revisions').select('*')
      .eq('draft_id', id).eq('revision', draft.current_revision).single()
    if (revErr) throw dbError(revErr)
    return { body: { data: { ...draft, current } } }
  })(req)
}
