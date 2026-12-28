'use client'

import { useEffect, useState, useCallback, useRef } from 'react'
import { supabase } from '@/lib/supabase'
import { useAuth } from '@/lib/auth-context'
import { useBranding } from '@/lib/branding-context'
import { usePreferences } from '@/lib/preferences-context'
import type { UserProfile, SmtpConfig } from '@/types/database'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { ColdSettings } from '@/components/crm/cold-settings'
import { OutreachSettings } from '@/components/crm/outreach-settings'
import { Tabs, TabsList, TabsTrigger, TabsContent } from '@/components/ui/tabs'
import { Select } from '@/components/ui/select'
import { RowActions } from '@/components/ui/dropdown-menu'
import { IntegrationsPanel } from '@/components/integrations/integrations-panel'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'
import { callV1 } from '@/lib/v1-client'
import { cn } from '@/lib/utils'
import { toast } from 'sonner'
import {
  Users, Settings, Loader2, Mail, Server, Lock,
  CheckCircle2, Eye, EyeOff, Building2, Upload, Trash2, Image as ImageIcon, Clock, SlidersHorizontal, PanelLeft,
  Pencil, Ban, ShieldCheck, Plus, Power, PowerOff, MailQuestion, PlugZap,
} from 'lucide-react'
import { useNavPrefs } from '@/lib/nav-prefs-context'
import { useIsAdmin } from '@/lib/role-context'
import { NAV_ITEMS } from '@/lib/nav-items'
import { format } from 'date-fns'

// ─── Users tab ───────────────────────────────────────────────────────────────

interface TeamMember {
  key: string
  display_name: string
  title: string
  kind: 'human' | 'agent'
  runtime: 'codex' | 'claude_code' | null
  can_approve: boolean
  auth_user_id: string | null
  lark_user_id: string | null
  active: boolean
}

type Role = 'admin' | 'member' | 'none'
const ROLE_OPTIONS = [
  { value: 'admin', label: 'Admin' },
  { value: 'member', label: 'Member' },
  { value: 'none', label: 'No role' },
]
const ROLE_LABEL: Record<Role, string> = { admin: 'Admin', member: 'Member', none: 'No role' }
const RUNTIME_OPTIONS = [
  { value: 'codex', label: 'Codex' },
  { value: 'claude_code', label: 'Claude Code' },
]
const runtimeLabel = (r: TeamMember['runtime']) => r === 'claude_code' ? 'Claude Code' : r === 'codex' ? 'Codex' : '—'

// team_members and the role functions are not in types/database.ts, so use an untyped client.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
const crmDb = () => supabase.schema('crm' as never) as any

const roleOf = (m?: TeamMember): Role => !m || !m.active ? 'none' : m.can_approve ? 'admin' : 'member'

// Every row uses the same three columns so controls line up: who · role/status · actions.
const ROW = 'grid grid-cols-[minmax(0,1fr)_9.5rem_2.25rem] items-center gap-4 px-4 py-3'

function Pill({ children, tone = 'zinc' }: { children: React.ReactNode; tone?: 'zinc' | 'indigo' | 'red' }) {
  const tones = {
    zinc: 'text-zinc-400 border-zinc-700',
    indigo: 'bg-indigo-900/40 text-indigo-300 border-indigo-800/50',
    red: 'bg-red-950/40 text-red-400 border-red-800/50',
  }
  return <span className={cn('text-[11px] leading-none border rounded-full px-2 py-1 shrink-0', tones[tone])}>{children}</span>
}

function Avatar({ text, muted }: { text: string; muted?: boolean }) {
  return (
    <div className={cn('w-9 h-9 rounded-full flex items-center justify-center text-sm font-semibold shrink-0',
      muted ? 'bg-zinc-800 text-zinc-300' : 'bg-indigo-700 text-white')}>
      {text[0]?.toUpperCase()}
    </div>
  )
}

function UserRow({ profile, member, isAdmin, isYou, onEdit, onBan, onChanged }: {
  profile: UserProfile; member?: TeamMember; isAdmin: boolean; isYou: boolean
  onEdit: () => void; onBan: () => void; onChanged: () => void
}) {
  const role = roleOf(member)
  const banned = !!profile.banned_at
  const [busy, setBusy] = useState(false)

  const setRole = async (next: string) => {
    if (next === role) return
    setBusy(true)
    const { error } = await crmDb().rpc('set_user_role', { p_user: profile.id, p_role: next })
    setBusy(false)
    if (error) toast.error(error.message)
    else { toast.success(`Role changed to ${ROLE_LABEL[next as Role]}`); onChanged() }
  }

  return (
    <div className={cn(ROW, banned && 'opacity-60')}>
      <div className="flex items-center gap-3 min-w-0">
        <Avatar text={profile.email} muted={role === 'none'} />
        <div className="min-w-0">
          <div className="flex items-center gap-2 min-w-0">
            <p className="text-sm font-medium text-zinc-100 truncate">
              {member && role !== 'none' ? member.display_name : profile.email}
            </p>
            {isYou && <Pill tone="indigo">you</Pill>}
            {banned && <Pill tone="red">banned</Pill>}
            {member?.can_approve && member.lark_user_id && role === 'admin' && <Pill>Lark</Pill>}
          </div>
          <p className="text-xs text-zinc-500 truncate">
            {member && role !== 'none' ? `${member.title} · ${profile.email}` : `Joined ${format(new Date(profile.created_at), 'MMM d, yyyy')}`}
          </p>
        </div>
      </div>

      {isAdmin && !banned ? (
        <Select size="sm" aria-label={`Role for ${profile.email}`} value={role} onValueChange={setRole}
          options={ROLE_OPTIONS} disabled={busy} />
      ) : (
        <span className={cn('text-sm', role === 'none' ? 'text-zinc-600' : 'text-zinc-300')}>{banned ? 'Banned' : ROLE_LABEL[role]}</span>
      )}

      {isAdmin ? (
        <RowActions label={`Actions for ${profile.email}`} actions={[
          { label: 'Edit name & title', icon: Pencil, onSelect: onEdit, disabled: role === 'none' || banned },
          ...(isYou ? [] : [banned
            ? { label: 'Unban', icon: ShieldCheck, onSelect: onBan }
            : { label: 'Ban', icon: Ban, onSelect: onBan, destructive: true }]),
        ]} />
      ) : <span />}
    </div>
  )
}

function AgentRow({ agent, isAdmin, onEdit, onChanged }: { agent: TeamMember; isAdmin: boolean; onEdit: () => void; onChanged: () => void }) {
  const toggle = async () => {
    const { error } = await crmDb().rpc('upsert_agent', {
      p_key: agent.key, p_display_name: agent.display_name, p_title: agent.title, p_runtime: agent.runtime ?? 'codex', p_active: !agent.active,
    })
    if (error) toast.error(error.message)
    else { toast.success(agent.active ? `${agent.display_name} turned off` : `${agent.display_name} turned on`); onChanged() }
  }
  return (
    <div className={cn(ROW, !agent.active && 'opacity-60')}>
      <div className="flex items-center gap-3 min-w-0">
        <Avatar text={agent.display_name} muted />
        <div className="min-w-0">
          <div className="flex items-center gap-2 min-w-0">
            <p className="text-sm font-medium text-zinc-100 truncate">{agent.display_name}</p>
            <span className="text-xs text-zinc-500 font-mono">{agent.key}</span>
            {!agent.active && <Pill>off</Pill>}
          </div>
          <p className="text-xs text-zinc-500 truncate">{agent.title}</p>
        </div>
      </div>
      <span className="text-sm text-zinc-300">{runtimeLabel(agent.runtime)}</span>
      {isAdmin ? (
        <RowActions label={`Actions for ${agent.display_name}`} actions={[
          { label: 'Edit', icon: Pencil, onSelect: onEdit },
          agent.active
            ? { label: 'Turn off', icon: PowerOff, onSelect: toggle, destructive: true }
            : { label: 'Turn on', icon: Power, onSelect: toggle },
        ]} />
      ) : <span />}
    </div>
  )
}

function EditMemberDialog({ target, onClose, onSaved }: {
  target: { profile: UserProfile; member: TeamMember } | null; onClose: () => void; onSaved: () => void
}) {
  return (
    <Dialog open={!!target} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-md">
        {target && <EditMemberForm key={target.member.key} target={target} onClose={onClose} onSaved={onSaved} />}
      </DialogContent>
    </Dialog>
  )
}

function EditMemberForm({ target, onClose, onSaved }: {
  target: { profile: UserProfile; member: TeamMember }; onClose: () => void; onSaved: () => void
}) {
  const [name, setName] = useState(target.member.display_name)
  const [title, setTitle] = useState(target.member.title)
  const [lark, setLark] = useState(target.member.lark_user_id ?? '')
  const [busy, setBusy] = useState(false)
  const isAdmin = roleOf(target.member) === 'admin'

  const save = async () => {
    setBusy(true)
    try {
      const { error } = await crmDb().rpc('set_user_role', {
        p_user: target.profile.id, p_role: roleOf(target.member), p_display_name: name, p_title: title,
      })
      if (error) throw new Error(error.message)
      if (lark.trim() !== (target.member.lark_user_id ?? '')) {
        await callV1(`/admin/members/${target.member.key}/lark`, { lark_user_id: lark.trim() || null }, 'PUT')
      }
      toast.success('Saved'); onSaved(); onClose()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }

  return (
    <>
        <DialogHeader><DialogTitle>Edit team member</DialogTitle></DialogHeader>
        <p className="text-xs text-zinc-500 -mt-2 mb-4">{target.profile.email}</p>
        <div className="space-y-3">
          <div className="space-y-1.5"><Label>Name</Label><Input value={name} onChange={e => setName(e.target.value)} placeholder="Bisma" /></div>
          <div className="space-y-1.5"><Label>Title</Label><Input value={title} onChange={e => setTitle(e.target.value)} placeholder="Founder" /></div>
          <div className="space-y-1.5">
            <Label>Lark ID</Label>
            <Input value={lark} onChange={e => setLark(e.target.value)} placeholder="ou_…" className="font-mono" />
            <p className="text-xs text-zinc-500">
              {isAdmin
                ? 'Their Lark open_id. With it, this admin can approve or decline from Lark cards. Leave empty to approve only in the CRM.'
                : 'Only admins can approve from Lark. Saved now, it takes effect once this person is an admin.'}
            </p>
          </div>
        </div>
        <div className="flex justify-end gap-2 mt-6">
          <Button variant="ghost" onClick={onClose}>Cancel</Button>
          <Button onClick={save} disabled={busy}>{busy && <Loader2 className="w-4 h-4 animate-spin" />} Save</Button>
        </div>
    </>
  )
}

function BanDialog({ profile, onClose, onDone }: { profile: UserProfile | null; onClose: () => void; onDone: () => void }) {
  const [busy, setBusy] = useState(false)
  const banned = !!profile?.banned_at
  const confirmBan = async () => {
    if (!profile) return
    setBusy(true)
    try {
      await callV1(`/admin/users/${profile.id}/ban`, { banned: !banned })
      toast.success(banned ? 'User unbanned' : 'User banned')
      onDone(); onClose()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(false)
    }
  }
  return (
    <Dialog open={!!profile} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-md">
        <DialogHeader><DialogTitle>{banned ? 'Unban user?' : 'Ban user?'}</DialogTitle></DialogHeader>
        <p className="text-sm text-zinc-300">{profile?.email}</p>
        <p className="text-sm text-zinc-500 mt-2">
          {banned
            ? 'They can sign in again but have no role until you give them one.'
            : 'They can no longer sign in and lose their role. A session that is already open ends within about an hour.'}
        </p>
        <div className="flex justify-end gap-2 mt-6">
          <Button variant="ghost" onClick={onClose}>Cancel</Button>
          <Button onClick={confirmBan} disabled={busy}
            className={banned ? '' : 'bg-red-600 hover:bg-red-500 text-white'}>
            {busy && <Loader2 className="w-4 h-4 animate-spin" />}{banned ? 'Unban' : 'Ban user'}
          </Button>
        </div>
      </DialogContent>
    </Dialog>
  )
}

function AgentDialog({ open, agent, onClose, onSaved }: { open: boolean; agent: TeamMember | null; onClose: () => void; onSaved: () => void }) {
  return (
    <Dialog open={open} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-md">
        {open && <AgentForm key={agent?.key ?? 'new'} agent={agent} onClose={onClose} onSaved={onSaved} />}
      </DialogContent>
    </Dialog>
  )
}

function AgentForm({ agent, onClose, onSaved }: { agent: TeamMember | null; onClose: () => void; onSaved: () => void }) {
  const isNew = !agent
  const [f, setF] = useState({ key: agent?.key ?? '', name: agent?.display_name ?? '', title: agent?.title ?? '', runtime: agent?.runtime ?? 'codex' })
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(p => ({ ...p, [k]: v }))

  const save = async () => {
    setBusy(true)
    const { error } = await crmDb().rpc('upsert_agent', {
      p_key: f.key.trim().toLowerCase(), p_display_name: f.name, p_title: f.title, p_runtime: f.runtime, p_active: agent?.active ?? true,
    })
    setBusy(false)
    if (error) { toast.error(error.message); return }
    toast.success(isNew ? 'Agent added' : 'Saved'); onSaved(); onClose()
  }

  return (
    <>
        <DialogHeader><DialogTitle>{isNew ? 'Add AI agent' : `Edit ${agent?.display_name}`}</DialogTitle></DialogHeader>
        <div className="space-y-3">
          <div className="space-y-1.5">
            <Label>Key</Label>
            <Input className="font-mono" value={f.key} onChange={e => set('key', e.target.value)} placeholder="raka" disabled={!isNew} />
            <p className="text-xs text-zinc-500">{isNew ? 'Lowercase, used by the agent service as X-Actor. Cannot be changed later.' : 'Keys cannot be changed.'}</p>
          </div>
          <div className="space-y-1.5"><Label>Name</Label><Input value={f.name} onChange={e => set('name', e.target.value)} placeholder="Raka Wijaya" /></div>
          <div className="space-y-1.5"><Label>Title</Label><Input value={f.title} onChange={e => set('title', e.target.value)} placeholder="Business Development Representative" /></div>
          <div className="space-y-1.5"><Label>Runtime</Label><Select value={f.runtime} onValueChange={v => set('runtime', v)} options={RUNTIME_OPTIONS} /></div>
        </div>
        <div className="flex justify-end gap-2 mt-6">
          <Button variant="ghost" onClick={onClose}>Cancel</Button>
          <Button onClick={save} disabled={busy}>{busy && <Loader2 className="w-4 h-4 animate-spin" />}{isNew ? 'Add agent' : 'Save'}</Button>
        </div>
    </>
  )
}

function UsersTab() {
  const { user: currentUser } = useAuth()
  const [profiles, setProfiles] = useState<UserProfile[]>([])
  const [team, setTeam] = useState<TeamMember[]>([])
  const [loading, setLoading] = useState(true)
  const [editing, setEditing] = useState<{ profile: UserProfile; member: TeamMember } | null>(null)
  const [banTarget, setBanTarget] = useState<UserProfile | null>(null)
  const [agentDialog, setAgentDialog] = useState<{ open: boolean; agent: TeamMember | null }>({ open: false, agent: null })

  const load = useCallback(async () => {
    const [p, t] = await Promise.all([
      supabase.schema('crm').from('user_profiles').select('*').order('created_at', { ascending: true }),
      crmDb().from('team_members').select('key, display_name, title, kind, runtime, can_approve, auth_user_id, lark_user_id, active').order('key'),
    ])
    if (p.error) toast.error(p.error.message)
    else setProfiles(p.data ?? [])
    if (t.error) toast.error(t.error.message)
    else setTeam(t.data ?? [])
    setLoading(false)
  }, [])

  useEffect(() => { load() }, [load])

  if (loading) {
    return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
  }

  const memberFor = (userId: string) => team.find(m => m.auth_user_id === userId && m.kind === 'human')
  const isAdmin = roleOf(currentUser ? memberFor(currentUser.id) : undefined) === 'admin'
  const agents = team.filter(m => m.kind === 'agent')

  return (
    <div className="space-y-8">
      <section className="space-y-2">
        <div className="flex items-end justify-between">
          <div>
            <h3 className="text-sm font-semibold text-zinc-100">People</h3>
            <p className="text-xs text-zinc-500">
              {profiles.length} login{profiles.length !== 1 ? 's' : ''} · {isAdmin ? 'admins approve and manage roles' : 'only an admin can change roles'}
            </p>
          </div>
        </div>
        <div className="bg-zinc-900 border border-zinc-800 rounded-xl divide-y divide-zinc-800">
          {profiles.map(p => {
            const member = memberFor(p.id)
            return (
              <UserRow key={p.id} profile={p} member={member} isAdmin={isAdmin} isYou={p.id === currentUser?.id}
                onEdit={() => member && setEditing({ profile: p, member })} onBan={() => setBanTarget(p)} onChanged={load} />
            )
          })}
        </div>
      </section>

      <section className="space-y-2">
        <div className="flex items-end justify-between">
          <div>
            <h3 className="text-sm font-semibold text-zinc-100">AI sales team</h3>
            <p className="text-xs text-zinc-500">{agents.length} agent{agents.length !== 1 ? 's' : ''} · used by the agent service</p>
          </div>
          {isAdmin && (
            <Button size="sm" variant="outline" onClick={() => setAgentDialog({ open: true, agent: null })}>
              <Plus className="w-3.5 h-3.5" /> Add agent
            </Button>
          )}
        </div>
        <div className="bg-zinc-900 border border-zinc-800 rounded-xl divide-y divide-zinc-800">
          {agents.length === 0 && <p className="px-4 py-6 text-center text-xs text-zinc-600">No agents yet.</p>}
          {agents.map(a => (
            <AgentRow key={a.key} agent={a} isAdmin={isAdmin} onChanged={load}
              onEdit={() => setAgentDialog({ open: true, agent: a })} />
          ))}
        </div>
      </section>

      <EditMemberDialog target={editing} onClose={() => setEditing(null)} onSaved={load} />
      <BanDialog profile={banTarget} onClose={() => setBanTarget(null)} onDone={load} />
      <AgentDialog open={agentDialog.open} agent={agentDialog.agent} onClose={() => setAgentDialog({ open: false, agent: null })} onSaved={load} />
    </div>
  )
}

// ─── SMTP tab ─────────────────────────────────────────────────────────────────

function SmtpTab() {
  const { user } = useAuth()
  const [config, setConfig] = useState<SmtpConfig | null>(null)
  const [loading, setLoading] = useState(true)
  const [saving, setSaving] = useState(false)
  const [testing, setTesting] = useState(false)
  const [showPassword, setShowPassword] = useState(false)

  const [host, setHost] = useState('')
  const [port, setPort] = useState('587')
  const [secure, setSecure] = useState(false)
  const [username, setUsername] = useState('')
  const [password, setPassword] = useState('')
  const [fromName, setFromName] = useState('')
  const [fromEmail, setFromEmail] = useState('')

  const fetchConfig = useCallback(async () => {
    if (!user) return
    const { data } = await supabase.schema('crm')
      .from('smtp_configs')
      .select('*')
      .eq('user_id', user.id)
      .maybeSingle()
    if (data) {
      setConfig(data)
      setHost(data.host)
      setPort(String(data.port))
      setSecure(data.secure)
      setUsername(data.username)
      setPassword(data.password)
      setFromName(data.from_name)
      setFromEmail(data.from_email)
    }
    setLoading(false)
  }, [user])

  useEffect(() => { fetchConfig() }, [fetchConfig])

  const handleSave = async () => {
    if (!user) return
    setSaving(true)
    const payload = {
      host: host.trim(),
      port: parseInt(port) || 587,
      secure,
      username: username.trim(),
      password,
      from_name: fromName.trim(),
      from_email: fromEmail.trim(),
      updated_at: new Date().toISOString(),
    }
    if (config) {
      const { error } = await supabase.schema('crm').from('smtp_configs').update(payload).eq('id', config.id)
      if (error) toast.error(error.message)
      else { toast.success('SMTP settings saved'); fetchConfig() }
    } else {
      const { error } = await supabase.schema('crm').from('smtp_configs').insert({ ...payload, user_id: user.id })
      if (error) toast.error(error.message)
      else { toast.success('SMTP settings saved'); fetchConfig() }
    }
    setSaving(false)
  }

  const handleTest = async () => {
    if (!user) return
    if (!host || !username || !password) {
      toast.error('Fill in host, username and password first')
      return
    }
    setTesting(true)
    try {
      const { error } = await supabase.functions.invoke('send-custom-email', {
        body: {
          to: user.email,
          subject: 'CRM SMTP Test',
          htmlContent: '<p>Your SMTP configuration is working correctly.</p>',
          smtpOverride: { host, port: parseInt(port) || 587, secure, username, password, fromName, fromEmail },
        },
      })
      if (error) throw error
      toast.success(`Test email sent to ${user.email}`)
    } catch (err: unknown) {
      toast.error(err instanceof Error ? err.message : 'Test failed')
    }
    setTesting(false)
  }

  if (loading) {
    return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
  }

  return (
    <div className="space-y-6 max-w-xl">
      {config && (
        <div className="flex items-center gap-2 text-xs text-emerald-400 bg-emerald-900/20 border border-emerald-800/40 rounded-lg px-3 py-2">
          <CheckCircle2 className="w-3.5 h-3.5 shrink-0" />
          SMTP configured
        </div>
      )}

      <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
        <div className="space-y-1.5 sm:col-span-2">
          <Label className="flex items-center gap-1.5"><Server className="w-3.5 h-3.5" /> SMTP Host</Label>
          <Input value={host} onChange={e => setHost(e.target.value)} placeholder="smtp.gmail.com" />
        </div>

        <div className="space-y-1.5">
          <Label>Port</Label>
          <Input
            type="number"
            value={port}
            onChange={e => setPort(e.target.value)}
            placeholder="587"
          />
        </div>

        <div className="space-y-1.5">
          <Label>Security</Label>
          <div className="flex items-center gap-3 h-10">
            <label className="flex items-center gap-2 cursor-pointer">
              <input
                type="radio"
                checked={!secure}
                onChange={() => { setSecure(false); if (port === '465') setPort('587') }}
                className="accent-indigo-500"
              />
              <span className="text-sm text-zinc-300">STARTTLS (587)</span>
            </label>
            <label className="flex items-center gap-2 cursor-pointer">
              <input
                type="radio"
                checked={secure}
                onChange={() => { setSecure(true); setPort('465') }}
                className="accent-indigo-500"
              />
              <span className="text-sm text-zinc-300">SSL/TLS (465)</span>
            </label>
          </div>
        </div>

        <div className="space-y-1.5">
          <Label className="flex items-center gap-1.5"><Mail className="w-3.5 h-3.5" /> Username</Label>
          <Input value={username} onChange={e => setUsername(e.target.value)} placeholder="you@gmail.com" autoComplete="off" />
        </div>

        <div className="space-y-1.5">
          <Label className="flex items-center gap-1.5"><Lock className="w-3.5 h-3.5" /> Password / App password</Label>
          <div className="relative">
            <Input
              type={showPassword ? 'text' : 'password'}
              value={password}
              onChange={e => setPassword(e.target.value)}
              placeholder="••••••••••••"
              autoComplete="new-password"
              className="pr-9"
            />
            <button
              type="button"
              onClick={() => setShowPassword(p => !p)}
              className="absolute right-2.5 top-1/2 -translate-y-1/2 text-zinc-500 hover:text-zinc-300 transition-colors"
            >
              {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
            </button>
          </div>
        </div>

        <div className="space-y-1.5">
          <Label>From Name</Label>
          <Input value={fromName} onChange={e => setFromName(e.target.value)} placeholder="Acme Sales" />
        </div>

        <div className="space-y-1.5">
          <Label>From Email</Label>
          <Input type="email" value={fromEmail} onChange={e => setFromEmail(e.target.value)} placeholder="sales@acme.com" />
        </div>
      </div>

      <div className="flex items-center gap-2">
        <Button onClick={handleSave} disabled={saving}>
          {saving && <Loader2 className="h-4 w-4 animate-spin" />}
          Save Settings
        </Button>
        <Button variant="ghost" onClick={handleTest} disabled={testing}>
          {testing ? <Loader2 className="h-4 w-4 animate-spin" /> : <Mail className="h-4 w-4" />}
          Send Test Email
        </Button>
      </div>
    </div>
  )
}

// ─── Branding tab ─────────────────────────────────────────────────────────────

const MAX_LOGO_BYTES = 512 * 1024 // 512 KB

function BrandingTab() {
  const { companyName: currentName, logoUrl: currentLogo, refresh } = useBranding()
  const [companyName, setCompanyName] = useState(currentName)
  const [logoUrl, setLogoUrl] = useState<string | null>(currentLogo)
  const [saving, setSaving] = useState(false)
  const fileRef = useRef<HTMLInputElement>(null)

  // Keep the form in sync once branding finishes loading.
  useEffect(() => { setCompanyName(currentName); setLogoUrl(currentLogo) }, [currentName, currentLogo])

  const handleFile = (e: React.ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0]
    if (!file) return
    if (!file.type.startsWith('image/')) { toast.error('Please choose an image file'); return }
    if (file.size > MAX_LOGO_BYTES) { toast.error('Logo must be under 512 KB'); return }
    const reader = new FileReader()
    reader.onload = () => setLogoUrl(reader.result as string)
    reader.readAsDataURL(file)
    e.target.value = ''
  }

  const handleSave = async () => {
    if (!companyName.trim()) { toast.error('Company name is required'); return }
    setSaving(true)
    const { error } = await supabase.schema('crm').from('branding').update({
      company_name: companyName.trim(),
      logo_url: logoUrl,
      updated_at: new Date().toISOString(),
    }).eq('id', true)
    if (error) toast.error(error.message)
    else { toast.success('Branding updated'); await refresh() }
    setSaving(false)
  }

  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-xl p-6 space-y-6 max-w-lg">
      <div className="space-y-2">
        <Label>Company logo</Label>
        <div className="flex items-center gap-4">
          {logoUrl ? (
            <img src={logoUrl} alt="Logo preview" className="w-16 h-16 rounded-xl object-cover border border-zinc-700" />
          ) : (
            <div className="w-16 h-16 rounded-xl bg-indigo-600 flex items-center justify-center">
              <Building2 className="w-8 h-8 text-white" />
            </div>
          )}
          <div className="flex flex-col gap-2">
            <input ref={fileRef} type="file" accept="image/*" className="hidden" onChange={handleFile} />
            <Button size="sm" variant="ghost" onClick={() => fileRef.current?.click()}>
              <Upload className="w-3.5 h-3.5" /> {logoUrl ? 'Replace' : 'Upload'} logo
            </Button>
            {logoUrl && (
              <Button size="sm" variant="ghost" onClick={() => setLogoUrl(null)}
                className="text-red-400 hover:text-red-300 hover:bg-red-950/30">
                <Trash2 className="w-3.5 h-3.5" /> Remove
              </Button>
            )}
          </div>
        </div>
        <p className="text-xs text-zinc-500 flex items-center gap-1.5">
          <ImageIcon className="w-3 h-3" /> Square PNG/SVG under 512 KB works best. Falls back to a default icon.
        </p>
      </div>

      <div className="space-y-1.5">
        <Label>Company name</Label>
        <Input value={companyName} onChange={e => setCompanyName(e.target.value)} placeholder="Acme Inc" />
        <p className="text-xs text-zinc-500">Shown in the sidebar, mobile header, and the login screen.</p>
      </div>

      <Button onClick={handleSave} disabled={saving}>
        {saving && <Loader2 className="h-4 w-4 animate-spin" />}
        Save Branding
      </Button>
    </div>
  )
}

// ─── Preferences tab (device-local, not saved to the database) ────────────────

function PreferencesTab() {
  const { showClock, setShowClock } = usePreferences()

  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-xl p-6 max-w-lg space-y-4">
      <div className="flex items-center justify-between gap-4">
        <div className="min-w-0">
          <p className="text-sm font-medium text-zinc-100 flex items-center gap-2">
            <Clock className="w-4 h-4 text-indigo-400" /> Show clock in sidebar
          </p>
          <p className="text-xs text-zinc-500 mt-0.5">
            Displays the current local time and timezone.
          </p>
        </div>
        <button
          type="button"
          role="switch"
          aria-checked={showClock}
          onClick={() => setShowClock(!showClock)}
          className={`relative w-10 h-6 rounded-full transition-colors shrink-0 ${showClock ? 'bg-indigo-600' : 'bg-zinc-700'}`}
        >
          <span className={`absolute top-0.5 left-0.5 w-5 h-5 rounded-full bg-white transition-transform ${showClock ? 'translate-x-4' : ''}`} />
        </button>
      </div>
      <p className="text-xs text-zinc-600">This preference is stored on this device only.</p>
    </div>
  )
}

// ─── Sidebar tab (per-user, saved to the database) ────────────────────────────

function SidebarTab() {
  const { loaded, isTabVisible, setTabVisible } = useNavPrefs()
  const isAdmin = useIsAdmin()

  const handleToggle = async (key: string, visible: boolean) => {
    try {
      await setTabVisible(key, visible)
    } catch (err: unknown) {
      toast.error(err instanceof Error ? err.message : 'Failed to save')
    }
  }

  if (!loaded) {
    return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
  }

  return (
    <div className="bg-zinc-900 border border-zinc-800 rounded-xl p-6 max-w-lg space-y-1">
      <p className="text-sm text-zinc-400 mb-4">
        Choose which tabs appear in the sidebar. All tabs are shown by default.
      </p>
      {NAV_ITEMS.filter(i => !i.adminOnly || isAdmin).map(({ key, label, icon: Icon, alwaysVisible }) => {
        const visible = alwaysVisible || isTabVisible(key)
        return (
          <div key={key} className="flex items-center justify-between gap-4 py-2">
            <p className="text-sm font-medium text-zinc-100 flex items-center gap-2 min-w-0">
              <Icon className="w-4 h-4 text-indigo-400 shrink-0" /> {label}
            </p>
            {alwaysVisible ? (
              <span className="text-xs text-zinc-600 shrink-0">Always shown</span>
            ) : (
              <button
                type="button"
                role="switch"
                aria-checked={visible}
                onClick={() => handleToggle(key, !visible)}
                className={`relative w-10 h-6 rounded-full transition-colors shrink-0 ${visible ? 'bg-indigo-600' : 'bg-zinc-700'}`}
              >
                <span className={`absolute top-0.5 left-0.5 w-5 h-5 rounded-full bg-white transition-transform ${visible ? 'translate-x-4' : ''}`} />
              </button>
            )}
          </div>
        )
      })}
      <p className="text-xs text-zinc-600 pt-3">Saved to your account and applied on every device.</p>
    </div>
  )
}

// ─── Page ─────────────────────────────────────────────────────────────────────

export default function SettingsPage() {
  const isAdmin = useIsAdmin()
  return (
    <div className="p-4 sm:p-6 max-w-4xl mx-auto">
      <div className="mb-6">
        <h1 className="text-2xl font-bold text-zinc-100">Settings</h1>
        <p className="text-zinc-400 text-sm mt-1">Manage users and configure your email settings</p>
      </div>

      <Tabs defaultValue="users">
        <div className="overflow-x-auto">
        <TabsList>
          <TabsTrigger value="users" className="flex items-center gap-1.5">
            <Users className="w-3.5 h-3.5" /> Users
          </TabsTrigger>
          <TabsTrigger value="branding" className="flex items-center gap-1.5">
            <Building2 className="w-3.5 h-3.5" /> Branding
          </TabsTrigger>
          <TabsTrigger value="smtp" className="flex items-center gap-1.5">
            <Settings className="w-3.5 h-3.5" /> SMTP
          </TabsTrigger>
          <TabsTrigger value="sidebar" className="flex items-center gap-1.5">
            <PanelLeft className="w-3.5 h-3.5" /> Sidebar
          </TabsTrigger>
          <TabsTrigger value="preferences" className="flex items-center gap-1.5">
            <SlidersHorizontal className="w-3.5 h-3.5" /> Preferences
          </TabsTrigger>
          {isAdmin && (
            <TabsTrigger value="integrations" className="flex items-center gap-1.5">
              <PlugZap className="w-3.5 h-3.5" /> Integrations
            </TabsTrigger>
          )}
          {isAdmin && (
            <TabsTrigger value="cold" className="flex items-center gap-1.5">
              <MailQuestion className="w-3.5 h-3.5" /> Cold email
            </TabsTrigger>
          )}
        </TabsList>
        </div>

        <TabsContent value="users">
          <UsersTab />
        </TabsContent>
        <TabsContent value="branding">
          <BrandingTab />
        </TabsContent>
        <TabsContent value="smtp">
          <SmtpTab />
        </TabsContent>
        <TabsContent value="sidebar">
          <SidebarTab />
        </TabsContent>
        <TabsContent value="preferences">
          <PreferencesTab />
        </TabsContent>
        {isAdmin && (
          <TabsContent value="integrations">
            <IntegrationsPanel />
          </TabsContent>
        )}
        {isAdmin && (
          <TabsContent value="cold">
            <OutreachSettings />
            <ColdSettings />
          </TabsContent>
        )}
      </Tabs>
    </div>
  )
}
