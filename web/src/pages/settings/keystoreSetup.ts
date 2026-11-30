import { useSyncExternalStore } from "react";

// A keystore setup that is under way (ADR-0081, amended 2026-11-30). The recovery code is shown once, so the setup is
// kept for as long as this page is loaded, not only while the Keystore tab is shown: going to another tab and back
// finds it where it was. It is in memory only, never in storage, belongs to the person who started it, and a reload
// of the page is asked about first.

export interface KeystoreSetup {
  /** The user who started it; nobody else is shown it. */
  owner: string;
  code: string;
  version: number;
  step: "save" | "prove";
  downloaded: boolean;
  saved: boolean;
}

let current: KeystoreSetup | null = null;
const listeners = new Set<() => void>();

function warnBeforeLeaving(e: BeforeUnloadEvent) {
  e.preventDefault();
}

function set(next: KeystoreSetup | null) {
  if (typeof window !== "undefined") {
    if (next && !current) window.addEventListener("beforeunload", warnBeforeLeaving);
    if (!next && current) window.removeEventListener("beforeunload", warnBeforeLeaving);
  }
  current = next;
  for (const l of listeners) l();
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

/** Forgets a setup under way: when it is finished or started over, and between tests. */
export function forgetKeystoreSetup(): void {
  set(null);
}

/**
 * The setup under way for this user, with how to begin, change and forget it. Another user's is never returned, and is
 * forgotten.
 */
export function useKeystoreSetup(user: string) {
  const held = useSyncExternalStore(
    subscribe,
    () => current,
    () => null,
  );
  const setup = held && held.owner === user ? held : null;
  if (held && !setup) queueMicrotask(forgetKeystoreSetup);
  return {
    setup,
    begin: (code: string, version: number) => set({ owner: user, code, version, step: "save", downloaded: false, saved: false }),
    change: (patch: Partial<Pick<KeystoreSetup, "step" | "downloaded" | "saved">>) => {
      if (current) set({ ...current, ...patch });
    },
    forget: forgetKeystoreSetup,
  };
}
