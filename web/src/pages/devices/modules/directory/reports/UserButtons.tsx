import { useState } from "react";
import { useAuth } from "../../../../../auth/AuthContext";
import { Button } from "../../../../../components/ui";
import { ResetPasswordDialog } from "../ResetPasswordDialog";
import type { DirectoryStatus, UserRow } from "../types";
import { UserActionDialog, type UserAction } from "../UserActionDialog";

/**
 * The help-desk changes on a user in a report, with the same rules and dialogs as on the Users card: none on a
 * protected account, and a service account only by someone who may manage the directory.
 */
export function useUserButtons(deviceId: string, status: DirectoryStatus, writable: boolean, changed: () => void) {
  const { can } = useAuth();
  const [acting, setActing] = useState<{ user: UserRow; action: UserAction } | null>(null);
  const [resetting, setResetting] = useState<UserRow | null>(null);
  const help = can("ad.helpdesk") && !status.readOnly && writable;
  const manage = can("ad.manage") && !status.readOnly && writable;
  const buttons = (u: UserRow) =>
    help &&
    u.protection !== "protected" &&
    (u.protection !== "service" || manage) && (
      <span className="inline-flex flex-wrap justify-end gap-1">
        {u.lockedOut && (
          <Button size="sm" onClick={() => setActing({ user: u, action: "user_unlock" })}>
            Unlock
          </Button>
        )}
        <Button size="sm" onClick={() => setResetting(u)}>
          Reset password
        </Button>
        <Button size="sm" onClick={() => setActing({ user: u, action: u.enabled ? "user_disable" : "user_enable" })}>
          {u.enabled ? "Disable" : "Enable"}
        </Button>
      </span>
    );
  const dialogs = (
    <>
      <UserActionDialog
        deviceId={deviceId}
        recycleBin={status.recycleBinEnabled}
        target={acting}
        onClose={(c) => {
          setActing(null);
          if (c) changed();
        }}
      />
      <ResetPasswordDialog
        deviceId={deviceId}
        minLength={status.passwordPolicy.minLength}
        user={resetting}
        onClose={(c) => {
          setResetting(null);
          if (c) changed();
        }}
      />
    </>
  );
  return { buttons, dialogs };
}
