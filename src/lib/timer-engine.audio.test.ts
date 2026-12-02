import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createTimerEngine } from './timer-engine.ts';
import type { TimerConfig } from '../types/timer.ts';

// Audio stub whose clock follows the (fake) wall clock unless frozen,
// like iOS suspending the audio context with the screen off.
let frozenAt: number | null = null;
let oscillators: { startArg: number | undefined; stoppedEarly: boolean }[] = [];

class FakeAudioContext {
  state = 'running';
  resume() {
    return Promise.resolve();
  }
  get currentTime() {
    return (frozenAt ?? Date.now()) / 1000;
  }
  get destination() {
    return {};
  }
  createOscillator() {
    const rec = { startArg: undefined as number | undefined, stoppedEarly: false };
    oscillators.push(rec);
    return {
      connect: vi.fn(),
      disconnect: vi.fn(),
      frequency: { value: 0 },
      start: (when?: number) => {
        rec.startArg = when;
      },
      stop: (when?: number) => {
        if (when === 0) rec.stoppedEarly = true;
      },
    };
  }
  createGain() {
    return {
      connect: vi.fn(),
      gain: { value: 0, setValueAtTime: vi.fn(), exponentialRampToValueAtTime: vi.fn() },
    };
  }
  createBuffer() {
    return {};
  }
  createBufferSource() {
    return { buffer: null, connect: vi.fn(), start: vi.fn() };
  }
}

const config: TimerConfig = {
  stations: [{ name: 'A', workSeconds: 10, pauseSeconds: 5, isWarmup: false, howto: '' }],
  rounds: 2,
  roundPause: 0,
};

const live = () => oscillators.filter((o) => o.startArg === undefined).length;
const scheduled = () => oscillators.filter((o) => o.startArg !== undefined && !o.stoppedEarly);

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date('2026-12-01T10:00:00Z'));
  frozenAt = null;
  oscillators = [];
  vi.stubGlobal('AudioContext', FakeAudioContext);
  vi.stubGlobal('navigator', {
    ...globalThis.navigator,
    wakeLock: { request: vi.fn().mockResolvedValue({ release: vi.fn() }) },
  });
});

afterEach(() => {
  vi.useRealTimers();
});

describe('timer-engine scheduled tones', () => {
  it('schedules the countdown and phase-change beeps on the audio clock', () => {
    const engine = createTimerEngine(config);
    engine.start();

    expect(live()).toBe(1); // start beep
    const t0 = Date.now() / 1000;
    expect(scheduled().map((o) => o.startArg! - t0)).toEqual([7, 8, 9, 10]);

    vi.advanceTimersByTime(10_000);
    // Boundary beep was pre-scheduled: no extra live beep, nothing cut short,
    // and the pause phase got its own schedule.
    expect(live()).toBe(1);
    expect(scheduled().map((o) => o.startArg! - t0)).toEqual([7, 8, 9, 10, 12, 13, 14, 15]);
    engine.dispose();
  });

  it('falls back to live beeps when the audio clock was suspended', () => {
    const engine = createTimerEngine(config);
    engine.start();
    frozenAt = Date.now(); // screen off: audio clock stops

    vi.advanceTimersByTime(9_500);

    // The stale tones were cancelled on the first tick, then the countdown
    // (7, 8, 9 s) beeped live.
    expect(oscillators.filter((o) => o.stoppedEarly)).toHaveLength(4);
    expect(scheduled()).toHaveLength(0);
    expect(live()).toBe(4);
    engine.dispose();
  });

  it('cancels scheduled tones on pause and reschedules on resume', () => {
    const engine = createTimerEngine(config);
    engine.start();
    vi.advanceTimersByTime(2_000);
    engine.pause();
    expect(scheduled()).toHaveLength(0);
    expect(oscillators.filter((o) => o.stoppedEarly)).toHaveLength(4);

    vi.advanceTimersByTime(60_000);
    engine.resume();
    const t = Date.now() / 1000;
    expect(scheduled().map((o) => o.startArg! - t)).toEqual([5, 6, 7, 8]);
    engine.dispose();
  });

  it('plays the done tone from the schedule, not twice', () => {
    const short: TimerConfig = {
      stations: [{ name: 'A', workSeconds: 5, pauseSeconds: 0, isWarmup: false, howto: '' }],
      rounds: 1,
      roundPause: 0,
    };
    const engine = createTimerEngine(short);
    engine.start();
    vi.advanceTimersByTime(6_000);
    expect(engine.getState().phase).toBe('done');
    expect(live()).toBe(1); // only the start beep was live
    expect(scheduled()).toHaveLength(4); // 3 countdown + done
    engine.dispose();
  });
});
