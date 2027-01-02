import { useCallback, useEffect, useState, type ReactNode, type RefObject } from "react";
import { Maximize, Minimize, RotateCw } from "lucide-react";
import { Button } from "../../components/ui";

/**
 * The chrome shared by the two remote-desktop windows (ADR-0145 B): the MeshAgent device desktop
 * (`RemoteSessionPage`) and the Quick Assist Direct viewer (`DirectViewer`). A full-height page with a toolbar
 * (a title with an online dot, slots for the page's own switches and controls, Reconnect and native Fullscreen,
 * and the page's End button) over a full-bleed black stage. Both pages render it, so the two windows look and
 * behave alike.
 */
export function RemoteWindowShell({
  title,
  subtitle,
  leading,
  switcher,
  controls,
  onReconnect,
  reconnectDisabled = false,
  reconnectTitle = "Start this session again",
  stageRef,
  fullscreenDisabled = false,
  end,
  subheader,
  children,
}: {
  /** The window's name line (a `<Dot>` and the computer's name); rendered inside the toolbar's `<h1>`. */
  title: ReactNode;
  /** A quieter second line under the title (organization / site), hidden on phones. */
  subtitle?: ReactNode;
  /** The far-left slot (e.g. a back link), before the title. */
  leading?: ReactNode;
  /** The session-type switcher, rendered right after the title block. */
  switcher?: ReactNode;
  /** The page's own toolbar controls, pushed to the right before Reconnect (selects, help buttons, status). */
  controls?: ReactNode;
  onReconnect?: () => void;
  reconnectDisabled?: boolean;
  reconnectTitle?: string;
  /** The stage container; also the element made full screen. */
  stageRef: RefObject<HTMLDivElement | null>;
  fullscreenDisabled?: boolean;
  /** The End button or link; each page keeps its own (a window closes, a tab navigates). */
  end: ReactNode;
  /** An optional second toolbar row under the header (the Direct viewer's clipboard and file actions). */
  subheader?: ReactNode;
  /** The stage: a full-bleed iframe, canvas or overlay. */
  children: ReactNode;
}) {
  const fullscreen = useFullscreen(stageRef);
  return (
    <div className="flex h-full flex-col bg-canvas">
      {/* One row from sm up; on phones the switcher takes a second row so the name stays readable. */}
      <header className="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1.5 border-b border-line bg-surface px-2 py-1.5 sm:h-12 sm:flex-nowrap sm:px-3 sm:py-0">
        {leading}
        <div className="min-w-0 flex-1 sm:max-w-xs sm:flex-initial">
          <h1 className="flex items-center gap-1.5 truncate text-sm font-medium">{title}</h1>
          {subtitle && <p className="hidden truncate text-xs text-muted sm:block">{subtitle}</p>}
        </div>
        {switcher}
        <div className="hidden flex-1 sm:block" />
        {controls}
        {onReconnect && (
          <Button size="sm" variant="ghost" icon={<RotateCw className="size-3.5" aria-hidden />} onClick={onReconnect} disabled={reconnectDisabled} title={reconnectTitle}>
            <span className="hidden md:inline">Reconnect</span>
          </Button>
        )}
        <Button
          size="sm"
          variant="ghost"
          icon={fullscreen.active ? <Minimize className="size-3.5" aria-hidden /> : <Maximize className="size-3.5" aria-hidden />}
          onClick={fullscreen.toggle}
          disabled={!fullscreen.supported || fullscreenDisabled}
          title={fullscreen.active ? "Leave full screen (Esc)" : "Full screen"}
        >
          <span className="hidden md:inline">{fullscreen.active ? "Exit full screen" : "Full screen"}</span>
        </Button>
        {end}
      </header>
      {subheader}
      <div ref={stageRef} className="relative min-h-0 flex-1 bg-canvas">
        {children}
      </div>
    </div>
  );
}

export function useFullscreen(ref: RefObject<HTMLElement | null>) {
  const [active, setActive] = useState(false);
  useEffect(() => {
    const onChange = () => setActive(document.fullscreenElement !== null && document.fullscreenElement === ref.current);
    document.addEventListener("fullscreenchange", onChange);
    return () => document.removeEventListener("fullscreenchange", onChange);
  }, [ref]);
  const supported = typeof document !== "undefined" && document.fullscreenEnabled === true;
  const toggle = useCallback(() => {
    // Browsers refuse full screen without a user gesture or under a restrictive policy; the button then does nothing.
    const done = document.fullscreenElement ? document.exitFullscreen() : ref.current?.requestFullscreen();
    done?.catch(() => undefined);
  }, [ref]);
  return { active, supported, toggle };
}
