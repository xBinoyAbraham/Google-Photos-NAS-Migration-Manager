import { createServer, type IncomingMessage, type ServerResponse } from 'node:http'
import { execFile } from 'node:child_process'
import { readFile, readdir, stat } from 'node:fs/promises'
import { extname, join, resolve, sep } from 'node:path'

const LIVE_DATA_ROOT = '/Users/binoyabraham/GooglePhotos-Work'
const SUMMARY_FILE = join(
  LIVE_DATA_ROOT,
  'state',
  'monitor_state',
  'latest_audit.tsv',
)
const OVERALL_FILE = join(
  LIVE_DATA_ROOT,
  'state',
  'monitor_state',
  'latest_audit_overall.tsv',
)
const CURRENT_STATUS_FILE = join(
  LIVE_DATA_ROOT,
  'state',
  'watcher_state',
  'current_status.tsv',
)
const LOCAL_EXTRACTION_DIR = join(LIVE_DATA_ROOT, 'Extracted')
const NAS_DESTINATION_DIR =
  '/Volumes/Photos/Family/Google Photos/Extracted'
const API_PORT = 4174
const DIST_DIR = resolve(process.cwd(), 'dist')
const NAS_INVENTORY_CACHE_TTL = 5 * 60_000
const NAS_INVENTORY_CACHE = new Map<
  string,
  { inventory: NasInventory; expiresAt: number }
>()
type ArchiveRow = {
  filename: string
  extracted: string
  copiedToNas: string
  localFiles: string
  nasFiles: string
  objectsRemaining: string
  localFolderSize: string
  nasFolderSize: string
  pendingBytes: string
  transferStatus: string
}

type StatusResponse = {
  updated: string
  refreshedAt: string
  zipFileCount: number
  alreadyTransferredFolderCount: number
  activeArchive: string
  activeStage: string
  activeDetail: string
  activeUpdated: string
  archives: ArchiveRow[]
}

type WatcherStatus = {
  archive: string
  stage: string
  detail: string
  timestamp: string
}

function currentTimestamp(): string {
  const now = new Date()
  const pad = (value: number, width = 2) =>
    String(value).padStart(width, '0')
  const offsetMinutes = -now.getTimezoneOffset()
  const offsetSign = offsetMinutes >= 0 ? '+' : '-'
  const absoluteOffset = Math.abs(offsetMinutes)
  const offsetHours = pad(Math.floor(absoluteOffset / 60))
  const offsetRemainder = pad(absoluteOffset % 60)

  return [
    `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}`,
    `${pad(now.getHours())}:${pad(now.getMinutes())}:${pad(now.getSeconds())}.${pad(now.getMilliseconds(), 3)}`,
    `${offsetSign}${offsetHours}${offsetRemainder}`,
  ].join(' ')
}

function parseTsv(content: string): string[][] {
  return content
    .trimEnd()
    .split(/\r?\n/)
    .map((line) => line.split('\t'))
}

function fieldIndex(header: string[], field: string): number {
  const index = header.indexOf(field)
  if (index < 0) {
    throw new Error(`Missing TSV field: ${field}`)
  }
  return index
}

function isErrnoException(error: unknown): error is NodeJS.ErrnoException {
  return error instanceof Error && 'code' in error
}

async function readOptional(filePath: string): Promise<string> {
  try {
    return await readFile(filePath, 'utf8')
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') {
      return ''
    }
    throw error
  }
}

type NasInventory = {
  count: number
  bytes: number
}

function execFileBuffer(file: string, args: string[]): Promise<Buffer> {
  return new Promise((resolvePromise, rejectPromise) => {
    execFile(
      file,
      args,
      { encoding: 'buffer', maxBuffer: 20 * 1024 * 1024 },
      (error, stdout) => {
        if (error) {
          rejectPromise(error)
          return
        }
        resolvePromise(stdout as Buffer)
      },
    )
  })
}

function execFileText(file: string, args: string[]): Promise<string> {
  return new Promise((resolvePromise, rejectPromise) => {
    execFile(
      file,
      args,
      { encoding: 'utf8', maxBuffer: 1024 * 1024 },
      (error, stdout) => {
        if (error) {
          rejectPromise(error)
          return
        }
        resolvePromise(stdout)
      },
    )
  })
}

async function readNasInventory(
  filename: string,
  forceRefresh: boolean,
): Promise<NasInventory | null> {
  const archiveStem = filename.replace(/\.zip$/i, '')
  const directory = join(NAS_DESTINATION_DIR, archiveStem)
  const cached = NAS_INVENTORY_CACHE.get(filename)
  if (!forceRefresh && cached && cached.expiresAt > Date.now()) {
    return cached.inventory
  }

  try {
    await stat(directory)
    const [findOutput, duOutput] = await Promise.all([
      execFileBuffer('/usr/bin/find', [
        directory,
        '-type',
        'f',
        '!',
        '-path',
        '*/.rsync-partial/*',
        '!',
        '-name',
        '.transfer-in-progress',
        '!',
        '-name',
        '.extraction-complete',
        '!',
        '-name',
        '.transfer-complete',
        '!',
        '-name',
        '.transfer-verified',
        '-print0',
      ]),
      execFileText('/usr/bin/du', ['-sk', directory]),
    ])

    let count = 0
    for (const byte of findOutput) {
      if (byte === 0) count += 1
    }
    const sizeMatch = /^\s*([0-9]+)/.exec(duOutput)
    if (!sizeMatch) {
      throw new Error(`Unable to calculate NAS size for ${directory}`)
    }
    const inventory = {
      count,
      bytes: Number(sizeMatch[1]) * 1024,
    }
    NAS_INVENTORY_CACHE.set(filename, {
      inventory,
      expiresAt: Date.now() + NAS_INVENTORY_CACHE_TTL,
    })
    return inventory
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') {
      return null
    }
    throw error
  }
}

async function readLocalInventory(
  filename: string,
): Promise<NasInventory | null> {
  const archiveStem = filename.replace(/\.zip$/i, '')
  const directory = join(LOCAL_EXTRACTION_DIR, archiveStem)

  try {
    await stat(directory)
    const [findOutput, duOutput] = await Promise.all([
      execFileBuffer('/usr/bin/find', [
        directory,
        '-type',
        'f',
        '!',
        '-path',
        '*/.rsync-partial/*',
        '-print0',
      ]),
      execFileText('/usr/bin/du', ['-sk', directory]),
    ])

    let count = 0
    for (const byte of findOutput) {
      if (byte === 0) count += 1
    }
    const sizeMatch = /^\s*([0-9]+)/.exec(duOutput)
    if (!sizeMatch) {
      throw new Error(`Unable to calculate local size for ${directory}`)
    }
    return {
      count,
      bytes: Number(sizeMatch[1]) * 1024,
    }
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') {
      return null
    }
    throw error
  }
}

async function readZipFiles(): Promise<string[]> {
  try {
    const entries = await readdir(join(LIVE_DATA_ROOT, 'Incoming'), {
      withFileTypes: true,
    })
    return entries
      .filter(
        (entry) =>
          entry.isFile() && entry.name.toLowerCase().endsWith('.zip'),
      )
      .map((entry) => entry.name)
      .sort((left, right) => left.localeCompare(right))
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') {
      return []
    }
    throw error
  }
}

function parseNumber(value: string): number | null {
  if (!/^[0-9]+$/.test(value)) return null
  return Number(value)
}

function formatBytes(value: string): string {
  const bytes = parseNumber(value)
  if (bytes === null) return 'Not available'

  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB']
  let number = bytes
  let unit = 0
  while (number >= 1024 && unit < units.length - 1) {
    number /= 1024
    unit += 1
  }
  if (unit === 0) return `${number} ${units[unit]}`
  return `${number.toFixed(2)} ${units[unit]}`
}

function yesNo(status: string): string {
  if (status === 'AVAILABLE') return 'YES'
  if (status === 'MISSING') return 'NO'
  return 'CHECK'
}

function remaining(
  localFiles: string,
  nasFiles: string,
  missingFiles: string,
): string {
  const missing = parseNumber(missingFiles)
  if (missing !== null) return String(missing)

  const local = parseNumber(localFiles)
  const nas = parseNumber(nasFiles)
  if (local === null || nas === null) return 'Not available'
  return String(Math.max(0, local - nas))
}

function pendingBytes(localSize: string, nasSize: string): string {
  const local = parseNumber(localSize)
  const nas = parseNumber(nasSize)
  if (local === null || nas === null) return 'Not available'
  return formatBytes(String(Math.max(0, local - nas)))
}

function transferStatus(localFiles: string, nasFiles: string): string {
  const local = parseNumber(localFiles)
  const nas = parseNumber(nasFiles)
  if (local === null || nas === null) return 'NOT AVAILABLE'
  if (nas >= local) return '100%'
  return `${Math.round((nas / local) * 100)}%`
}

async function readWatcherStatus(): Promise<WatcherStatus | null> {
  const content = await readOptional(CURRENT_STATUS_FILE)
  if (!content) return null

  const rows = parseTsv(content)
  const header = rows[0] ?? []
  const timestampIndex = fieldIndex(header, 'timestamp')
  const archiveIndex = fieldIndex(header, 'archive')
  const stageIndex = fieldIndex(header, 'stage')
  const detailIndex = fieldIndex(header, 'detail')
  const row = rows[1]
  if (!row) return null

  return {
    timestamp: row[timestampIndex] ?? '',
    archive: row[archiveIndex] ?? '',
    stage: row[stageIndex] ?? '',
    detail: row[detailIndex] ?? '',
  }
}

function completionPercent(status: string): number {
  const match = /^([0-9]+)%$/.exec(status)
  return match ? Number(match[1]) : -1
}

async function readStatus(forceRefresh: boolean): Promise<StatusResponse> {
  const [summaryContent, overallContent, zipFiles, watcherStatus] =
    await Promise.all([
      readFile(SUMMARY_FILE, 'utf8'),
      readOptional(OVERALL_FILE),
      readZipFiles(),
      readWatcherStatus(),
    ])
  const summaryRows = parseTsv(summaryContent)
  const header = summaryRows[0] ?? []
  const archiveIndex = fieldIndex(header, 'archive')
  const localStatusIndex = fieldIndex(header, 'local_status')
  const localCountIndex = fieldIndex(header, 'local_file_count')
  const localSizeIndex = fieldIndex(header, 'local_size')
  const nasStatusIndex = fieldIndex(header, 'nas_status')
  const nasCountIndex = fieldIndex(header, 'nas_file_count')
  const nasSizeIndex = fieldIndex(header, 'nas_size')
  const missingFilesIndex = header.indexOf('missing_nas_files')

  const archives = await Promise.all(
    summaryRows.slice(1).map(async (row): Promise<ArchiveRow> => {
      const filename = row[archiveIndex] ?? ''
      const archiveStem = filename.replace(/\.zip$/i, '')
      const isActive =
        watcherStatus?.archive === filename ||
        watcherStatus?.archive === archiveStem
      const localFiles = row[localCountIndex] ?? 'Not available'
      const nasFiles = row[nasCountIndex] ?? 'Not available'
      const missingFiles =
        missingFilesIndex >= 0
          ? row[missingFilesIndex] ?? 'Not available'
          : 'Not available'
      const missingFileCount = parseNumber(missingFiles)
      const needsLiveInventory =
        isActive ||
        (missingFileCount !== null && missingFileCount > 0) ||
        (localFiles === 'Not available' &&
          row[nasStatusIndex] === 'AVAILABLE')
      const [inventory, localInventory] = await Promise.all([
        needsLiveInventory
          ? await readNasInventory(filename, forceRefresh || isActive)
          : null,
        isActive ? await readLocalInventory(filename) : null,
      ])
      if (isActive && localInventory && inventory) {
        const transferComplete =
          inventory.count >= localInventory.count
        return {
          filename,
          extracted: 'YES',
          copiedToNas: 'YES',
          localFiles: String(localInventory.count),
          nasFiles: String(inventory.count),
          objectsRemaining: String(
            Math.max(0, localInventory.count - inventory.count),
          ),
          localFolderSize: formatBytes(String(localInventory.bytes)),
          nasFolderSize: formatBytes(String(inventory.bytes)),
          pendingBytes: transferComplete
            ? '0 B'
            : pendingBytes(
                String(localInventory.bytes),
                String(inventory.bytes),
              ),
          transferStatus: transferComplete
            ? '100%'
            : transferStatus(
                String(localInventory.count),
                String(inventory.count),
              ),
        }
      }
      if (inventory) {
        const localFileCount = parseNumber(localFiles)
        const transferComplete =
          localFileCount !== null && inventory.count >= localFileCount
        return {
          filename,
          extracted: yesNo(row[localStatusIndex] ?? ''),
          copiedToNas: 'YES',
          localFiles,
          nasFiles: String(inventory.count),
          objectsRemaining:
            localFileCount === null
              ? 'Not available'
              : String(Math.max(0, localFileCount - inventory.count)),
          localFolderSize: formatBytes(row[localSizeIndex] ?? ''),
          nasFolderSize: formatBytes(String(inventory.bytes)),
          pendingBytes: transferComplete
            ? '0 B'
            : pendingBytes(row[localSizeIndex] ?? '', String(inventory.bytes)),
          transferStatus: transferComplete
            ? '100%'
            : transferStatus(localFiles, String(inventory.count)),
        }
      }
      return {
        filename,
        extracted: yesNo(row[localStatusIndex] ?? ''),
        copiedToNas: yesNo(row[nasStatusIndex] ?? ''),
        localFiles,
        nasFiles,
        objectsRemaining: remaining(localFiles, nasFiles, missingFiles),
        localFolderSize: formatBytes(row[localSizeIndex] ?? ''),
        nasFolderSize: formatBytes(row[nasSizeIndex] ?? ''),
        pendingBytes: pendingBytes(
          row[localSizeIndex] ?? '',
          row[nasSizeIndex] ?? '',
        ),
        transferStatus: transferStatus(localFiles, nasFiles),
      }
    }),
  )
  archives.sort(
    (left, right) =>
      completionPercent(right.transferStatus) -
        completionPercent(left.transferStatus) ||
      left.filename.localeCompare(right.filename),
  )

  let updated = ''
  if (overallContent) {
    const overallRows = parseTsv(overallContent)
    const overallHeader = overallRows[0] ?? []
    const timestampIndex = fieldIndex(overallHeader, 'timestamp')
    updated = overallRows[1]?.[timestampIndex] ?? ''
  }
  if (!updated) updated = summaryRows[1]?.[0] ?? ''

  return {
    updated: updated || 'Not available',
    refreshedAt: currentTimestamp(),
    zipFileCount: zipFiles.length,
    alreadyTransferredFolderCount: 2,
    activeArchive: watcherStatus?.archive ?? '',
    activeStage: watcherStatus?.stage ?? '',
    activeDetail: watcherStatus?.detail ?? '',
    activeUpdated: watcherStatus?.timestamp ?? '',
    archives,
  }
}

function sendJson(
  response: ServerResponse,
  statusCode: number,
  payload: unknown,
): void {
  response.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  })
  response.end(JSON.stringify(payload))
}

function contentType(filePath: string): string {
  switch (extname(filePath)) {
    case '.html':
      return 'text/html; charset=utf-8'
    case '.js':
      return 'text/javascript; charset=utf-8'
    case '.css':
      return 'text/css; charset=utf-8'
    case '.svg':
      return 'image/svg+xml'
    case '.png':
      return 'image/png'
    default:
      return 'application/octet-stream'
  }
}

async function serveStatic(
  request: IncomingMessage,
  response: ServerResponse,
): Promise<void> {
  const pathname = new URL(request.url ?? '/', 'http://localhost').pathname
  const requested = pathname === '/' ? 'index.html' : pathname.slice(1)
  const filePath = resolve(DIST_DIR, requested)
  if (filePath !== DIST_DIR && !filePath.startsWith(`${DIST_DIR}${sep}`)) {
    response.writeHead(403)
    response.end('Forbidden')
    return
  }

  try {
    const content = await readFile(filePath)
    response.writeHead(200, {
      'Content-Type': contentType(filePath),
      'Cache-Control': 'no-store',
    })
    response.end(content)
  } catch (error) {
    if (isErrnoException(error) && error.code === 'ENOENT') {
      const indexContent = await readFile(join(DIST_DIR, 'index.html'))
      response.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
      })
      response.end(indexContent)
      return
    }
    throw error
  }
}

const server = createServer(async (request, response) => {
  try {
    const pathname = new URL(request.url ?? '/', 'http://localhost').pathname
    if (request.method === 'GET' && pathname === '/api/status') {
      const url = new URL(request.url ?? '/', 'http://localhost')
      sendJson(
        response,
        200,
        await readStatus(url.searchParams.get('refresh') === '1'),
      )
      return
    }
    if (request.method === 'GET' && pathname === '/api/health') {
      sendJson(response, 200, { ok: true })
      return
    }
    if (request.method === 'GET') {
      await serveStatic(request, response)
      return
    }
    response.writeHead(405)
    response.end('Method not allowed')
  } catch (error) {
    console.error(error)
    sendJson(response, 500, {
      error: 'Unable to read the live monitor status',
    })
  }
})

server.listen(API_PORT, '127.0.0.1', () => {
  console.log(`Monitor web server listening on http://127.0.0.1:${API_PORT}`)
})
