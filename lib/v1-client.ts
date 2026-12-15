'use client'

import { supabase } from '@/lib/supabase'

/** Call the /api/v1 API from the dashboard as the signed-in user. */
export async function callV1<T = unknown>(path: string, body?: unknown, method = 'POST'): Promise<T> {
  const { data } = await supabase.auth.getSession()
  const token = data.session?.access_token
  if (!token) throw new Error('Not signed in')
  const res = await fetch(`/api/v1${path}`, {
    method,
    headers: {
      'content-type': 'application/json',
      authorization: `Bearer ${token}`,
      ...(method === 'GET' ? {} : { 'idempotency-key': crypto.randomUUID() }),
    },
    body: method === 'GET' || body === undefined ? undefined : JSON.stringify(body),
  })
  const json = await res.json().catch(() => ({}))
  if (!res.ok) throw new Error(json.error ?? `Request failed (${res.status})`)
  // Trailing-slash redirects are followed by fetch; nothing else to do here.
  return json as T
}
