export type Json = string | number | boolean | null | { [key: string]: Json } | Json[]

export type DealStage =
  | 'New' | 'Qualified' | 'Contacted' | 'Discovery' | 'Solution review'
  | 'Proposal sent' | 'Negotiation' | 'Won' | 'Lost'

export type TeamMemberKey = 'bisma' | 'nadia' | 'raka' | 'maya' | 'adrian' | 'clara'
export type ForecastStatus = 'active' | 'monitor' | 'disqualified' | 'do_not_contact'

export type ValueStatus = 'unknown' | 'internal_estimate' | 'quoted' | 'agreed'

export interface Database {
  crm: {
    Tables: {
      tags: {
        Row: {
          id: string
          name: string
          color: string
          user_id: string
          created_at: string
        }
        Insert: {
          id?: string
          name: string
          color?: string
          user_id: string
          created_at?: string
        }
        Update: {
          id?: string
          name?: string
          color?: string
          user_id?: string
          created_at?: string
        }
        Relationships: []
      }
      companies: {
        Row: {
          id: string
          name: string
          domain: string | null
          country: string | null
          industry: string | null
          description: string | null
          email: string | null
          phone: string | null
          user_id: string
          created_at: string
        }
        Insert: {
          id?: string
          name: string
          domain?: string | null
          country?: string | null
          industry?: string | null
          description?: string | null
          email?: string | null
          phone?: string | null
          user_id: string
          created_at?: string
        }
        Update: {
          id?: string
          name?: string
          domain?: string | null
          country?: string | null
          industry?: string | null
          description?: string | null
          email?: string | null
          phone?: string | null
          user_id?: string
          created_at?: string
        }
        Relationships: []
      }
      contacts: {
        Row: {
          id: string
          full_name: string
          email: string
          contact_number: string | null
          linkedin_url: string | null
          notes: string | null
          company_id: string | null
          user_id: string
          last_contacted_at: string | null
          created_at: string
          job_title: string | null
          email_verified: boolean
          phone_e164: string | null
          whatsapp_id: string | null
          preferred_channel: 'email' | 'whatsapp' | 'phone' | 'linkedin' | 'other' | null
          language: string | null
          time_zone: string | null
          do_not_contact: boolean
          dnc_scope: 'all' | 'email' | 'whatsapp' | 'phone' | 'linkedin' | null
          dnc_reason: string | null
        }
        Insert: {
          id?: string
          full_name: string
          email: string
          contact_number?: string | null
          linkedin_url?: string | null
          notes?: string | null
          company_id?: string | null
          user_id: string
          last_contacted_at?: string | null
          created_at?: string
          job_title?: string | null
          email_verified?: boolean
          phone_e164?: string | null
          preferred_channel?: 'email' | 'whatsapp' | 'phone' | 'linkedin' | 'other' | null
          language?: string | null
          time_zone?: string | null
          do_not_contact?: boolean
          dnc_scope?: 'all' | 'email' | 'whatsapp' | 'phone' | 'linkedin' | null
          dnc_reason?: string | null
        }
        Update: {
          id?: string
          full_name?: string
          email?: string
          contact_number?: string | null
          linkedin_url?: string | null
          notes?: string | null
          company_id?: string | null
          user_id?: string
          last_contacted_at?: string | null
          created_at?: string
          job_title?: string | null
          email_verified?: boolean
          phone_e164?: string | null
          preferred_channel?: 'email' | 'whatsapp' | 'phone' | 'linkedin' | 'other' | null
          language?: string | null
          time_zone?: string | null
          do_not_contact?: boolean
          dnc_scope?: 'all' | 'email' | 'whatsapp' | 'phone' | 'linkedin' | null
          dnc_reason?: string | null
        }
        Relationships: []
      }
      contact_tags: {
        Row: {
          contact_id: string
          tag_id: string
        }
        Insert: {
          contact_id: string
          tag_id: string
        }
        Update: {
          contact_id?: string
          tag_id?: string
        }
        Relationships: []
      }
      user_profiles: {
        Row: {
          id: string
          email: string
          created_at: string
          banned_at?: string | null
        }
        Insert: {
          id: string
          email: string
          created_at?: string
        }
        Update: {
          id?: string
          email?: string
          created_at?: string
        }
        Relationships: []
      }
      smtp_configs: {
        Row: {
          id: string
          user_id: string
          host: string
          port: number
          secure: boolean
          username: string
          password: string
          from_name: string
          from_email: string
          created_at: string
          updated_at: string
        }
        Insert: {
          id?: string
          user_id: string
          host?: string
          port?: number
          secure?: boolean
          username?: string
          password?: string
          from_name?: string
          from_email?: string
          created_at?: string
          updated_at?: string
        }
        Update: {
          id?: string
          user_id?: string
          host?: string
          port?: number
          secure?: boolean
          username?: string
          password?: string
          from_name?: string
          from_email?: string
          created_at?: string
          updated_at?: string
        }
        Relationships: []
      }
      email_templates: {
        Row: {
          id: string
          name: string
          subject: string
          html_content: string
          user_id: string
          created_at: string
        }
        Insert: {
          id?: string
          name: string
          subject?: string
          html_content?: string
          user_id: string
          created_at?: string
        }
        Update: {
          id?: string
          name?: string
          subject?: string
          html_content?: string
          user_id?: string
          created_at?: string
        }
        Relationships: []
      }
      email_drafts: {
        Row: {
          id: string
          user_id: string
          subject: string
          body: string
          is_html: boolean
          recipients: Array<{ contact_id: string | null; email: string; full_name: string; company?: string }>
          status: 'draft' | 'scheduled' | 'sending' | 'sent' | 'failed'
          scheduled_at: string | null
          last_error: string | null
          created_at: string
          updated_at: string
        }
        Insert: {
          id?: string
          user_id: string
          subject?: string
          body?: string
          is_html?: boolean
          recipients?: Array<{ contact_id: string | null; email: string; full_name: string; company?: string }>
          status?: 'draft' | 'scheduled' | 'sending' | 'sent' | 'failed'
          scheduled_at?: string | null
          last_error?: string | null
          created_at?: string
          updated_at?: string
        }
        Update: {
          id?: string
          user_id?: string
          subject?: string
          body?: string
          is_html?: boolean
          recipients?: Array<{ contact_id: string | null; email: string; full_name: string; company?: string }>
          status?: 'draft' | 'scheduled' | 'sending' | 'sent' | 'failed'
          scheduled_at?: string | null
          last_error?: string | null
          created_at?: string
          updated_at?: string
        }
        Relationships: []
      }
      deals: {
        Row: {
          id: string
          title: string
          value: number | null
          stage: DealStage
          notes: string | null
          contact_id: string | null
          user_id: string
          created_at: string
          company_id: string | null
          lead_id: string | null
          owner: string | null
          currency: string | null
          source: string | null
          next_action: string | null
          next_review_at: string | null
          waiting_reason: string | null
          forecast_status: ForecastStatus
          closed_reason: string | null
          stage_changed_at: string
          version: number
          updated_at: string
          value_status: ValueStatus
          value_review: boolean
          buyer_type: string | null
          market_country: string | null
          market_time_zone: string | null
          service: string | null
          secondary_capabilities: string[]
          engagement_type: string | null
          acquisition_channel: string | null
          commercial_brief: Record<string, string>
          loss_category: string | null
          scope_confirmed_activity_id: string | null
          repeat_of_deal_id: string | null
        }
        Insert: {
          id?: string
          title: string
          value?: number | null
          stage?: DealStage
          notes?: string | null
          contact_id?: string | null
          user_id: string
          created_at?: string
          company_id?: string | null
          owner?: string | null
          currency?: string | null
          next_action?: string | null
          next_review_at?: string | null
          source?: string | null
          value_status?: ValueStatus
          buyer_type?: string | null
          market_country?: string | null
          market_time_zone?: string | null
          service?: string | null
          secondary_capabilities?: string[]
          engagement_type?: string | null
          acquisition_channel?: string | null
          commercial_brief?: Record<string, string>
          loss_category?: string | null
          scope_confirmed_activity_id?: string | null
          repeat_of_deal_id?: string | null
        }
        Update: {
          id?: string
          title?: string
          value?: number | null
          stage?: DealStage
          notes?: string | null
          contact_id?: string | null
          user_id?: string
          created_at?: string
          company_id?: string | null
          owner?: string | null
          currency?: string | null
          next_action?: string | null
          next_review_at?: string | null
          waiting_reason?: string | null
          forecast_status?: ForecastStatus
          closed_reason?: string | null
          source?: string | null
          value_status?: ValueStatus
          buyer_type?: string | null
          market_country?: string | null
          market_time_zone?: string | null
          service?: string | null
          secondary_capabilities?: string[]
          engagement_type?: string | null
          acquisition_channel?: string | null
          commercial_brief?: Record<string, string>
          loss_category?: string | null
          scope_confirmed_activity_id?: string | null
          repeat_of_deal_id?: string | null
        }
        Relationships: []
      }
      nav_prefs: {
        Row: {
          user_id: string
          tabs: Record<string, boolean>
          updated_at: string
        }
        Insert: {
          user_id: string
          tabs?: Record<string, boolean>
          updated_at?: string
        }
        Update: {
          user_id?: string
          tabs?: Record<string, boolean>
          updated_at?: string
        }
        Relationships: []
      }
      branding: {
        Row: {
          id: boolean
          company_name: string
          logo_url: string | null
          updated_at: string
        }
        Insert: {
          id?: boolean
          company_name?: string
          logo_url?: string | null
          updated_at?: string
        }
        Update: {
          id?: boolean
          company_name?: string
          logo_url?: string | null
          updated_at?: string
        }
        Relationships: []
      }
    }
    Views: Record<string, never>
    Functions: Record<string, never>
    Enums: Record<string, never>
    CompositeTypes: Record<string, never>
  }
}

export type EmailDraft = Database['crm']['Tables']['email_drafts']['Row']
export type Tag = Database['crm']['Tables']['tags']['Row']
export type Company = Database['crm']['Tables']['companies']['Row']
export type Contact = Database['crm']['Tables']['contacts']['Row']
export type ContactTag = Database['crm']['Tables']['contact_tags']['Row']
export type Deal = Database['crm']['Tables']['deals']['Row']
export type Branding = Database['crm']['Tables']['branding']['Row']
export type NavPrefs = Database['crm']['Tables']['nav_prefs']['Row']

export type EmailTemplate = Database['crm']['Tables']['email_templates']['Row']
export type SmtpConfig = Database['crm']['Tables']['smtp_configs']['Row']
export type UserProfile = Database['crm']['Tables']['user_profiles']['Row']

export type ContactWithRelations = Contact & {
  companies: Company | null
  contact_tags: Array<{ tags: Tag }>
}

export type DealWithRelations = Deal & {
  contacts: (Contact & { companies: Company | null }) | null
}
