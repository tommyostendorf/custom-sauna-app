"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { api } from "./api";
import { SaunaStatus } from "./types";

interface TempSample {
  t: number;
  f: number;
}

export interface SaunaView {
  status: SaunaStatus | null;
  loading: boolean;
  error: string | null;
  busy: boolean;
  /** True if the last status fetch reached the bridge (distinguishes "no bridge" from "sauna asleep"). */
  bridgeReachable: boolean;
  /** Estimated minutes until target temp is reached, or null if not heating/unknown. */
  readyEtaMinutes: number | null;
  /** Minutes left on the session timer, straight from the sauna (null when off). */
  remainingMinutes: number | null;
  refresh: () => Promise<void>;
  /** Run a control action, show a busy state, then refresh. */
  run: (action: () => Promise<unknown>) => Promise<void>;
}

const POLL_MS = 3000;
const MAX_SAMPLES = 12;

export function useSauna(): SaunaView {
  const [status, setStatus] = useState<SaunaStatus | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [bridgeReachable, setBridgeReachable] = useState(false);

  const samples = useRef<TempSample[]>([]);

  const refresh = useCallback(async () => {
    try {
      const s = await api.getStatus();
      setStatus(s);
      setError(null);
      setBridgeReachable(true);

      const st = s.state;
      if (st) {
        // Track temperature samples for ETA
        const now = Date.now();
        samples.current.push({ t: now, f: st.currentTemp.f });
        if (samples.current.length > MAX_SAMPLES) samples.current.shift();
      }
    } catch (e) {
      setError((e as Error).message);
      setBridgeReachable(false);
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    refresh();
    const id = setInterval(refresh, POLL_MS);
    return () => clearInterval(id);
  }, [refresh]);

  const run = useCallback(
    async (action: () => Promise<unknown>) => {
      setBusy(true);
      setError(null);
      try {
        await action();
        await refresh();
      } catch (e) {
        setError((e as Error).message);
      } finally {
        setBusy(false);
      }
    },
    [refresh],
  );

  // --- Derived values ---
  const st = status?.state ?? null;

  let readyEtaMinutes: number | null = null;
  if (st?.power && st.currentTemp.f < st.targetTemp.f - 1 && samples.current.length >= 3) {
    const first = samples.current[0];
    const last = samples.current[samples.current.length - 1];
    const minutes = (last.t - first.t) / 60000;
    const ratePerMin = minutes > 0 ? (last.f - first.f) / minutes : 0;
    if (ratePerMin > 0.15) {
      readyEtaMinutes = Math.max(1, Math.round((st.targetTemp.f - st.currentTemp.f) / ratePerMin));
    }
  }

  // While running, the sauna counts its own timer down (verified 2026-12-06: the
  // reported timer dropped 90 -> 89 -> 88 ... one per minute). So the reported
  // value IS the time left — no local math needed, and it survives app reloads.
  const remainingMinutes = st?.power ? st.timerMinutes : null;

  return {
    status,
    loading,
    error,
    busy,
    bridgeReachable,
    readyEtaMinutes,
    remainingMinutes,
    refresh,
    run,
  };
}
