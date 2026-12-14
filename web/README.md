# Google Photos NAS Migration Web Monitor

A React and TypeScript dashboard that reads the monitor-owned live TSV summary
without modifying the watcher, ZIP archives, local extracted media, or NAS data.

## Development

```bash
npm install
npm run api
npm run dev
```

Open the Vite URL shown in the terminal. The Vite server proxies `/api` to the
local API server on `127.0.0.1:4174`.

## Production

```bash
npm run build
npm run start
```

Open `http://127.0.0.1:4174`.

The API reads:

- `/Users/binoyabraham/GooglePhotos-Work/state/monitor_state/latest_audit.tsv`
- `/Users/binoyabraham/GooglePhotos-Work/state/monitor_state/latest_audit_overall.tsv`

Use the Refresh button to update the page whenever needed. The Last refreshed
value shows when the latest API request completed.
