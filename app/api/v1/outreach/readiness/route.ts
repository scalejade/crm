import { authenticate, db, dbError, requireKinds, route } from '@/lib/api-v1'

/** What is in place, what is missing and who has to fix it. For people: it holds addresses. */
export const GET = route('outreach.readiness', async (req) => {
  requireKinds(await authenticate(req), 'human')
  const [{ data, error }, reports] = await Promise.all([db().rpc('outreach_readiness'), db().rpc('outreach_reports')])
  if (error ?? reports.error) throw dbError((error ?? reports.error)!)
  // Whether the secret is there, never the secret.
  return { body: { data: { ...(data as object), reports: { ...(reports.data as object), configured: !!process.env.BULKO_WEBHOOK_SECRET } } } }
})
