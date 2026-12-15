// Runs once when a Next.js server instance starts.
// Creates the admin login from ADMIN_EMAIL / ADMIN_PASSWORD (if it doesn't exist yet) and
// links it to the `admin` team member, so you can sign in right after deploying.
export async function register() {
  if (process.env.NEXT_RUNTIME !== 'nodejs') return
  if (!process.env.ADMIN_EMAIL || !process.env.ADMIN_PASSWORD || !process.env.SUPABASE_SERVICE_ROLE_KEY) {
    console.warn('[admin] ADMIN_EMAIL, ADMIN_PASSWORD or SUPABASE_SERVICE_ROLE_KEY not set; admin account not created')
    return
  }
  try {
    const { adminUserId } = await import('@/lib/admin')
    const id = await adminUserId()
    console.log(`[admin] ready: ${process.env.ADMIN_EMAIL} (${id})`)
  } catch (e) {
    // Never block the server from starting; the next /api/v1 call retries.
    console.error('[admin] could not create or link the admin account:', e instanceof Error ? e.message : e)
  }
}
