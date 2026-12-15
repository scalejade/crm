import { readFile } from 'node:fs/promises'
import path from 'node:path'

/** Read a file from /docs at build time (routes using this are statically rendered). */
export function readDoc(name: 'api-v1.md' | 'openapi-v1.yaml') {
  return readFile(path.join(process.cwd(), 'docs', name), 'utf8')
}
