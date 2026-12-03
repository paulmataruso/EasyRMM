using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Net.Sockets;
using EasyPatch.Api.Contracts;
using EasyPatch.Api.Security;
using EasyPatch.Contracts;
using EasyPatch.Contracts.Agent;
using EasyPatch.Core.Entities;
using EasyPatch.Tests.Unit;
using Xunit;

namespace EasyPatch.Tests.Integration;

/// <summary>
/// The engine as a freshly started process (a host upgrade restarts it): agents that check in at once, the moment it accepts
/// connections, must all be answered 200. The in-process test host is warm (its static state is shared by every test), so this
/// starts the real API assembly as a child process.
/// </summary>
public sealed class ColdStartTests(PostgresFixture postgres)
{
    private sealed class ApiProcess : IDisposable
    {
        private readonly Process process;
        private readonly List<string> output = [];

        public ApiProcess(string connectionString, int port, string[] dirs)
        {
            BaseUrl = new Uri($"http://127.0.0.1:{port}/");
            var dll = Path.Combine(AppContext.BaseDirectory, "EasyPatch.Api.dll");
            var start = new ProcessStartInfo("dotnet", $"\"{dll}\"")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                WorkingDirectory = AppContext.BaseDirectory,
            };
            start.Environment["ASPNETCORE_URLS"] = BaseUrl.ToString().TrimEnd('/');
            start.Environment["ASPNETCORE_ENVIRONMENT"] = "Production";
            start.Environment["ConnectionStrings__EasyPatch"] = connectionString;
            start.Environment["EasyPatch__DataProtectionKeysPath"] = dirs[0];
            start.Environment["EasyPatch__AgentPackagesPath"] = dirs[1];
            start.Environment["EasyPatch__WingetCachePath"] = dirs[2];
            start.Environment["EasyPatch__UpdaterStatusPath"] = dirs[2];
            start.Environment["EasyPatch__PublicUrl"] = EasyPatchApiFactory.PublicUrl;
            start.Environment["Logging__Format"] = "text";
            start.Environment["EasyRmm__GatewayKey"] = Convert.ToBase64String(EasyRmmTestSigner.Key);
            start.Environment["RateLimits__EnrollPerMinute"] = "1000";
            start.Environment["RateLimits__AgentPerMinute"] = "10000";
            start.Environment["RateLimits__AdminPerMinute"] = "10000";
            process = Process.Start(start)!;
            process.OutputDataReceived += (_, e) => { lock (output) { output.Add(e.Data ?? ""); } };
            process.ErrorDataReceived += (_, e) => { lock (output) { output.Add(e.Data ?? ""); } };
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
        }

        public Uri BaseUrl { get; }

        public string Output { get { lock (output) { return string.Join('\n', output); } } }

        /// <summary>Waits until the port accepts connections, and no longer.</summary>
        public async Task WaitForPortAsync()
        {
            var until = DateTime.UtcNow.AddSeconds(60);
            while (DateTime.UtcNow < until)
            {
                Assert.False(process.HasExited, "The API exited:\n" + Output);
                try
                {
                    using var tcp = new TcpClient();
                    await tcp.ConnectAsync(BaseUrl.Host, BaseUrl.Port);
                    return;
                }
                catch (SocketException)
                {
                    await Task.Delay(5);
                }
            }

            Assert.Fail("The API did not listen:\n" + Output);
        }

        public void Dispose()
        {
            try
            {
                process.Kill(true);
            }
            catch (InvalidOperationException)
            {
            }

            process.Dispose();
        }
    }

    private static int FreePort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        return ((IPEndPoint)listener.LocalEndpoint).Port;
    }

    [Fact]
    public async Task Agents_that_check_in_the_moment_a_fresh_process_listens_are_all_answered()
    {
        var connectionString = await postgres.CreateDatabaseAsync();
        var dirs = new[] { "keys", "packages", "winget" }.Select(n => Directory.CreateTempSubdirectory("easypatch-cold-" + n).FullName).ToArray();
        var clock = TimeProvider.System;
        var agents = new List<SignedAgent>();
        try
        {
            // First process: enroll agents.
            using (var first = new ApiProcess(connectionString, FreePort(), dirs))
            {
                await first.WaitForPortAsync();
                using var http = new HttpClient(new EasyRmmSigner(clock.GetUtcNow, UserRole.SuperAdmin.ToString(), "*", "user-root", "root")
                    { InnerHandler = new HttpClientHandler() }) { BaseAddress = first.BaseUrl };
                var org = await PostAsync<OrganizationDto>(http, "/api/v1/organizations", new OrganizationRequest("Contoso", null, null, null, null, "UTC"));
                for (var i = 0; i < 16; i++)
                {
                    var tokens = await PostAsync<List<CreatedTokenDto>>(http, "/api/v1/enrollment-tokens",
                        new CreateTokensRequest(org.Id, null, "test", 24, 1, 1));
                    var agent = new SignedAgent(new HttpClient { BaseAddress = first.BaseUrl }, clock);
                    using var response = await agent.EnrollAsync(tokens.Single().PlaintextToken, "PC-COLD-" + i);
                    await AdminClient.EnsureAsync(response, HttpStatusCode.OK);
                    var enrolled = (await response.Content.ReadFromJsonAsync<EnrollResponse>(TestJson.Options))!;
                    agent.CredentialId = enrolled.CredentialId;
                    agent.EndpointId = enrolled.EndpointId!.Value;
                    agents.Add(agent);
                }
            }

            // Second process: the restart. Every agent checks in at once, as soon as the port is open.
            using var second = new ApiProcess(connectionString, FreePort(), dirs);
            await second.WaitForPortAsync();
            var clients = agents.Select(a => new SignedAgent(new HttpClient { BaseAddress = second.BaseUrl }, clock)
                { CredentialId = a.CredentialId, EndpointId = a.EndpointId }).ToList();
            for (var i = 0; i < agents.Count; i++)
            {
                clients[i].Key.ImportPkcs8PrivateKey(agents[i].Key.ExportPkcs8PrivateKey(), out _);
            }

            var results = await Task.WhenAll(clients.Select(async c =>
            {
                using var response = await c.PostAsync(AgentRoutes.CheckIn, new CheckInRequest { AgentVersion = "1.0.0" });
                return (response.StatusCode, Body: await response.Content.ReadAsStringAsync());
            }));
            var failed = results.Where(r => r.StatusCode != HttpStatusCode.OK).ToList();
            Assert.True(failed.Count == 0, $"{failed.Count} of {results.Length} first check-ins failed: {failed.FirstOrDefault()}\n{second.Output}");
        }
        finally
        {
            foreach (var a in agents)
            {
                a.Dispose();
            }

            foreach (var d in dirs)
            {
                try
                {
                    Directory.Delete(d, true);
                }
                catch (IOException)
                {
                }
            }
        }
    }

    private static async Task<T> PostAsync<T>(HttpClient http, string url, object body)
    {
        using var response = await http.PostAsJsonAsync(new Uri(url, UriKind.Relative), body, TestJson.Options);
        await AdminClient.EnsureAsync(response, response.StatusCode == HttpStatusCode.Created ? HttpStatusCode.Created : HttpStatusCode.OK);
        return (await response.Content.ReadFromJsonAsync<T>(TestJson.Options))!;
    }
}
