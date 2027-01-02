import { useEffect, type ComponentType, type ReactNode } from "react";
import { Navigate, Route, Routes, useLocation, useSearchParams } from "react-router";
import { useQueryClient } from "@tanstack/react-query";
import { keyFor } from "./api/hooks";
import type { AuthOptions } from "./api/types";
import { useAuth, type AuthStage } from "./auth/AuthContext";
import { keyAvailability } from "./auth/webauthn";
import { AlertCard, AppLayout, AuthShell } from "./components/Layout";
import { Button, ErrorState, Spinner } from "./components/ui";
import {
  afterSignIn,
  ForgotPasswordPage,
  LoginPage,
  MfaSetupRequiredPage,
  MfaVerifyPage,
  PasskeyPromptPage,
  RecoverPage,
  ResetPasswordPage,
  safeReturnTo,
  SetupPage,
} from "./pages/auth/AuthPages";
import { useReloadWhenOutdated } from "./lib/consoleBuild";
import { lazyPage, PageFrame, type LazyPage } from "./lib/lazyPage";

// Pages are fetched when first shown (signing in needs none of them), so the console starts with less to load.
const pages: LazyPage[] = [];
function page(load: () => Promise<ComponentType>): LazyPage {
  const lazy = lazyPage(load);
  pages.push(lazy);
  return lazy;
}
const DashboardPage = page(() => import("./pages/DashboardPage").then((m) => m.DashboardPage));
const OrganizationsPage = page(() => import("./pages/organizations/OrganizationsPage").then((m) => m.OrganizationsPage));
const OrganizationDetailPage = page(() => import("./pages/organizations/OrganizationDetailPage").then((m) => m.OrganizationDetailPage));
const GroupDetailPage = page(() => import("./pages/organizations/GroupDetailPage").then((m) => m.GroupDetailPage));
const SiteDetailPage = page(() => import("./pages/organizations/SiteDetailPage").then((m) => m.SiteDetailPage));
const QuickAssistPage = page(() => import("./pages/quickassist/QuickAssistPage").then((m) => m.QuickAssistPage));
const DirectScreenPage = page(() => import("./pages/quickassist/DirectScreenPage").then((m) => m.DirectScreenPage));
const SettingsPage = page(() => import("./pages/settings/SettingsPage").then((m) => m.SettingsPage));
const DesignEditorPage = page(() => import("./pages/settings/wallpaper/DesignEditorPage").then((m) => m.DesignEditorPage));
const UserDetailPage = page(() => import("./pages/settings/UserDetailPage").then((m) => m.UserDetailPage));
const AccountPage = page(() => import("./pages/account/AccountPage").then((m) => m.AccountPage));
const NotFoundPage = page(() => import("./pages/NotFoundPage").then((m) => m.NotFoundPage));
const AddDevicesPage = page(() => import("./pages/devices/AddDevicesPage").then((m) => m.AddDevicesPage));
const ApprovalsPage = page(() => import("./pages/devices/ApprovalsPage").then((m) => m.ApprovalsPage));
const DevicesPage = page(() => import("./pages/devices/DevicesPage").then((m) => m.DevicesPage));
const DeviceDetailPage = page(() => import("./pages/devices/DeviceDetailPage").then((m) => m.DeviceDetailPage));
const ConsoleSessionPage = page(() => import("./pages/devices/modules/hyperv/access/LaunchedConsole").then((m) => m.ConsoleRoute));
const RemoteSessionPage = page(() => import("./pages/devices/RemoteSessionPage").then((m) => m.RemoteSessionPage));
const GpoEditPage = page(() => import("./pages/devices/GpoEditPage").then((m) => m.GpoEditPage));
const ScriptsPage = page(() => import("./pages/scripts/ScriptsPage").then((m) => m.ScriptsPage));
const ScriptDetailPage = page(() => import("./pages/scripts/ScriptDetailPage").then((m) => m.ScriptDetailPage));
const ScriptFormPage = page(() => import("./pages/scripts/ScriptFormPage").then((m) => m.ScriptFormPage));
const ScheduledTasksPage = page(() => import("./pages/scheduled/ScheduledTasksPage").then((m) => m.ScheduledTasksPage));
const JobsPage = page(() => import("./pages/jobs/JobsPage").then((m) => m.JobsPage));
const HelpRequestsPage = page(() => import("./pages/helpdesk/HelpRequestsPage").then((m) => m.HelpRequestsPage));
const AlertsPage = page(() => import("./pages/alerts/AlertsPage").then((m) => m.AlertsPage));
const LogsPage = page(() => import("./pages/logs/LogsPage").then((m) => m.LogsPage));
const FromEasyPatchPage = page(() => import("./pages/patching/FromEasyPatch").then((m) => m.FromEasyPatchPage));
const PatchingPage = page(() => import("./pages/patching/PatchingPage").then((m) => m.PatchingPage));
const PatchingDevicePage = page(() => import("./pages/patching/PatchingDevicePage").then((m) => m.PatchingDevicePage));
const UpdatePage = page(() => import("./pages/patching/UpdatePage").then((m) => m.UpdatePage));
const SoftwareCatalogPage = page(() => import("./pages/software/SoftwareCatalogPage").then((m) => m.SoftwareCatalogPage));
const AutomationsPage = page(() => import("./pages/automations/AutomationsPage").then((m) => m.AutomationsPage));
const WorkflowEditor = page(() => import("./pages/automations/WorkflowEditor").then((m) => m.WorkflowEditor));
const ExecutionHistory = page(() => import("./pages/automations/ExecutionHistory").then((m) => m.ExecutionHistory));
const ReportsPage = page(() => import("./pages/reports/ReportsPage").then((m) => m.ReportsPage));
const JobDetailPage = page(() => import("./pages/jobs/JobDetailPage").then((m) => m.JobDetailPage));
const RunDetailPage = page(() => import("./pages/jobs/RunDetailPage").then((m) => m.RunDetailPage));

/** Fetches every page now. Tests call it so that pages render at once. */
export function preloadPages(): Promise<unknown> {
  return Promise.all([...pages, AlertCard].map((p) => p.preload()));
}

const stageRoutes: Record<Exclude<AuthStage, "loading" | "error" | "ready">, string> = {
  setup: "/setup",
  anonymous: "/login",
  mfa: "/login/mfa",
  "mfa-setup": "/login/mfa-setup",
};

function FullPageSpinner() {
  return (
    <div className="flex h-full items-center justify-center">
      <Spinner label="Loading EasyRMM…" />
    </div>
  );
}

function SessionError() {
  const { error, refresh } = useAuth();
  return (
    <AuthShell title="EasyRMM is unavailable">
      <ErrorState error={error} compact />
      <Button className="mt-2 w-full" onClick={() => void refresh()}>
        Try again
      </Button>
    </AuthShell>
  );
}

/** Renders children only in the given stage; otherwise routes to where the session needs to go. */
function Gate({ stage: required, children }: { stage: AuthStage; children: ReactNode }) {
  const { stage, showingRecoveryCodes, session } = useAuth();
  const location = useLocation();
  const [params] = useSearchParams();
  const queryClient = useQueryClient();

  if (stage === "loading") return <FullPageSpinner />;
  if (stage === "error") return <SessionError />;
  if (stage === required) return <>{children}</>;
  if (required === "mfa-setup" && stage === "ready" && showingRecoveryCodes) return <>{children}</>;

  if (stage === "ready") {
    const returnTo = safeReturnTo(params.get("returnTo"));
    // A sign-in that just finished here may offer a passkey first. Decided here rather than only by the page:
    // the session renders before the page's own navigation, and this redirect would otherwise win.
    if (session && (required === "anonymous" || required === "mfa")) {
      const options = queryClient.getQueryData<AuthOptions>(keyFor("/auth/options"));
      return <Navigate to={afterSignIn(session, returnTo, keyAvailability(options?.webauthn))} replace />;
    }
    return <Navigate to={returnTo} replace />;
  }

  const target = stageRoutes[stage];
  if (stage === "anonymous" || stage === "mfa") {
    // Preserve where the user was going.
    const current = required === "ready" ? `${location.pathname}${location.search}` : params.get("returnTo");
    const returnTo = safeReturnTo(current);
    return <Navigate to={returnTo !== "/" ? `${target}?returnTo=${encodeURIComponent(returnTo)}` : target} replace />;
  }
  return <Navigate to={target} replace />;
}

/** Old links and bookmarks to /patching?deviceId= open the device's own patching page (ADR-0072). */
function PatchingRoute() {
  const [params] = useSearchParams();
  const deviceId = params.get("deviceId");
  // The Alerts tab's own device filter stays a filter of that tab.
  return deviceId && params.get("tab") !== "alerts" ? <Navigate to={`/patching/devices/${encodeURIComponent(deviceId)}`} replace /> : <PatchingPage />;
}

/** Old links and bookmarks to /sites/:id?groupId= open the group's own page (ADR-0072). */
function SiteRoute() {
  const [params] = useSearchParams();
  const groupId = params.get("groupId");
  return groupId ? <Navigate to={`/groups/${encodeURIComponent(groupId)}`} replace /> : <SiteDetailPage />;
}

/** /devices/add?siteId= opens that site's Install tab (ADR-0072). */
function AddDevicesRoute() {
  const [params] = useSearchParams();
  const siteId = params.get("siteId");
  return siteId ? <Navigate to={`/sites/${encodeURIComponent(siteId)}?tab=install`} replace /> : <AddDevicesPage />;
}

export function App() {
  useReloadWhenOutdated();
  return (
    <Routes>
      <Route path="/setup" element={<Gate stage="setup"><SetupPage /></Gate>} />
      <Route path="/login" element={<Gate stage="anonymous"><LoginPage /></Gate>} />
      <Route path="/login/mfa" element={<Gate stage="mfa"><MfaVerifyPage /></Gate>} />
      <Route path="/login/mfa-setup" element={<Gate stage="mfa-setup"><MfaSetupRequiredPage /></Gate>} />
      <Route path="/login/passkey" element={<Gate stage="ready"><PasskeyPromptPage /></Gate>} />
      <Route path="/forgot-password" element={<Gate stage="anonymous"><ForgotPasswordPage /></Gate>} />
      {/* Reset and invitation links work whatever the browser's sign-in state. */}
      <Route path="/reset-password" element={<ResetPasswordPage />} />
      <Route path="/welcome" element={<ResetPasswordPage invite />} />
      <Route path="/recover" element={<RecoverPage />} />

      {/* Remote sessions take the whole window. */}
      <Route path="/devices/:id/remote/:kind" element={<Gate stage="ready"><PageFrame><RemoteSessionPage /></PageFrame></Gate>} />
      {/* The Quick Assist Direct viewer in its own window or tab (ADR-0145 B1). */}
      <Route path="/quickassist/sessions/:id/screen" element={<Gate stage="ready"><PageFrame><DirectScreenPage /></PageFrame></Gate>} />
      {/* A Hyper-V console or guest RDP session in its own window (ADR-0104). */}
      <Route path="/hyperv/sessions/:sessionId" element={<Gate stage="ready"><PageFrame><ConsoleSessionPage /></PageFrame></Gate>} />
      {/* So does the editor of one GPO, popped out of the Group Policy tab. */}
      <Route path="/devices/:id/gpo/:gpoId/edit" element={<Gate stage="ready"><PageFrame><GpoEditPage /></PageFrame></Gate>} />

      <Route element={<Gate stage="ready"><AppLayout /></Gate>}>
        <Route index element={<DashboardPage />} />
        <Route path="organizations" element={<OrganizationsPage />} />
        <Route path="organizations/:id" element={<OrganizationDetailPage />} />
        <Route path="sites/:id" element={<SiteRoute />} />
        <Route path="groups/:id" element={<GroupDetailPage />} />
        <Route path="devices" element={<DevicesPage />} />
        <Route path="devices/add" element={<AddDevicesRoute />} />
        <Route path="devices/approvals" element={<ApprovalsPage />} />
        <Route path="devices/:id" element={<DeviceDetailPage />} />
        <Route path="alerts" element={<AlertsPage />} />
        <Route path="help-requests" element={<HelpRequestsPage />} />
        <Route path="logs" element={<LogsPage />} />
        <Route path="scheduled" element={<ScheduledTasksPage />} />
        <Route path="scripts" element={<ScriptsPage />} />
        <Route path="scripts/new" element={<ScriptFormPage />} />
        <Route path="scripts/:id" element={<ScriptDetailPage />} />
        <Route path="scripts/:id/edit" element={<ScriptFormPage />} />
        <Route path="jobs" element={<JobsPage />} />
        <Route path="jobs/:id" element={<JobDetailPage />} />
        <Route path="jobs/:jobId/runs/:runId" element={<RunDetailPage />} />
        <Route path="patching" element={<PatchingRoute />} />
        <Route path="patching/devices/:id" element={<PatchingDevicePage />} />
        <Route path="patching/updates/:guid" element={<UpdatePage />} />
        <Route path="go/from-easypatch/:kind/:id" element={<FromEasyPatchPage />} />
        <Route path="quickassist" element={<QuickAssistPage />} />
        <Route path="software" element={<SoftwareCatalogPage />} />
        <Route path="automations" element={<AutomationsPage />} />
        <Route path="automations/:id" element={<WorkflowEditor />} />
        <Route path="automations/:id/history" element={<ExecutionHistory />} />
        <Route path="reports" element={<ReportsPage />} />
        <Route path="settings" element={<SettingsPage />} />
        <Route path="settings/names" element={<Navigate to="/settings?tab=names" replace />} />
        <Route path="settings/session-wallpaper/designs/:id" element={<DesignEditorPage />} />
        <Route path="users/:id" element={<UserDetailPage />} />
        <Route path="account" element={<AccountPage />} />
        <Route path="*" element={<NotFoundPage />} />
      </Route>
    </Routes>
  );
}
