'use client'

import { useEffect } from 'react'
import { usePathname } from 'next/navigation'
import { useBranding } from '@/lib/branding-context'
import { NAV_ITEMS } from '@/lib/nav-items'

// Pages that aren't sidebar tabs.
const EXTRA_TITLES: Record<string, string> = {
  '/dashboard/deals': 'Deal',
  '/dashboard/contacts/profile': 'Contact',
  '/dashboard/companies/detail': 'Company',
  '/dashboard/developer': 'Developer',
  '/dashboard/wikis': 'Wikis',
  '/auth/login': 'Log in',
  '/auth/signup': 'Sign up',
  '/docs': 'API Docs',
  '/docs/v1': 'Agent API v1',
}

function pageTitle(pathname: string): string | null {
  const path = pathname.replace(/\/+$/, '') || '/'
  if (EXTRA_TITLES[path]) return EXTRA_TITLES[path]
  // Longest matching sidebar tab (so /dashboard/contacts beats /dashboard).
  const tab = [...NAV_ITEMS]
    .sort((a, b) => b.href.length - a.href.length)
    .find(i => (i.exact ? path === i.href : path === i.href || path.startsWith(i.href + '/')))
  return tab?.label ?? null
}

/** Keeps the browser tab title as "<Page> · <Company name from Settings>". */
export function DocumentTitle() {
  const pathname = usePathname()
  const { companyName } = useBranding()
  useEffect(() => {
    const page = pageTitle(pathname)
    document.title = page ? `${page} · ${companyName}` : companyName
  }, [pathname, companyName])
  return null
}
