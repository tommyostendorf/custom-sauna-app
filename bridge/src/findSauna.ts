/**
 * Locate the sauna on the local network by looking for its open Gizwits control
 * port (TCP 12416). This makes the bridge resilient to the sauna's IP changing —
 * common here because the sauna rides behind a WiFi range extender that doesn't
 * hold a DHCP reservation cleanly.
 *
 * Why it's "patient": the sauna answers SLOWLY through the extender. An earlier
 * version fired 254 connections at once with a 1.2s timeout and routinely missed
 * it (verified 2026-12-06: the sauna at .220 only showed up with a ~5s+ wait).
 * So this version:
 *   1. Checks the most likely addresses first (last known-good IP, the current IP)
 *      and the addresses right around them — DHCP usually only nudges the IP a bit.
 *   2. Only then sweeps the whole subnet, in small batches, so we don't flood the
 *      extender with hundreds of simultaneous connections.
 * Worst case (sauna genuinely gone) is roughly 40-50 seconds; the common case
 * (IP moved a few numbers) is found in the first batch, ~5 seconds.
 */

import * as net from 'net';
import * as os from 'os';
import { TCP_PORT } from './gizwits/protocol';

/** How long to wait for each address to answer. The extender is slow — keep this generous. */
const PROBE_TIMEOUT_MS = 5000;
/** How many addresses to try at the same time during the full sweep. */
const BATCH_SIZE = 32;
/** How far either side of a known address to check first (e.g. .216 -> .196..236). */
const NEARBY_RANGE = 20;

/** The /24 prefixes (e.g. "192.168.86") of every non-internal IPv4 interface. */
function localSubnets(): string[] {
  const bases = new Set<string>();
  for (const addrs of Object.values(os.networkInterfaces())) {
    for (const a of addrs ?? []) {
      if (a.family === 'IPv4' && !a.internal) {
        const p = a.address.split('.');
        bases.add(`${p[0]}.${p[1]}.${p[2]}`);
      }
    }
  }
  return [...bases];
}

/** Split "192.168.86.216" into its /24 prefix and last number, or null if it isn't an IPv4 address. */
function splitIp(ip: string): { base: string; last: number } | null {
  const m = /^(\d{1,3}\.\d{1,3}\.\d{1,3})\.(\d{1,3})$/.exec(ip.trim());
  if (!m) return null;
  const last = Number(m[2]);
  return last >= 1 && last <= 254 ? { base: m[1], last } : null;
}

/** True if something accepts a TCP connection on ip:port within the timeout. */
function portOpen(ip: string, port: number, timeoutMs: number): Promise<boolean> {
  return new Promise((resolve) => {
    const sock = new net.Socket();
    let done = false;
    const finish = (ok: boolean) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve(ok);
    };
    sock.setTimeout(timeoutMs);
    sock.once('connect', () => finish(true));
    sock.once('timeout', () => finish(false));
    sock.once('error', () => finish(false));
    sock.connect(port, ip);
  });
}

/**
 * Build the list of addresses to try, most likely first, with no duplicates:
 * exact hints -> addresses near each hint -> every other address on each subnet.
 */
function candidateOrder(hints: string[]): string[] {
  const ordered: string[] = [];
  const seen = new Set<string>();
  const add = (ip: string) => {
    if (!seen.has(ip)) {
      seen.add(ip);
      ordered.push(ip);
    }
  };

  const parsedHints = hints.map(splitIp).filter((h): h is { base: string; last: number } => h !== null);

  // 1. The exact hinted addresses.
  for (const h of parsedHints) add(`${h.base}.${h.last}`);

  // 2. Addresses near each hint, closest first (.217, .215, .218, .214, ...).
  for (const h of parsedHints) {
    for (let d = 1; d <= NEARBY_RANGE; d++) {
      for (const n of [h.last + d, h.last - d]) {
        if (n >= 1 && n <= 254) add(`${h.base}.${n}`);
      }
    }
  }

  // 3. Everything else, on the hints' subnets first, then any other local subnet.
  const subnets = [...new Set([...parsedHints.map((h) => h.base), ...localSubnets()])];
  for (const base of subnets) {
    for (let i = 1; i <= 254; i++) add(`${base}.${i}`);
  }
  return ordered;
}

/**
 * Find the sauna. `hints` are addresses it's likely to be at (e.g. the last
 * address that worked, and the one we're currently configured for).
 * Returns the first address with the sauna's control port open, or null.
 */
export async function findSaunaIp(hints: (string | null | undefined)[] = []): Promise<string | null> {
  const candidates = candidateOrder(hints.filter((h): h is string => !!h));

  // Probe in small batches; stop at the first batch that finds the sauna.
  for (let i = 0; i < candidates.length; i += BATCH_SIZE) {
    const batch = candidates.slice(i, i + BATCH_SIZE);
    const results = await Promise.all(
      batch.map((ip) => portOpen(ip, TCP_PORT, PROBE_TIMEOUT_MS).then((ok) => (ok ? ip : null))),
    );
    // Prefer the earliest (most likely) candidate in the batch if several answer.
    const found = results.find((r) => r !== null);
    if (found) return found;
  }
  return null;
}
