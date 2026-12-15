import { authenticate, db, dbError, route, ApiError } from '@/lib/api-v1'

/**
 * Pipeline metrics. Each metric has `count` and the `records` behind it; money is
 * grouped by currency. Optional ?from=&to= (ISO dates) bound the period.
 */
export const GET = route('reports.get', async (req) => {
  await authenticate(req)
  const url = new URL(req.url)
  const from = url.searchParams.get('from')
  const to = url.searchParams.get('to')
  for (const [k, v] of [['from', from], ['to', to]] as const) {
    if (v && Number.isNaN(Date.parse(v))) throw new ApiError(422, `${k} must be an ISO date`)
  }
  const { data, error } = await db().rpc('sales_report', { p_from: from, p_to: to })
  if (error) throw dbError(error)
  return { body: { data } }
})
