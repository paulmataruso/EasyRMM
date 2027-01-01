import { Fragment, Suspense, useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { NavLink, Outlet, useLocation, useNavigate } from "react-router";
import { lazyPage, PageFrame } from "../lib/lazyPage";
import { Bell, Building2, CalendarClock, FileBarChart, FileCode2, HandHelping, LayoutDashboard, LifeBuoy, ListChecks, LogOut, Menu, Monitor, Moon, PackageSearch, ScrollText, Settings, ShieldCheck, Sun, UserCircle, Workflow, X } from "lucide-react";
import { useApi, useWaitingDevices } from "../api/hooks";
import type { AlertSummary } from "../api/types";
import { useAuth } from "../auth/AuthContext";
import { plural } from "../lib/format";
import { applyTheme, getStoredTheme, storeTheme, type Theme } from "../lib/theme";
import { SectionNav } from "../nav/SectionNav";
import { backTarget, SECTION_PERMISSION, sectionFor, type SectionId } from "../nav/sections";
import { isRail, loadWidth, RAIL_WIDTH, storeWidth } from "../nav/resize";
import { sidebarWidth } from "../nav/width";
import { ALERT_PARAM } from "../pages/alerts/alertLink";
import { CertificateBanner } from "./CertificateBanner";
import { KeyAtNewNameBanner } from "./KeyAtNewNameBanner";
import { PackageGapBanner } from "./PackageGapBanner";
import { UpgradeBanner } from "./UpgradeBanner";
import { SidebarResizer } from "./SidebarResizer";
import { SideNavContext } from "./sideNavSlot";
import { UniversalSearch } from "../search/UniversalSearch";
import { cx } from "./ui";

interface NavItem {
  to: string;
  label: string;
  icon: ReactNode;
  end?: boolean;
  /** A count beside the label, such as active alerts; critical makes it red. */
  count?: { value: number; label: string; critical: boolean };
}

export function useTheme(): [Theme, () => void] {
  const [theme, setTheme] = useState<Theme>(() => getStoredTheme());
  useEffect(() => applyTheme(theme), [theme]);
  return [
    theme,
    () =>
      setTheme((t) => {
        const next = t === "dark" ? "light" : "dark";
        storeTheme(next);
        return next;
      }),
  ];
}

export function ThemeToggle({ className }: { className?: string }) {
  const [theme, toggle] = useTheme();
  return (
    <button
      type="button"
      onClick={toggle}
      aria-label={theme === "dark" ? "Switch to light theme" : "Switch to dark theme"}
      title={theme === "dark" ? "Light theme" : "Dark theme"}
      className={cx("inline-flex size-8 items-center justify-center rounded-md text-muted hover:bg-hover hover:text-fg", className)}
    >
      {theme === "dark" ? <Sun className="size-4" aria-hidden /> : <Moon className="size-4" aria-hidden />}
    </button>
  );
}

/**
 * Logo mark plus wordmark. The wordmark's colors are made for dark backgrounds; `onDark` is for surfaces that are
 * dark in both themes (the sidebar), otherwise the light-background variant is shown in the light theme.
 */
export function Logo({ className, onDark = false, large = false }: { className?: string; onDark?: boolean; large?: boolean }) {
  const mark = large ? "size-12" : "size-8";
  const word = cx("w-auto", large ? "h-10" : "h-7");
  return (
    <span className={cx("inline-flex items-center gap-2", className)}>
      <img src="/logo.svg" alt="" className={cx("shrink-0", mark)} />
      {onDark ? (
        <img src="/wordmark.svg" alt="EasyRMM" className={word} />
      ) : (
        <>
          <img src="/wordmark.svg" alt="EasyRMM" className={cx("hidden dark:block", word)} />
          <img src="/wordmark-light.svg" alt="EasyRMM" className={cx("dark:hidden", word)} />
        </>
      )}
    </span>
  );
}

/** An alert's card, over any page that lists alerts (?alert=<id>); fetched the first time one opens. */
export const AlertCard = lazyPage(() => import("../pages/alerts/AlertDetail").then((m) => m.AlertCard));

/** The main menu item that leads to each section. */
const SECTION_HOME: Record<SectionId, string> = {
  organizations: "/organizations",
  devices: "/devices",
  alerts: "/alerts",
  logs: "/logs",
  scripts: "/scripts",
  jobs: "/jobs",
  patching: "/patching",
  scheduled: "/scheduled",
  automations: "/automations",
  software: "/software",
  quickassist: "/quickassist",
  settings: "/settings",
};

export function AppLayout() {
  const { session, can, canGlobal, signOut } = useAuth();
  const navigate = useNavigate();
  const location = useLocation();
  const [mobileOpen, setMobileOpen] = useState(false);
  const [sideNavSlot, setSideNavSlot] = useState<HTMLElement | null>(null);
  // Where focus goes once the sidebar has changed: a section's Back button, or the main menu's item for the section left.
  const [focusNext, setFocusNext] = useState<"back" | SectionId | null>(null);
  // Back to the main menu happens inside the mobile drawer, which stays open to show it.
  const keepDrawer = useRef(false);
  const menuList = useRef<HTMLUListElement>(null);
  const focused = useCallback(() => setFocusNext(null), []);

  useEffect(() => {
    if (!keepDrawer.current) setMobileOpen(false);
    keepDrawer.current = false;
  }, [location.pathname, location.search]);
  // Once an alert's card has opened it stays mounted, so that closing it hands focus back to the link that opened it.
  const [alertCard, setAlertCard] = useState(false);
  if (!alertCard && can("alert.view") && new URLSearchParams(location.search).has(ALERT_PARAM)) setAlertCard(true);
  const pageSection = sectionFor(location.pathname);
  const allowed = ((): boolean => {
    switch (pageSection) {
      case null:
        return false;
      case "organizations":
        return true;
      case "settings":
        return can("user.view") || can("audit.view") || can("settings.manage");
      default:
        return can(SECTION_PERMISSION[pageSection]);
    }
  })();
  // The URL alone says which navigation shows, so the browser's Back restores it with the page.
  const section = allowed ? pageSection : null;
  const back = section ? backTarget(section, location.pathname, location.search) : null;
  // A section's tree may ask for a wider sidebar (nav/width.ts); the main menu and settings keep the standard width.
  // Moving between trees keeps the last width until the next tree has measured itself.
  const [treeWidth, setTreeWidth] = useState<number | null>(null);
  const wide = section && section !== "settings" && section !== "quickassist" ? treeWidth : null;
  // The width the operator dragged the sidebar to (large screens), kept in the browser; it wins over a tree's width until reset.
  // At rail width the sidebar shows the main menu's icons only, whatever page is open.
  const [chosen, setChosen] = useState<number | null>(() => loadWidth());
  const rail = isRail(chosen);
  const asideRef = useRef<HTMLElement>(null);
  const setWidth = useCallback((w: number | null) => {
    setChosen(w);
    storeWidth(w);
  }, []);
  const asideStyle = chosen !== null ? { width: chosen, maxWidth: "50vw" } : wide === null ? undefined : { width: sidebarWidth(wide) };

  useEffect(() => {
    if (focusNext === null || focusNext === "back" || section !== null) return;
    menuList.current?.querySelector<HTMLElement>(`[data-nav="${SECTION_HOME[focusNext]}"]`)?.focus();
    setFocusNext(null);
  }, [focusNext, section]);

  const alerts = useApi<AlertSummary>(can("alert.view") ? "/alerts/summary" : null, undefined, { refetchInterval: 60_000 });
  const help = useApi<{ open: number }>(can("alert.view") ? "/help-requests/count" : null, undefined, { refetchInterval: 30_000 });
  const helpOpen = help.data?.open ?? 0;
  const waiting = useWaitingDevices(canGlobal("enrollment.manage"));
  const quick = useApi<{ waiting: number }>(can("quickassist.view") ? "/quickassist/waiting" : null, undefined, { refetchInterval: 5_000 });
  const quickWaiting = quick.data?.waiting ?? 0;

  const nav: NavItem[] = [
    { to: "/", label: "Dashboard", icon: <LayoutDashboard className="size-4" aria-hidden />, end: true },
    { to: "/organizations", label: "Organizations", icon: <Building2 className="size-4" aria-hidden /> },
  ];
  if (can("device.view")) {
    nav.push({
      to: "/devices",
      label: "Devices",
      icon: <Monitor className="size-4" aria-hidden />,
      count: waiting > 0 ? { value: waiting, label: `${plural(waiting, "device")} waiting for approval`, critical: false } : undefined,
    });
  }
  if (can("alert.view")) {
    const s = alerts.data;
    nav.push({
      to: "/alerts",
      label: "Alerts",
      icon: <Bell className="size-4" aria-hidden />,
      count: s && s.active > 0 ? { value: s.active, label: `${s.active} active, ${s.critical} critical`, critical: s.critical > 0 } : undefined,
    });
  }
  if (can("alert.view")) {
    nav.push({
      to: "/help-requests",
      label: "Help requests",
      icon: <HandHelping className="size-4" aria-hidden />,
      count: helpOpen > 0 ? { value: helpOpen, label: `${plural(helpOpen, "help request")} waiting for someone to take`, critical: false } : undefined,
    });
  }
  if (can("log.view") && can("device.view")) {
    nav.push({ to: "/logs", label: "Logging", icon: <ScrollText className="size-4" aria-hidden /> });
  }
  if (can("patch.view") && can("device.view")) {
    nav.push({ to: "/patching", label: "Patching", icon: <ShieldCheck className="size-4" aria-hidden /> });
  }
  if (can("script.view")) {
    nav.push({ to: "/scripts", label: "Scripts", icon: <FileCode2 className="size-4" aria-hidden /> });
  }
  if (can("script.run")) {
    nav.push({ to: "/scheduled", label: "Scheduled", icon: <CalendarClock className="size-4" aria-hidden /> });
  }
  if (can("job.view")) {
    nav.push({ to: "/jobs", label: "Jobs", icon: <ListChecks className="size-4" aria-hidden /> });
  }
  if (can("software.manage")) {
    nav.push({ to: "/software", label: "Software", icon: <PackageSearch className="size-4" aria-hidden /> });
  }
  if (can("automation.view")) {
    nav.push({ to: "/automations", label: "Automations", icon: <Workflow className="size-4" aria-hidden /> });
  }
  if (can("report.view") && (can("device.view") || can("software.view") || can("alert.view"))) {
    nav.push({ to: "/reports", label: "Reports", icon: <FileBarChart className="size-4" aria-hidden /> });
  }
  if (can("quickassist.view")) {
    nav.push({
      to: "/quickassist",
      label: "Quick Assist",
      icon: <LifeBuoy className="size-4" aria-hidden />,
      count: quickWaiting > 0 ? { value: quickWaiting, label: `${plural(quickWaiting, "support request")} waiting`, critical: false } : undefined,
    });
  }
  if (can("user.view") || can("audit.view") || can("settings.manage")) {
    nav.push({ to: "/settings", label: "Settings", icon: <Settings className="size-4" aria-hidden /> });
  }

  async function logout() {
    await signOut();
    navigate("/login", { replace: true });
  }

  const sidebarFor = (rail: boolean) => (
    <nav aria-label="Main" className="flex h-full flex-col bg-sidebar text-sidebar-fg">
      <div className={cx("flex h-14 items-center text-white", rail ? "justify-center px-2" : "justify-between px-4")}>
        {rail ? <img src="/logo.svg" alt="EasyRMM" className="size-8 shrink-0" /> : <Logo onDark />}
        <button type="button" className={cx("rounded p-1 lg:hidden", rail && "hidden")} onClick={() => setMobileOpen(false)} aria-label="Close menu">
          <X className="size-5" aria-hidden />
        </button>
      </div>
      {section && !rail ? (
        <SectionNav
          key={section}
          section={section}
          focusBack={focusNext === "back"}
          onFocused={focused}
          onWidth={setTreeWidth}
          backLabel={back!.label}
          onBack={() => {
            keepDrawer.current = true;
            if (back!.href === "/") setFocusNext(section);
            navigate(back!.href);
          }}
        />
      ) : (
      <ul ref={menuList} className="nav-enter flex-1 space-y-0.5 overflow-y-auto px-2 py-2">
        {nav.map((item) => (
          <li key={item.to}>
            <NavLink
              to={item.to}
              end={item.end}
              data-nav={item.to}
              aria-label={rail ? item.label : undefined}
              title={rail ? item.label : undefined}
              onClick={() => setFocusNext(sectionFor(item.to) ? "back" : null)}
              className={({ isActive }) =>
                cx(
                  "relative flex items-center gap-2.5 rounded-md py-2 text-sm transition-colors",
                  rail ? "justify-center px-0" : "px-3",
                  isActive ? "bg-sidebar-active font-medium text-white" : "hover:bg-sidebar-active/60 hover:text-white",
                )
              }
            >
              {item.icon}
              <span className={rail ? "sr-only" : "flex-1"}>{item.label}</span>
              {item.count && (
                <span
                  className={cx(
                    "rounded-full text-center font-semibold tabular-nums",
                    rail ? "absolute top-0 right-0.5 min-w-4 px-1 text-[10px] leading-4" : "min-w-5 px-1.5 text-xs leading-5",
                    item.count.critical ? "bg-danger text-white" : "bg-white/15 text-white",
                  )}
                  title={item.count.label}
                >
                  {item.count.value > 99 ? "99+" : item.count.value}
                  <span className="sr-only"> ({item.count.label})</span>
                </span>
              )}
            </NavLink>
          </li>
        ))}
      </ul>
      )}
      <div className="border-t border-white/10 px-2 py-2">
        <NavLink
          to="/account"
          aria-label={rail ? (session?.user.displayName ?? "Account") : undefined}
          title={rail ? (session?.user.displayName ?? "Account") : undefined}
          className={({ isActive }) =>
            cx("flex items-center gap-2.5 rounded-md py-2 text-sm", rail ? "justify-center px-0" : "px-3", isActive ? "bg-sidebar-active text-white" : "hover:bg-sidebar-active/60 hover:text-white")
          }
        >
          <UserCircle className="size-4" aria-hidden />
          <span className={rail ? "sr-only" : "min-w-0 flex-1"}>
            <span className="block truncate">{session?.user.displayName}</span>
            {/* The role goes under the name. EasyRMM roles are per organization, so only the platform-wide one is named. */}
            <span className="block truncate text-xs text-sidebar-fg/70">{session?.isSuperAdmin ? "Super administrator" : session?.user.email}</span>
          </span>
        </NavLink>
        <button
          type="button"
          onClick={logout}
          aria-label={rail ? "Sign out" : undefined}
          title={rail ? "Sign out" : undefined}
          className={cx("mt-0.5 flex w-full items-center gap-2.5 rounded-md py-2 text-sm hover:bg-sidebar-active/60 hover:text-white", rail ? "justify-center px-0" : "px-3")}
        >
          <LogOut className="size-4" aria-hidden />
          {rail ? <span className="sr-only">Sign out</span> : "Sign out"}
        </button>
      </div>
    </nav>
  );

  return (
    <SideNavContext.Provider value={sideNavSlot}>
      <div className="flex h-full">
        <a href="#main" className="sr-only focus:not-sr-only focus:fixed focus:top-2 focus:left-2 focus:z-50 focus:rounded focus:bg-surface focus:px-3 focus:py-2">
          Skip to content
        </a>
        <aside ref={asideRef} className="relative hidden w-60 shrink-0 lg:block" style={asideStyle}>
          {sidebarFor(rail)}
          <SidebarResizer current={() => asideRef.current?.offsetWidth ?? RAIL_WIDTH} onChange={setWidth} onReset={() => setWidth(null)} />
        </aside>
        {mobileOpen && (
          <div className="fixed inset-0 z-40 lg:hidden">
            <div className="absolute inset-0 bg-black/50" onClick={() => setMobileOpen(false)} aria-hidden />
            <aside className="relative h-full w-64 shadow-xl" style={wide === null ? undefined : { width: sidebarWidth(wide, true) }}>
              {sidebarFor(false)}
            </aside>
          </div>
        )}
        {/* A page's own section column (a device's sections); zero width while no page fills it. */}
        <div ref={setSideNavSlot} className="hidden w-52 shrink-0 overflow-y-auto border-r border-line bg-surface lg:block lg:empty:hidden" />
        <div className="flex min-w-0 flex-1 flex-col">
          <header className="flex h-14 shrink-0 items-center gap-2 border-b border-line bg-surface px-4">
            <button type="button" className="rounded-md p-1.5 text-muted hover:bg-hover lg:hidden" onClick={() => setMobileOpen(true)} aria-label="Open menu">
              <Menu className="size-5" aria-hidden />
            </button>
            <div className="lg:hidden">
              <Logo />
            </div>
            <div className="flex-1" />
            <UniversalSearch />
            <ThemeToggle />
          </header>
          <CertificateBanner />
          <PackageGapBanner />
          <UpgradeBanner />
          <KeyAtNewNameBanner />
          <main id="main" className="min-h-0 min-w-0 flex-1 overflow-y-auto px-4 py-5 sm:px-6 lg:px-8">
            <div className="mx-auto max-w-[1440px]">
              <PageFrame>
                {/* A page belongs to its path: another record starts with its own state and no dialog of the last one. */}
                <Fragment key={location.pathname}>
                  <Outlet />
                </Fragment>
                {alertCard && (
                  <Suspense fallback={null}>
                    <AlertCard />
                  </Suspense>
                )}
              </PageFrame>
            </div>
          </main>
        </div>
      </div>
    </SideNavContext.Provider>
  );
}

/** Centered layout for setup, sign-in, MFA and password pages. */
export function AuthShell({ children, title, subtitle, wide = false }: { children: ReactNode; title: string; subtitle?: ReactNode; wide?: boolean }) {
  return (
    <div className="flex min-h-full flex-col items-center justify-center px-4 py-10">
      <div className="absolute top-3 right-3">
        <ThemeToggle />
      </div>
      <div className={cx("w-full", wide ? "max-w-md" : "max-w-sm")}>
        <div className="mb-6 flex justify-center">
          <Logo large />
        </div>
        <main className="rounded-xl border border-line bg-surface p-6 shadow-sm">
          <h1 className="text-lg font-semibold">{title}</h1>
          {subtitle && <p className="mt-1 text-sm text-muted">{subtitle}</p>}
          <div className="mt-5">{children}</div>
        </main>
      </div>
    </div>
  );
}
