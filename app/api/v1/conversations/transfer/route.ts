import { authenticate, db, dbError, pick, readJson, requireFields, requireKinds, route, ApiError } from '@/lib/api-v1'

/**
 * Hand one conversation (a lead or a deal) to another agent that writes to buyers. One transaction moves the owner
 * and the open follow-ups, withdraws what the previous owner had open and records who had it before. The database
 * decides who may do that. Nothing is sent to the buyer. Repeating it changes nothing (`changed: false`).
 */
export const POST = route('conversations.transfer', async (req) => {
  const caller = await authenticate(req)
  requireKinds(caller, 'service', 'human')
  const body = await readJson(req)
  requireFields(body, 'to', 'reason')
  if (!body.lead_id && !body.deal_id) throw new ApiError(422, 'Send lead_id or deal_id')
  const { data, error } = await db().rpc('transfer_conversation', {
    p: pick(body, ['lead_id', 'deal_id', 'to', 'kind', 'reason']),
    p_actor: caller.actor, p_initiator: caller.initiator, p_task_ref: caller.taskRef,
  })
  if (error) throw dbError(error)
  return { body: { data } }
})
