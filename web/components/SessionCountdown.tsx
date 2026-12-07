interface Props {
  /** Minutes left on the sauna's own session timer, or null when the sauna is off. */
  remainingMinutes: number | null;
}

/** When this many minutes (or fewer) are left, the countdown turns orange. */
const ENDING_SOON_MIN = 10;

/** 86 -> "1h 26m", 26 -> "26 min", 0 -> "0 min". */
function formatRemaining(min: number): string {
  if (min < 60) return `${min} min`;
  const h = Math.floor(min / 60);
  const m = min % 60;
  return `${h}h ${m.toString().padStart(2, "0")}m`;
}

/**
 * Big "time left in session" countdown for the home screen.
 * The number comes straight from the sauna, which counts its timer down itself
 * while running — so it stays correct even if the app is closed and reopened.
 */
export function SessionCountdown({ remainingMinutes }: Props) {
  if (remainingMinutes === null) return null;

  const endingSoon = remainingMinutes <= ENDING_SOON_MIN;

  return (
    <div className="mt-2 flex flex-col items-center text-center" aria-live="polite">
      <div
        className={`text-4xl font-semibold tabular-nums leading-none ${
          endingSoon ? "text-ember" : "text-text"
        }`}
      >
        {formatRemaining(remainingMinutes)}
      </div>
      <div className="mt-1 text-xs uppercase tracking-wider text-muted">
        {remainingMinutes === 0 ? "Session ending" : "left in session"}
      </div>
    </div>
  );
}
