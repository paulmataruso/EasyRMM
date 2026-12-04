package compliance

// SelectedSQL is a condition for a query over compliance_results aliased r: the result's control is reached by a
// pack the organization selected (ADR-0078, section 7). A control is reached when a selected pack holds it, when
// a selected framework or cross-reference pack maps it, or when a selected pack's profile lists it. An
// organization that selected no pack is not limited, so an earlier scan's result is never hidden by a missing choice.
const SelectedSQL = `(NOT EXISTS (SELECT 1 FROM compliance_org_packs sp WHERE sp.organization_id = r.organization_id)
	OR r.control_id IN (
		SELECT c.id FROM compliance_controls c JOIN compliance_org_packs o ON o.pack_id = c.pack_id WHERE o.organization_id = r.organization_id
		UNION SELECT m.control_id FROM compliance_mappings m JOIN compliance_org_packs o ON o.pack_id = m.pack_id WHERE o.organization_id = r.organization_id
		UNION SELECT pc.control_id FROM compliance_profile_controls pc
			JOIN compliance_profiles p ON p.key = pc.profile_key AND p.version = pc.profile_version
			JOIN compliance_org_packs o ON o.pack_id = p.pack_id WHERE o.organization_id = r.organization_id))`
