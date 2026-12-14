import { useCallback, useEffect, useState } from 'react'
import './App.css'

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

const AUTO_REFRESH_INTERVAL = 60_000

function App() {
  const [status, setStatus] = useState<StatusResponse | null>(null)
  const [error, setError] = useState('')
  const [loading, setLoading] = useState(true)
  const [refreshing, setRefreshing] = useState(false)

  const loadStatus = useCallback(async (forceRefresh = false) => {
    try {
      const query = forceRefresh ? '?refresh=1' : ''
      const response = await fetch(`/api/status${query}`, {
        cache: 'no-store',
      })
      if (!response.ok) {
        throw new Error(`Status request failed (${response.status})`)
      }
      setStatus((await response.json()) as StatusResponse)
      setError('')
    } catch (requestError) {
      setError(
        requestError instanceof Error
          ? requestError.message
          : 'Unable to read monitor status',
      )
    } finally {
      setLoading(false)
    }
  }, [])

  useEffect(() => {
    void loadStatus()
    const interval = window.setInterval(
      () => void loadStatus(true),
      AUTO_REFRESH_INTERVAL,
    )
    return () => window.clearInterval(interval)
  }, [loadStatus])

  const refreshStatus = async () => {
    setRefreshing(true)
    try {
      await loadStatus(true)
    } finally {
      setRefreshing(false)
    }
  }

  const statusClass = (value: string) => {
    if (value === 'YES' || value === '100%') return 'status status-yes'
    if (value === 'NO') return 'status status-no'
    return 'status status-check'
  }

  return (
    <main className="dashboard">
      <h1>Google Photos NAS Migration Monitor</h1>

      {error && <div className="error" role="alert">{error}</div>}
      {loading && <div className="loading">Loading live status...</div>}
      <button
        className="refresh-button"
        type="button"
        onClick={() => void refreshStatus()}
        disabled={refreshing}
      >
        {refreshing ? 'Refreshing...' : 'Refresh'}
      </button>

      {status && (
        <>
          <section className="top-summary">
            <div>
              <span>ZIP file count</span>
              <strong>
                {status.zipFileCount} + {status.alreadyTransferredFolderCount}
              </strong>
              <small>2 already transferred folders</small>
            </div>
            <div>
              <span>Last refreshed</span>
              <strong>{status.refreshedAt || status.updated}</strong>
            </div>
            {status.activeArchive && (
              <div>
                <span>Active transfer</span>
                <strong>{status.activeArchive}</strong>
                <small>
                  {status.activeStage}
                  {status.activeDetail ? ` — ${status.activeDetail}` : ''}
                  {status.activeUpdated ? ` — ${status.activeUpdated}` : ''}
                </small>
              </div>
            )}
          </section>

          <section className="table-card archive-card">
            <h2>Archive status</h2>
            <div className="table-scroll archive-scroll">
              <table>
                <thead>
                  <tr>
                    <th>Filename</th>
                    <th>Extracted</th>
                    <th>Copied to NAS</th>
                    <th>Local files</th>
                    <th>NAS files</th>
                    <th>Objects remaining</th>
                    <th>Local folder size</th>
                    <th>NAS folder size</th>
                    <th>Pending bytes to transfer</th>
                    <th>Transfer status</th>
                  </tr>
                </thead>
                <tbody>
                  {status.archives.map((archive) => (
                    <tr key={archive.filename}>
                      <td className="filename">{archive.filename}</td>
                      <td><span className={statusClass(archive.extracted)}>{archive.extracted}</span></td>
                      <td><span className={statusClass(archive.copiedToNas)}>{archive.copiedToNas}</span></td>
                      <td>{archive.localFiles}</td>
                      <td>{archive.nasFiles}</td>
                      <td>{archive.objectsRemaining}</td>
                      <td>{archive.localFolderSize}</td>
                      <td>{archive.nasFolderSize}</td>
                      <td>{archive.pendingBytes}</td>
                      <td><span className={statusClass(archive.transferStatus)}>{archive.transferStatus}</span></td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </section>
        </>
      )}
    </main>
  )
}

export default App
