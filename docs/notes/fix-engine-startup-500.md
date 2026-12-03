# fix/engine-startup-500

## For the changelog
- Fixed: after the patching engine started, agent check-ins (and every other agent request with a body) failed with HTTP 500
  until something else had used the engine's JSON options. The first check-in after a host upgrade now succeeds.

## Cause
`ContractJson.Options` was built with `JsonSerializerDefaults.Web` and no type-info resolver. System.Text.Json fills the
default resolver in only on the first Serialize/Deserialize. `AgentRequestLists.RefuseNullLists` (the filter on every agent
route) calls `Options.GetTypeInfo(...)` first, which throws "metadata ... was not provided by TypeInfoResolver of type <null>"
on options that were never used. After a start nothing had serialized yet, so check-ins got 500 until some other request
(admin call, settings load, a worker task) used the options. Not a race; the failure ended when the options were first used.

## Fix
`ContractJson.Create()` sets `TypeInfoResolver = new DefaultJsonTypeInfoResolver()` at once.

## Proven
- New `ColdStartTests` (backend/Tests/Integration): starts the real API assembly as a child process (the in-process test host
  is warm and cannot show this), enrolls 16 agents, restarts the process, and sends all first check-ins the moment the port
  opens. Failed before the fix (500, the exception above); passes after.
- Full `dotnet test EasyPatch.slnx` in `mcr.microsoft.com/dotnet/sdk:10.0` (10.0.404): 370 agent + 336 engine tests pass.
- `docker build -f easypatch/deployment/server/Dockerfile easypatch` builds.
- Not run on a real host.

## Release
The engine version (1.13.7) is not changed here; a release that ships this fix needs it bumped (orchestrator).
