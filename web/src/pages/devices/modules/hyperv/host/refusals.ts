/** What each refusal code of the host scripts says to a person. Codes already in `core/refusals.ts` are not repeated. */
export const HOST_REFUSALS: Record<string, string> = {
  jobs_running: "The service is not restarted now: Hyper-V or EasyRMM is still working on something, and a restart would stop Hyper-V tracking it. Wait for it to end in Tasks, then try again.",
  clustered_host: "This computer is a failover cluster node. Restart the service in Failover Cluster Manager.",
};
