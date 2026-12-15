import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto'
import type { Credentials } from './types.ts'

// Credentials are encrypted with AES-256-GCM. The key lives outside the database:
//   CRM_CREDENTIALS_KEY            base64 32-byte key (current)
//   CRM_CREDENTIALS_KEY_VERSION    integer, default 1
//   CRM_CREDENTIALS_PREVIOUS_KEYS  "1:<base64>,2:<base64>" for keys being rotated out
// The account id is bound as associated data, so a ciphertext cannot be moved to another account.

export class CredentialKeyError extends Error {}

function loadKeys(): { current: number; keys: Map<number, Buffer> } {
  const keys = new Map<number, Buffer>()
  const current = Number(process.env.CRM_CREDENTIALS_KEY_VERSION ?? 1)
  const raw = process.env.CRM_CREDENTIALS_KEY
  if (!raw) throw new CredentialKeyError('CRM_CREDENTIALS_KEY is not configured')
  const key = Buffer.from(raw, 'base64')
  if (key.length !== 32) throw new CredentialKeyError('CRM_CREDENTIALS_KEY must be 32 bytes, base64 encoded')
  keys.set(current, key)
  for (const part of (process.env.CRM_CREDENTIALS_PREVIOUS_KEYS ?? '').split(',').filter(Boolean)) {
    const [v, b64] = part.split(':')
    const k = Buffer.from(b64 ?? '', 'base64')
    if (k.length === 32) keys.set(Number(v), k)
  }
  return { current, keys }
}

export function encryptCredentials(accountId: string, credentials: Credentials): { ciphertext: string; keyVersion: number } {
  const { current, keys } = loadKeys()
  const iv = randomBytes(12)
  const cipher = createCipheriv('aes-256-gcm', keys.get(current)!, iv)
  cipher.setAAD(Buffer.from(accountId))
  const ct = Buffer.concat([cipher.update(JSON.stringify(credentials), 'utf8'), cipher.final()])
  const tag = cipher.getAuthTag()
  return { ciphertext: ['v1', iv.toString('base64'), tag.toString('base64'), ct.toString('base64')].join('.'), keyVersion: current }
}

export function decryptCredentials(accountId: string, ciphertext: string, keyVersion: number): Credentials {
  const { keys } = loadKeys()
  const key = keys.get(keyVersion)
  if (!key) throw new CredentialKeyError(`credential key version ${keyVersion} is not available`)
  const [v, iv, tag, ct] = ciphertext.split('.')
  if (v !== 'v1') throw new CredentialKeyError('unknown credential format')
  const decipher = createDecipheriv('aes-256-gcm', key, Buffer.from(iv, 'base64'))
  decipher.setAAD(Buffer.from(accountId))
  decipher.setAuthTag(Buffer.from(tag, 'base64'))
  return JSON.parse(Buffer.concat([decipher.update(Buffer.from(ct, 'base64')), decipher.final()]).toString('utf8'))
}

/** "apify_api_AbC…xyz" → "apif…xyz" style hint, safe to display. */
export function maskSecret(value: string): string {
  if (!value) return ''
  if (value.length <= 8) return '••••'
  return `${value.slice(0, 4)}…${value.slice(-4)}`
}
