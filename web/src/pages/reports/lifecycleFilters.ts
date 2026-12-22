// The lifecycle report's filters (ADR-0118), for the report and its schedule.

export const WARRANTY_FILTERS: [string, string][] = [
  ["", "Any warranty"],
  ["expired", "Expired"],
  ["expiring", "Ending soon"],
  ["active", "Active"],
  ["unknown", "Unknown"],
];

export const SUPPORT_FILTERS: [string, string][] = [
  ["", "Any support"],
  ["ended", "Ended"],
  ["ending", "Ending soon"],
  ["supported", "Supported"],
  ["unknown", "Unknown"],
  ["unsupported", "Unsupported"],
];
