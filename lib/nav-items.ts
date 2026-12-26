import {
  Users, Tag, Kanban, LayoutDashboard, Building2, Landmark, CalendarRange,
  HardDrive, FileCode2, Settings, FileText, Mail, Inbox, Target, BarChart3,
  type LucideIcon,
} from 'lucide-react'

export const NAV_GROUPS = ['Workspace', 'Sales', 'Relationships', 'Commercial', 'Intelligence', 'Operations'] as const
export type NavGroup = typeof NAV_GROUPS[number]

export interface NavItem {
  /** Stored in crm.nav_prefs: never rename. */
  key: string
  href: string
  label: string
  icon: LucideIcon
  group: NavGroup
  exact?: boolean
  // Tabs that can never be hidden (Settings — so users can always undo this).
  alwaysVisible?: boolean
  /** Shown to admins only. The database refuses these records to everyone else. */
  adminOnly?: boolean
}

export const NAV_ITEMS: NavItem[] = [
  { key: 'overview', href: '/dashboard', label: 'Overview', icon: LayoutDashboard, group: 'Workspace', exact: true },
  { key: 'inbox', href: '/dashboard/inbox', label: 'Inbox', icon: Inbox, group: 'Workspace' },
  { key: 'leads', href: '/dashboard/leads', label: 'Leads', icon: Target, group: 'Sales' },
  { key: 'pipeline', href: '/dashboard/pipeline', label: 'Pipeline', icon: Kanban, group: 'Sales' },
  { key: 'contacts', href: '/dashboard/contacts', label: 'Contacts', icon: Users, group: 'Relationships' },
  { key: 'companies', href: '/dashboard/companies', label: 'Companies', icon: Building2, group: 'Relationships' },
  { key: 'tags', href: '/dashboard/tags', label: 'Tags', icon: Tag, group: 'Relationships' },
  { key: 'finance', href: '/dashboard/finance', label: 'Finance', icon: Landmark, group: 'Commercial', adminOnly: true },
  { key: 'capacity', href: '/dashboard/capacity', label: 'Capacity', icon: CalendarRange, group: 'Commercial', adminOnly: true },
  { key: 'reports', href: '/dashboard/reports', label: 'Reports', icon: BarChart3, group: 'Intelligence' },
  { key: 'emails', href: '/dashboard/emails', label: 'Emails', icon: Mail, group: 'Operations' },
  { key: 'templates', href: '/dashboard/templates', label: 'Templates', icon: FileCode2, group: 'Operations' },
  { key: 'markdown', href: '/dashboard/md', label: 'Markdown', icon: FileText, group: 'Operations' },
  { key: 'storage', href: '/dashboard/storage', label: 'Storage', icon: HardDrive, group: 'Operations' },
  { key: 'settings', href: '/dashboard/settings', label: 'Settings', icon: Settings, group: 'Operations', alwaysVisible: true },
]

/** Items this user may see, grouped in order. Groups with nothing to show are left out. */
export function visibleNav(isTabVisible: (key: string) => boolean, isAdmin: boolean | null) {
  return NAV_GROUPS
    .map(group => ({
      group,
      items: NAV_ITEMS.filter(i => i.group === group && (!i.adminOnly || isAdmin) && (i.alwaysVisible || isTabVisible(i.key))),
    }))
    .filter(g => g.items.length > 0)
}

export function isActivePath(item: NavItem, pathname: string) {
  const path = pathname.replace(/\/+$/, '') || '/'
  return path === item.href || (!item.exact && path.startsWith(item.href + '/'))
}
