'use client'

import { useState, useEffect } from 'react'
import { supabase } from '@/lib/supabase'
import { useAuth } from '@/lib/auth-context'
import type { Tag, Contact } from '@/types/database'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Textarea } from '@/components/ui/textarea'
import { Badge } from '@/components/ui/badge'
import { CompanyCombobox } from './company-combobox'
import { Select, opts } from '@/components/ui/select'
import { Loader2, X } from 'lucide-react'
import { toast } from 'sonner'

interface Props {
  initial?: Contact & { contact_tags?: Array<{ tag_id: string }> }
  defaultCompanyId?: string
  onSave: () => void
  onClose: () => void
}

/** "+65 8123 4567" → "+6581234567". Returns null unless it is a valid E.164 number. */
function toE164(raw: string): string | null {
  const s = raw.trim()
  if (!s.startsWith('+')) return null
  const n = '+' + s.slice(1).replace(/\D/g, '')
  return /^\+[1-9]\d{6,14}$/.test(n) ? n : null
}

export function ContactForm({ initial, defaultCompanyId, onSave, onClose }: Props) {
  const { user } = useAuth()
  const [fullName, setFullName] = useState(initial?.full_name ?? '')
  const [email, setEmail] = useState(initial?.email ?? '')
  const [phone, setPhone] = useState(initial?.contact_number ?? '')
  const [linkedin, setLinkedin] = useState(initial?.linkedin_url ?? '')
  const [notes, setNotes] = useState(initial?.notes ?? '')
  const [jobTitle, setJobTitle] = useState(initial?.job_title ?? '')
  const [emailVerified, setEmailVerified] = useState(initial?.email_verified ?? false)
  const [channel, setChannel] = useState(initial?.preferred_channel ?? '')
  const [language, setLanguage] = useState(initial?.language ?? '')
  const [timeZone, setTimeZone] = useState(initial?.time_zone ?? '')
  const [dnc, setDnc] = useState(initial?.do_not_contact ?? false)
  const [dncScope, setDncScope] = useState(initial?.dnc_scope ?? 'all')
  const [dncReason, setDncReason] = useState(initial?.dnc_reason ?? '')
  const [companyId, setCompanyId] = useState<string | null>(initial?.company_id ?? defaultCompanyId ?? null)
  const [allTags, setAllTags] = useState<Tag[]>([])
  const [selectedTagIds, setSelectedTagIds] = useState<string[]>(
    initial?.contact_tags?.map(ct => ct.tag_id) ?? []
  )
  const [saving, setSaving] = useState(false)

  useEffect(() => {
    if (!user) return
    supabase.schema('crm').from('tags').select('*').order('name').then(({ data }) => {
      setAllTags(data ?? [])
    })
  }, [user])

  const toggleTag = (id: string) => {
    setSelectedTagIds(prev => prev.includes(id) ? prev.filter(t => t !== id) : [...prev, id])
  }

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault()
    if (!user) return
    if (phone.trim() && !toE164(phone)) {
      toast.error('Enter the phone with country code, e.g. +65 8123 4567')
      return
    }
    setSaving(true)
    const sales = {
      job_title: jobTitle.trim() || null,
      email_verified: emailVerified,
      phone_e164: toE164(phone),
      preferred_channel: (channel || null) as Contact['preferred_channel'],
      language: language.trim() || null,
      time_zone: timeZone.trim() || null,
      do_not_contact: dnc,
      dnc_scope: dnc ? dncScope as Contact['dnc_scope'] : null,
      dnc_reason: dnc ? (dncReason.trim() || 'marked in CRM') : null,
    }

    try {
      let contactId = initial?.id

      if (initial) {
        const { error } = await supabase.schema('crm').from('contacts').update({
          full_name: fullName, email, contact_number: phone || null,
          linkedin_url: linkedin || null, notes: notes || null, company_id: companyId, ...sales,
        }).eq('id', initial.id)
        if (error) throw error
      } else {
        const { data, error } = await supabase.schema('crm').from('contacts').insert({
          full_name: fullName, email, contact_number: phone || null,
          linkedin_url: linkedin || null, notes: notes || null,
          company_id: companyId, user_id: user.id, ...sales,
        }).select().single()
        if (error) throw error
        contactId = data.id
      }

      if (contactId) {
        // Replace tags
        await supabase.schema('crm').from('contact_tags').delete().eq('contact_id', contactId)
        if (selectedTagIds.length > 0) {
          await supabase.schema('crm').from('contact_tags').insert(
            selectedTagIds.map(tag_id => ({ contact_id: contactId!, tag_id }))
          )
        }
      }

      toast.success(initial ? 'Contact updated' : 'Contact created')
      onSave()
    } catch (err: unknown) {
      toast.error(err instanceof Error ? err.message : String(err))
    }
    setSaving(false)
  }

  return (
    <form onSubmit={handleSubmit} className="space-y-4">
      <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
        <div className="space-y-1.5">
          <Label>Full Name *</Label>
          <Input value={fullName} onChange={e => setFullName(e.target.value)} required placeholder="Jane Doe" />
        </div>
        <div className="space-y-1.5">
          <Label>Email *</Label>
          <Input type="email" value={email} onChange={e => setEmail(e.target.value)} required placeholder="jane@example.com" />
        </div>
        <div className="space-y-1.5">
          <Label>Phone</Label>
          <Input value={phone} onChange={e => setPhone(e.target.value)} placeholder="+65 8123 4567" type="tel" />
        </div>
        <div className="space-y-1.5">
          <Label>LinkedIn URL</Label>
          <Input value={linkedin} onChange={e => setLinkedin(e.target.value)} placeholder="https://linkedin.com/in/..." />
        </div>
        <div className="space-y-1.5">
          <Label>Role</Label>
          <Input value={jobTitle} onChange={e => setJobTitle(e.target.value)} placeholder="CTO, procurement lead…" />
        </div>
        <div className="space-y-1.5">
          <Label>Preferred channel</Label>
          <Select value={channel} onValueChange={setChannel} placeholder="Not set"
            options={[{ value: '', label: 'Not set' }, ...opts(['email', 'whatsapp', 'phone', 'linkedin', 'other'])]} />
        </div>
        <div className="space-y-1.5">
          <Label>Language</Label>
          <Input value={language} onChange={e => setLanguage(e.target.value)} placeholder="en, id, zh…" />
        </div>
        <div className="space-y-1.5">
          <Label>Time zone</Label>
          <Input value={timeZone} onChange={e => setTimeZone(e.target.value)} placeholder="Asia/Singapore" />
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-4 text-sm text-zinc-300">
        <label className="flex items-center gap-2"><input type="checkbox" checked={emailVerified} onChange={e => setEmailVerified(e.target.checked)} /> Email verified</label>
        <label className="flex items-center gap-2 text-red-300"><input type="checkbox" checked={dnc} onChange={e => setDnc(e.target.checked)} /> Do not contact (opted out)</label>
        {dnc && (
          <>
            <Select size="sm" className="w-40" value={dncScope ?? 'all'} onValueChange={v => setDncScope(v as typeof dncScope)}
              options={['all', 'email', 'whatsapp', 'phone', 'linkedin'].map(c => ({ value: c, label: c === 'all' ? 'All channels' : `${c} only` }))} />
            <Input className="h-9 flex-1 min-w-40" value={dncReason} onChange={e => setDncReason(e.target.value)} placeholder="Reason" />
          </>
        )}
      </div>

      {!defaultCompanyId && (
        <div className="space-y-1.5">
          <Label>Company</Label>
          <CompanyCombobox value={companyId} onSelect={setCompanyId} />
        </div>
      )}

      <div className="space-y-1.5">
        <Label>Tags</Label>
        <div className="flex flex-wrap gap-2">
          {allTags.map(tag => {
            const selected = selectedTagIds.includes(tag.id)
            return (
              <button
                key={tag.id}
                type="button"
                onClick={() => toggleTag(tag.id)}
                className="inline-flex items-center gap-1.5 rounded-full px-3 py-1 text-xs font-medium border transition-all active:scale-95"
                style={{
                  backgroundColor: selected ? tag.color + '33' : 'transparent',
                  borderColor: selected ? tag.color : '#3f3f46',
                  color: selected ? tag.color : '#a1a1aa',
                }}
              >
                {selected && <X className="w-3 h-3" />}
                {tag.name}
              </button>
            )
          })}
          {allTags.length === 0 && <p className="text-sm text-zinc-500">No tags yet — create some in Tags page.</p>}
        </div>
      </div>

      <div className="space-y-1.5">
        <Label>Notes</Label>
        <Textarea value={notes} onChange={e => setNotes(e.target.value)} placeholder="Any notes about this contact..." rows={3} />
      </div>

      <div className="flex items-center gap-2 pt-1">
        <Button type="submit" disabled={saving}>
          {saving && <Loader2 className="h-4 w-4 animate-spin" />}
          {initial ? 'Update Contact' : 'Add Contact'}
        </Button>
        <Button type="button" variant="ghost" onClick={onClose}>Cancel</Button>
      </div>
    </form>
  )
}
