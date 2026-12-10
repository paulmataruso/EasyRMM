# syntax=docker/dockerfile:1
# EasyPatch server image: the API (default entrypoint) and the background worker, built from one source tree.
# Build context: repository root.  docker build -f deployment/server/Dockerfile -t easypatch-server .

FROM mcr.microsoft.com/dotnet/sdk:10.0.405-alpine3.24 AS build
ENV DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
WORKDIR /src

# Restore first (cached unless project files change).
COPY global.json Directory.Build.props Directory.Packages.props ./
COPY shared/EasyPatch.Contracts/EasyPatch.Contracts.csproj shared/EasyPatch.Contracts/
COPY backend/Core/EasyPatch.Core.csproj backend/Core/
COPY backend/Infrastructure/EasyPatch.Infrastructure.csproj backend/Infrastructure/
COPY backend/API/EasyPatch.Api.csproj backend/API/
COPY backend/Worker/EasyPatch.Worker.csproj backend/Worker/
RUN dotnet restore backend/API/EasyPatch.Api.csproj \
 && dotnet restore backend/Worker/EasyPatch.Worker.csproj

COPY shared/ shared/
COPY backend/Core/ backend/Core/
COPY backend/Infrastructure/ backend/Infrastructure/
COPY backend/API/ backend/API/
COPY backend/Worker/ backend/Worker/
RUN dotnet publish backend/API/EasyPatch.Api.csproj -c Release --no-restore -o /out/api /p:UseAppHost=false \
 && dotnet publish backend/Worker/EasyPatch.Worker.csproj -c Release --no-restore -o /out/worker /p:UseAppHost=false

FROM mcr.microsoft.com/dotnet/aspnet:10.0.16-alpine3.24 AS runtime
# tzdata: IANA time zones for maintenance windows. No other packages are added.
# libcrypto3 and libssl3 (OpenSSL, which .NET uses for TLS) are brought up to what Alpine 3.24 has at build time: the
# base image is rebuilt on Microsoft's schedule, and on 2026-12-02 it still carried 3.5.9-r0 when CVE-2026-124709
# (HIGH) was fixed in 3.5.9-r2, which stopped the release at its own scan. The same for busybox (CVE-2026-140044,
# fixed in 1.37.0-r32) on 2026-12-03.
RUN apk add --no-cache tzdata \
 && apk upgrade --no-cache libcrypto3 libssl3 busybox busybox-binsh ssl_client \
 && mkdir -p /app/keys /app/agent-packages /app/winget \
 && chown app:app /app/keys /app/winget
# The agent packages of this version with their release signatures, staged into deployment/server/agent-packages/ by
# the release workflow (scripts/stage-agent-packages.sh), or test-signed by scripts/build-test-agent-packages.sh for CI.
# Owned by root, so the server offers them and cannot change them. A build with none staged carries none.
RUN --mount=type=bind,source=deployment/server/agent-packages,target=/staged \
    find /staged -maxdepth 1 -type f -name 'EasyPatchAgent-*' -exec cp {} /app/agent-packages/ \; \
 && find /app/agent-packages -type f -exec chmod 0644 {} +
COPY --from=build /out/api /app/api
COPY --from=build /out/worker /app/worker

ENV ASPNETCORE_HTTP_PORTS=8080 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_EnableDiagnostics=0 \
    EasyPatch__DataProtectionKeysPath=/app/keys \
    EasyPatch__AgentPackagesPath=/app/agent-packages \
    EasyPatch__WingetCachePath=/app/winget
WORKDIR /app/api
USER app
EXPOSE 8080
VOLUME ["/app/keys"]
ENTRYPOINT ["dotnet", "/app/api/EasyPatch.Api.dll"]
