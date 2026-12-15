import type { NextRequest } from 'next/server'
import { authenticate, audit, db, dbError, readJson, requireInt, route, ApiError } from '@/lib/api-v1'
import { validateRevision } from '@/lib/drafts'

/**
 * Save a new immutable revision. Send `revision` = current_revision + 1.
 * Every approval of an older revision expires automatically.
 */
export async function POST(req: NextRequest, ctx: RouteContext<'/api/v1/drafts/[id]/revisions'>) {
  const { id } = await ctx.params
  return route('drafts.revise', async () => {
    const caller = await authenticate(req)
    if (caller.kind === 'lark') throw new ApiError(403, 'Not allowed for this caller')
    const body = await readJson(req)
    const revision = requireInt(body.revision, 'revision')
    const content = validateRevision(body)

    const { data, error } = await db().from('sales_draft_revisions')
      .insert({ ...content, draft_id: id, revision, created_by: caller.actor, task_ref: caller.taskRef })
      .select().single()
    if (error) throw dbError(error)
    await audit(caller, 'sales_draft', id, 'revise', { revision, change_note: content.change_note })
    const { data: draft } = await db().from('sales_drafts').select('*').eq('id', id).single()
    return { status: 201, body: { data: { ...draft, current: data } } }
  })(req)
}
