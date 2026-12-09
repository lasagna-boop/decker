import { useEffect, useRef } from 'react';

/** Fire once on touch-down, then keep firing while the finger stays on the key. */
export function useRepeatPress(fire: () => void, { delay = 380, interval = 170 } = {}) {
  const fireRef = useRef(fire);
  fireRef.current = fire;
  const timers = useRef<{ start?: ReturnType<typeof setTimeout>; loop?: ReturnType<typeof setInterval> }>({});

  function stop() {
    if (timers.current.start) clearTimeout(timers.current.start);
    if (timers.current.loop) clearInterval(timers.current.loop);
    timers.current = {};
  }

  function start() {
    stop();
    fireRef.current();
    timers.current.start = setTimeout(() => {
      timers.current.loop = setInterval(() => fireRef.current(), interval);
    }, delay);
  }

  useEffect(() => stop, []);

  return { onPressIn: start, onPressOut: stop };
}
