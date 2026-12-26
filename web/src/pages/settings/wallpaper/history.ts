// Undo and redo for the design editor. Changes that carry the same key (typing in one box, one drag) are one step.

import { useCallback, useState } from "react";

interface State<T> {
  past: T[];
  present: T;
  future: T[];
  key: string | null;
}

const MAX_STEPS = 100;

export function useHistory<T>(initial: T) {
  const [state, setState] = useState<State<T>>({ past: [], present: initial, future: [], key: null });
  const change = useCallback((next: (value: T) => T, key: string | null = null) => {
    setState((s) => {
      const present = next(s.present);
      if (present === s.present) return s;
      const merge = key !== null && key === s.key;
      return { past: merge ? s.past : [...s.past.slice(1 - MAX_STEPS), s.present], present, future: [], key };
    });
  }, []);
  /** Ends a run of merged changes: the next one is a step of its own. */
  const settle = useCallback(() => setState((s) => (s.key === null ? s : { ...s, key: null })), []);
  const undo = useCallback(() => {
    setState((s) => {
      const previous = s.past.at(-1);
      return previous === undefined ? s : { past: s.past.slice(0, -1), present: previous, future: [s.present, ...s.future], key: null };
    });
  }, []);
  const redo = useCallback(() => {
    setState((s) => {
      const [next, ...future] = s.future;
      return next === undefined ? s : { past: [...s.past, s.present], present: next, future, key: null };
    });
  }, []);
  return { value: state.present, change, settle, undo, redo, canUndo: state.past.length > 0, canRedo: state.future.length > 0 };
}
