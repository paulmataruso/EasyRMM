import { useApi } from "../../../api/hooks";
import type { Organization } from "../../../api/types";
import { useAuth } from "../../../auth/AuthContext";
import { Spinner } from "../../../components/ui";
import { CustomFieldDefinitions } from "../../docs/CustomFields";
import type { LevelTabProps } from "../levelTabs";

/** The custom fields of an organization and the shared ones that apply to it (ADR-0066, slice 6). */
export function CustomFieldsTab({ id }: LevelTabProps) {
  const { can } = useAuth();
  const org = useApi<Organization>(`/organizations/${id}`);
  if (!org.data) return <Spinner />;
  return <CustomFieldDefinitions organizationId={id} canManage={org.data.canManage} canManageShared={can("settings.manage")} />;
}
