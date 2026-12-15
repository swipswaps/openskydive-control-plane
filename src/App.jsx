import React, { useCallback, useEffect, useState } from 'react';

const BRIDGE_BASE = 'http://127.0.0.1:18787';

export default function App() {
  const [online, setOnline] = useState(false);
  const [subsystems, setSubsystems] = useState([]);
  const [events, setEvents] = useState([]);
  const [query, setQuery] = useState('');
  const [verb, setVerb] = useState('inspect');
  const [target, setTarget] = useState('Active Window');
  const [gateOut, setGateOut] = useState(null);

  const refresh = useCallback(async (qStr) => {
    try {
      const hRes = await fetch(`${BRIDGE_BASE}/api/health`, { mode: 'cors' });
      if (!hRes.ok) {
        setOnline(false);
        return;
      }
      const hData = await hRes.json();
      setOnline(true);
      setSubsystems(Array.isArray(hData.subsystems) ? hData.subsystems : []);

      const enc = encodeURIComponent((qStr || '').trim());
      const aUrl = enc ? `${BRIDGE_BASE}/api/audit?q=${enc}` : `${BRIDGE_BASE}/api/audit`;
      const aRes = await fetch(aUrl, { mode: 'cors' });
      if (aRes.ok) {
        const aData = await aRes.json();
        setEvents(Array.isArray(aData.events) ? aData.events : []);
      }
    } catch (_err) {
      setOnline(false);
    }
  }, []);

  useEffect(() => {
    refresh(query);
    const id = setInterval(() => {
      if (!document.hidden) {
        refresh(query);
      }
    }, 8000);
    return () => clearInterval(id);
  }, [refresh, query]);

  const checkGate = async (e) => {
    e.preventDefault();
    try {
      const res = await fetch(`${BRIDGE_BASE}/api/dry-run-gate`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ verb, target }),
      });
      if (res.ok) {
        setGateOut(await res.json());
        await refresh(query);
      }
    } catch (_err) {
      setOnline(false);
    }
  };

  return (
    <main style={{ maxWidth: 960, margin: '24px auto', padding: '0 16px', fontFamily: 'sans-serif' }}>
      <h1>OpenSkydive Control Plane</h1>
      <p>Bridge status: <strong>{online ? 'ONLINE (127.0.0.1:18787)' : 'OFFLINE'}</strong></p>

      <section>
        <h2>Subsystems</h2>
        <ul>
          {subsystems.map((s) => (
            <li key={s.id}>
              <strong>{s.id}</strong> [{s.scope}]: {s.active ? 'active' : 'standby'} ({s.detail})
            </li>
          ))}
        </ul>
      </section>

      <section>
        <h2>Dry-Run Safety Gate</h2>
        <form onSubmit={checkGate}>
          <input value={verb} onChange={(e) => setVerb(e.target.value)} aria-label="Verb" />
          <input value={target} onChange={(e) => setTarget(e.target.value)} aria-label="Target" />
          <button type="submit">Evaluate</button>
        </form>
        {gateOut && <pre>{JSON.stringify(gateOut, null, 2)}</pre>}
      </section>

      <section>
        <h2>Audit Log (SQLite WAL + FTS5)</h2>
        <input
          value={query}
          onChange={(e) => setQuery(e.target.value)}
          placeholder="Search audit events..."
          aria-label="Search audit events"
        />
        <ul>
          {events.map((ev) => (
            <li key={ev.id}>
              [{ev.ts}] {ev.category} — {ev.detail} ({ev.verdict})
            </li>
          ))}
        </ul>
      </section>
    </main>
  );
}
