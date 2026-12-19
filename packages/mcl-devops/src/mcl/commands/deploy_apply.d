module mcl.commands.deploy_apply;

import std.algorithm : map;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.file : deleteme, exists, readText, remove, write;
import std.json : JSONValue, parseJSON;
import std.process : environment;
import std.stdio : stdin;
import std.string : endsWith, startsWith, strip;
import std.typecons : Nullable;

import argparse : AllowedValues, Command, Description, EnvFallback, NamedArgument,
    Placeholder;

import mcl.utils.deploy_manifest : ManifestBuildRequest, buildManifest,
    manifestDeploymentId, manifestDesiredSystemPath, manifestSequence, manifestSystem,
    manifestTarget, verifyManifestSignature;
import mcl.utils.deploy_state : acquireDeployTargetStateLock, currentBootId,
    DeployTargetStateLock, DesiredManifestDecision, DurableManifestSnapshot,
    IncompleteSwitchMarker, incompleteSwitchMarkerPath, incompleteSwitchMatches,
    incompleteSwitchRetryDelaySeconds, loadDurableManifestSnapshot,
    loadIncompleteSwitchMarker, markDeploymentState, recordDesiredManifestBound,
    removeIncompleteSwitchMarker, safeTargetName, writeIncompleteSwitchMarker;
import mcl.utils.deployment_events : ClosureSummary, DeploymentEventContext,
    appendDeploymentEvent, deploymentEventJson, deploymentEventLogPathFromEnv,
    queryClosureSummary, stderrSummary;
import mcl.utils.process : ProcessResult, ProcessRunner, runProcessCapture;

version (unittest)
{
    import core.sync.semaphore : Semaphore;
    import core.thread.osthread : Thread;
    import mcl.utils.deploy_state : uniqueDeployStateTestPath;

    // Assertions before a manual notify/join used to strand the blocked writer,
    // causing the unittest runner itself to hang while tearing down threads.
    private struct ReleaseJoinThreadGuard
    {
        private Semaphore release;
        private Thread thread;
        private bool started;
        private bool joined;

        @disable this(this);

        this(Semaphore release, Thread thread)
        {
            this.release = release;
            this.thread = thread;
        }

        void start()
        {
            thread.start();
            started = true;
        }

        void releaseAndJoin()
        {
            if (started && !joined)
            {
                release.notify();
                thread.join();
                joined = true;
            }
        }

        ~this()
        {
            releaseAndJoin();
        }
    }
}

enum DeploymentActivationMode
{
    nixos,

    @AllowedValues("nix-darwin")
    nixDarwin,
}

// What a failing (non-deferring) pre-switch hook does to the deployment.
enum HookFailurePolicy
{
    // Fail the apply before switch-to-configuration; the agent retries it.
    abort,

    // Record the failure as a deployment event and switch anyway.
    @AllowedValues("continue")
    continue_,
}

string hookFailurePolicyName(HookFailurePolicy policy)
{
    return policy == HookFailurePolicy.abort ? "abort" : "continue";
}

// Lifecycle hook timeouts and failure policy, shared by deploy-apply and the
// deploy-agent wrapper so both spell the options identically.
mixin template LifecycleHookPolicyArgs()
{
    @(NamedArgument(["pre-switch-hook-timeout-seconds"])
        .Placeholder("N")
        .Description("Kill the pre-switch hook after N seconds and treat it as failed; 0 means no timeout"))
    ulong preSwitchHookTimeoutSeconds;

    @(NamedArgument(["pre-switch-hook-failure"])
        .Placeholder("abort|continue")
        .Description("On a pre-switch hook failure or timeout: abort the apply (retryable, the default) "
            ~ "or record the failure and switch anyway. Exit 75 always defers."))
    HookFailurePolicy preSwitchHookFailure = HookFailurePolicy.abort;

    @(NamedArgument(["post-switch-hook-timeout-seconds"])
        .Placeholder("N")
        .Description("Kill the post-switch hook after N seconds and treat it as failed; 0 means no timeout"))
    ulong postSwitchHookTimeoutSeconds;

    @(NamedArgument(["incomplete-switch-backoff-seconds"])
        .Placeholder("N")
        .Description("NixOS: base delay before re-running a switch-to-configuration that failed after "
            ~ "activation selected the generation; doubles per failure, capped at 4h; 0 disables"))
    ulong incompleteSwitchBackoffSeconds = 300;
}

enum deployApplyDeferredExitCode = 75;
enum deployApplyManifestConflictExitCode = 76;
// The desired generation could not be activated live, only from the next boot:
// NixOS refused the switch because a switch inhibitor changed (e.g. the D-Bus
// implementation), and the generation was installed as the boot default
// instead. Not a failure: the deployment converges when the host reboots.
enum deployApplyRebootRequiredExitCode = 77;
// nix-darwin's activation checks refused the desired generation before anything
// was selected, hooked or activated (docs/deployment/pull-agent.md,
// "Activation Checks Before The Switch").
enum deployApplyActivationChecksRefusedExitCode = 78;

@(Command("deploy-apply")
    .Description("Target-side signed deployment apply wrapper"))
struct DeployApplyArgs
{
    @(NamedArgument(["manifest"])
        .Placeholder("manifest.json|-")
        .Description("Signed desired-state manifest; '-' reads stdin"))
    string manifest = "-";

    @(NamedArgument(["target"])
        .Placeholder("name")
        .Description("Expected deployment target name"))
    string target;

    @(NamedArgument(["trusted-manifest-public-key"])
        .Placeholder("KEY")
        .Description("OpenSSH public key trusted to sign manifests")
        .EnvFallback("MCL_DEPLOY_MANIFEST_PUBLIC_KEY"))
    string trustedManifestPublicKey;

    @(NamedArgument(["allowed-signers"])
        .Placeholder("PATH")
        .Description("OpenSSH allowed signers file trusted for manifest verification"))
    string allowedSigners;

    @(NamedArgument(["state-dir"])
        .Placeholder("DIR")
        .Description("Durable target-local deployment state directory"))
    string stateDir = "/var/lib/mcl/deployments";

    @(NamedArgument(["activation-mode"])
        .Placeholder("nixos|nix-darwin")
        .Description("System activation contract; nixos remains the default"))
    DeploymentActivationMode activationMode = DeploymentActivationMode.nixos;

    @(NamedArgument(["system-profile"])
        .Placeholder("PATH")
        .Description("system profile the activated generation is registered in (NixOS and nix-darwin)"))
    string systemProfile = "/nix/var/nix/profiles/system";

    @(NamedArgument(["pre-switch-hook"])
        .Placeholder("PATH")
        .Description("Executable readiness hook called with DESIRED PREVIOUS; exit 75 defers deployment"))
    string preSwitchHook;

    @(NamedArgument(["post-switch-hook"])
        .Placeholder("PATH")
        .Description("Executable cleanup hook called with DESIRED PREVIOUS OUTCOME"))
    string postSwitchHook;

    @(NamedArgument(["already-current-recovery-hook"])
        .Placeholder("PATH")
        .Description("Executable recovery-only probe called with DESIRED CURRENT before exact-current convergence"))
    string alreadyCurrentRecoveryHook;

    mixin LifecycleHookPolicyArgs;

    @(NamedArgument(["event-log"])
        .Placeholder("events.jsonl")
        .Description("Write deployment events as JSONL")
        .EnvFallback("MCL_DEPLOY_EVENT_LOG"))
    string eventLog;

    @(NamedArgument(["dry-run"])
        .Description("Verify and record state, but do not restore, switch, health-check, or rollback"))
    bool dryRun;

    @(NamedArgument(["reject-ssh-original-command"])
        .Description("Reject non-empty SSH_ORIGINAL_COMMAND for forced-command keys"))
    bool rejectSshOriginalCommand;

    @(NamedArgument(["restore-command"])
        .Placeholder("COMMAND")
        .Description("Override closure restore command for deterministic tests")
        .EnvFallback("MCL_DEPLOY_RESTORE_COMMAND"))
    string restoreCommand;

    @(NamedArgument(["netrc-file"])
        .Placeholder("PATH")
        .Description("netrc file passed to the closure restore as `--option netrc-file`, when it exists. "
            ~ "For hosts whose Nix configuration does not apply the substituter credentials to the daemon "
            ~ "(Determinate Nix); the file stays root-only and is never read by this process.")
        .EnvFallback("MCL_DEPLOY_NETRC_FILE"))
    string netrcFile;

    @(NamedArgument(["switch-command"])
        .Placeholder("COMMAND")
        .Description("Override switch command for deterministic tests")
        .EnvFallback("MCL_DEPLOY_SWITCH_COMMAND"))
    string switchCommand;

    @(NamedArgument(["rollback-command"])
        .Placeholder("COMMAND")
        .Description("Override rollback command for deterministic tests")
        .EnvFallback("MCL_DEPLOY_ROLLBACK_COMMAND"))
    string rollbackCommand;

    @(NamedArgument(["generation-command"])
        .Placeholder("COMMAND")
        .Description("Override command that prints the current generation path")
        .EnvFallback("MCL_DEPLOY_GENERATION_COMMAND"))
    string generationCommand;

    @(NamedArgument(["no-detach-switch"])
        .Description("Run switch-to-configuration in-process instead of a detached systemd-run scope. "
            ~ "Detaching is the default and prevents the agent unit from deadlocking when the switch "
            ~ "restarts mcl-deploy-agent.service; disable only in environments without systemd."))
    bool noDetachSwitch;

    @(NamedArgument(["transport"])
        .Placeholder("NAME")
        .Description("Deployment transport recorded in target-side events"))
    string transport = "ssh";

    @(NamedArgument(["controller"])
        .Placeholder("NAME")
        .Description("Deployment controller recorded in target-side events"))
    string controller = "mcl-reconciler";
}

struct DeployApplyDependencies
{
    ProcessRunner runProcess;
    ProcessRunner queryProcess;
    DeployTargetStateLock stateLock;
    DurableManifestSnapshot durableLatest;
    bool durableLatestBound;
    bool retryIdempotentManifest;
    bool requireAlreadyCurrent;
    void delegate() beforeStateLock;
    void delegate() afterDurableValidation;
    void delegate() onAlreadyCurrent;
    // Called when the selected generation's last switch never completed: the
    // apply re-runs the switch (or, at an exhausted budget, refuses loudly).
    void delegate() onIncompleteSwitch;
    // Called when an incomplete-switch retry is deferred by its backoff.
    void delegate() onIncompleteSwitchBackoff;
    // Opt-in for callers that own a retry loop (deploy-agent): a transient
    // closure-restore failure defers the apply (exit 75) behind a backoff kept
    // in the state directory, and a run inside that backoff does not touch the
    // cache. Without it a transient failure fails the apply with exit 1.
    bool backOffRetryableRestore;
    // Called when a transient closure-restore failure is deferred by its
    // backoff. The failure is retryable and must not consume an apply attempt.
    void delegate() onRetryableRestoreBackoff;
    // Called with the refusal's reason (`needs-full-disk-access:<users>` or
    // `checks-failed`) when the nix-darwin activation checks refuse.
    void delegate(string reason) onActivationChecksRefused;
    // Test seams; null uses the wall clock and the kernel boot id.
    long delegate() now;
    string delegate() bootId;
}

export int deploy_apply(DeployApplyArgs args)
{
    return deployApplyImpl(args, DeployApplyDependencies(
        runProcess: (string[] command) => runProcessCapture(command, true),
        queryProcess: (string[] command) => runProcessCapture(command),
    ));
}

string readManifestText(string path)
{
    if (path == "-")
    {
        // The signed JSON value is also the protocol identity for an accepted
        // sequence.  Read stdin as an uninterpreted byte stream: line ranges
        // discard terminators and would make distinct wire payloads compare
        // equal after validation.
        ubyte[] bytes;
        foreach (chunk; stdin.byChunk(64 * 1024))
            bytes ~= chunk;
        return cast(string) bytes;
    }
    return path.readText;
}

string[] manifestSubstituters(JSONValue manifest)
{
    string[] result;
    foreach (substituter; manifest["cacheRequirements"]["substituters"].array)
        result ~= substituter["url"].str;
    return result;
}

string[] manifestTrustedPublicKeys(JSONValue manifest)
{
    string[] result;
    foreach (substituter; manifest["cacheRequirements"]["substituters"].array)
        if (substituter["trustedPublicKey"].str != "")
            result ~= substituter["trustedPublicKey"].str;
    return result;
}

// Remove the restore GC root, which is a symlink into the store. It may already be
// gone, or point at a path that no longer exists, so test the link itself rather
// than following it.
void removeGcRoot(string gcRoot)
{
    import std.file : FileException, isSymlink;

    try
    {
        if (gcRoot.isSymlink)
            remove(gcRoot);
    }
    catch (FileException) {}
}

// The indirect GC root that keeps the desired closure live from its restore
// until activation has registered it in the system profile. One fixed name per
// target, so an agent killed mid-transaction leaves at most one stale root, and
// the next restore replaces it.
string restoreGcRootPath(string stateDir, string target)
{
    import std.path : buildPath;

    return stateDir.buildPath("gcroots", safeTargetName(target));
}

// Restore the desired closure and root it, safely against a concurrent GC.
//
// A bare `nix copy --from <cache> <path>` is not GC-safe. It asks the local store
// which closure paths are already valid, skips those, and copies the rest. The
// skipped paths are not rooted by anything: a GC that runs before the copy
// registers their referrers deletes them, and the copy then fails with
// "path '...' is not valid". A host below its `min-free` runs that GC inside the
// copy itself, since every addToStore calls auto-GC first (m3, 2026-10-30:
// "libxslt-1.1.45 ... is not valid"). Even a successful copy leaves the closure
// unrooted until activation writes the system profile.
//
// `nix-store --realise` substitutes through the store's substitution goals,
// which register every path -- present or fetched -- as a temporary root before
// they check whether it is valid. That registration goes through the GC's own
// socket protocol, so it holds against a collector that is already running.
// `--add-root` then leaves a permanent indirect root that keeps the closure live
// through activation; deployApplyImpl removes it once the transaction ends.
//
// Holding the global GC lock instead would deadlock: we would hold it shared,
// and the auto-GC that the copy itself starts waits for it exclusively.
//
// `min-free = 0` keeps the restore from starting an auto-GC of its own. Other
// processes still collect, and the temporary roots hold against them. Nix runs
// the worker's auto-GC on a background thread and crashes (SIGSEGV in
// findRuntimeRoots, Nix 2.31.5 and 2.34.8) when the process exits while that
// collection is still running -- which turned a restore that had succeeded and
// rooted its closure into a failure.
//
// With no substituter in the manifest the path must already be present, as
// before: `substituters` is overridden to empty, so a missing path fails rather
// than falling back to the host's configured caches.
//
// `netrcFile` is the credential file the substituter needs. Determinate Nix
// reapplies its own `netrc-file` after the include of `nix.custom.conf`, so the
// path infra configures there never reaches the daemon; the restore passes it
// explicitly instead. It is passed only when the file exists: a configured but
// absent file must not change the command line of a host that never had one.
string[] restoreClosureCommand(JSONValue manifest, string desired, string gcRoot, string netrcFile = "")
{
    auto substituters = manifestSubstituters(manifest);
    auto command = [
        "nix-store", "--realise", desired, "--add-root", gcRoot,
        "--option", "substituters", substituters.length ? substituters[0] : "",
        "--option", "min-free", "0",
    ];
    // A signed latest manifest is fresher authority than Nix's per-user
    // negative narinfo cache. Without this override, one transient 404 can
    // poison every bounded deployment retry for the default one-hour TTL.
    if (substituters.length)
        command ~= ["--option", "narinfo-cache-negative-ttl", "0"];
    auto keys = manifestTrustedPublicKeys(manifest);
    if (keys.length)
        command ~= ["--option", "trusted-public-keys", keys.join(" ")];
    if (netrcFile != "" && netrcFile.exists)
        command ~= ["--option", "netrc-file", netrcFile];
    return command;
}

@("test_restore_closure_command_realises_under_a_gc_root")
unittest
{
    import mcl.utils.deploy_manifest : ManifestSubstituter;

    auto desired = "/nix/store/22222222222222222222222222222222-nixos-system-host";
    auto request = ManifestBuildRequest(
        deploymentId: "restore-command",
        target: "host",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
        substituters: [ManifestSubstituter(
            url: "https://cache.example/deployments",
            trustedPublicKey: "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        )],
    );
    assert(restoreClosureCommand(buildManifest(request), desired, "/state/gcroots/host") == [
        "nix-store", "--realise", desired, "--add-root", "/state/gcroots/host",
        "--option", "substituters", "https://cache.example/deployments",
        "--option", "min-free", "0",
        "--option", "narinfo-cache-negative-ttl", "0",
        "--option", "trusted-public-keys",
        "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
    ]);

    // No substituter: the closure must already be present, and is still rooted.
    request.substituters = [];
    assert(restoreClosureCommand(buildManifest(request), desired, "/state/gcroots/host") == [
        "nix-store", "--realise", desired, "--add-root", "/state/gcroots/host",
        "--option", "substituters", "",
        "--option", "min-free", "0",
    ]);
    assert(restoreGcRootPath("/var/lib/mcl/deployments", "m3")
        == "/var/lib/mcl/deployments/gcroots/m3");
}

@("test_restore_closure_command_passes_netrc_only_when_present")
unittest
{
    import mcl.utils.deploy_manifest : ManifestSubstituter;

    auto desired = "/nix/store/22222222222222222222222222222222-darwin-system";
    auto manifest = buildManifest(ManifestBuildRequest(
        deploymentId: "restore-netrc",
        target: "m1",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
        substituters: [ManifestSubstituter(
            url: "https://cache.example/deployments",
            trustedPublicKey: "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        )],
    ));
    auto without = restoreClosureCommand(manifest, desired, "/state/gcroots/m1");
    auto netrc = uniqueDeployStateTestPath("restore-netrc") ~ ".netrc";
    scope(exit) if (netrc.exists) netrc.remove;

    // Configured but absent: the command line is exactly what it was.
    assert(restoreClosureCommand(manifest, desired, "/state/gcroots/m1", netrc) == without);
    // Not configured: likewise.
    assert(restoreClosureCommand(manifest, desired, "/state/gcroots/m1", "") == without);

    netrc.write("");
    assert(restoreClosureCommand(manifest, desired, "/state/gcroots/m1", netrc)
        == without ~ ["--option", "netrc-file", netrc]);
}

bool automaticRollbackRequested(JSONValue manifest)
{
    auto policy = manifest["rollbackPolicy"];
    return policy["mode"].str == "automatic"
        && policy["onHealthCheckFailure"].str == "rollback"
        && policy["maxAttempts"].integer > 0;
}

ProcessResult shell(ProcessRunner runner, string command)
{
    return runner(["/bin/sh", "-c", command]);
}

// Run an activation command (switch-to-configuration) detached from the caller's
// systemd unit.
//
// The pull agent and the reconciler both run switch-to-configuration from inside
// their own oneshot unit's cgroup. The activated closure legitimately contains a
// new version of that very unit, so switch-to-configuration issues
// `systemctl start/restart mcl-deploy-agent.service` (the timer-wanted oneshot).
// systemd cannot complete that start while the current invocation is still alive,
// so switch-to-configuration blocks forever waiting on a job that can never finish,
// wedging the deploy until the service start-timeout kills it.
//
// systemd-run moves the switch into its own transient scope with a distinct cgroup,
// so systemd is free to (re)start mcl-deploy-agent.service concurrently. --wait
// propagates the switch exit code back to the agent, --pipe forwards stdout/stderr
// so events keep their diagnostics, and --collect garbage-collects the transient
// unit even if it fails.
//
// `onSuccess`, when given, is a shell command the transient unit runs after the
// switch exits 0. It lets the switch confirm its own completion even when the
// switch itself restarts (and so kills) the launching agent before the agent
// can record the outcome. The switch's own exit status is preserved.
ProcessResult detachedSwitch(ProcessRunner runner, string command, bool detach,
    string onSuccess = "")
{
    if (!detach)
        return shell(runner, command);

    if (onSuccess != "")
        command = "(" ~ command ~ ") && { " ~ onSuccess ~ " || :; }";

    import std.uuid : randomUUID;

    auto unitName = "mcl-deploy-activate-" ~ randomUUID.toString;

    // The transient scope does not inherit the agent unit's environment, so
    // forward PATH explicitly; switch-to-configuration's activation scripts call
    // unqualified tools (mkdir, systemctl, ...) that must resolve on PATH.
    auto path = environment.get("PATH", "");

    string[] cmd = [
        "systemd-run",
        "--collect",
        "--pipe",
        "--wait",
        "--quiet",
        "--service-type=exec",
        "--unit=" ~ unitName,
    ];
    if (path != "")
        cmd ~= "--setenv=PATH=" ~ path;
    cmd ~= ["/bin/sh", "-c", command];
    return runner(cmd);
}

ProcessResult currentGeneration(
    DeployApplyArgs args,
    ProcessRunner runner,
)
{
    if (args.generationCommand != "")
        return shell(runner, args.generationCommand);

    final switch (args.activationMode)
    {
        case DeploymentActivationMode.nixos:
            return shell(runner, "readlink -f /run/current-system");
        case DeploymentActivationMode.nixDarwin:
            return runner(["nix-store", "--realise", args.systemProfile]);
    }
}

// Grace period between the timeout's SIGTERM and its SIGKILL.
enum lifecycleHookKillAfterSeconds = 30;

ProcessResult runLifecycleHook(
    ProcessRunner runner,
    string hook,
    string desired,
    string previous,
    string outcome = "",
    ulong timeoutSeconds = 0,
)
{
    if (hook == "")
        return ProcessResult(0, "", "");

    auto command = [hook, desired, previous];
    if (outcome != "")
        command ~= outcome;
    // coreutils timeout signals the hook's whole process group, so a hook's
    // children (an sqlite copy, an rsync) die with it rather than outliving
    // the deployment that started them.
    if (timeoutSeconds > 0)
        command = [
            "timeout",
            "--kill-after=" ~ lifecycleHookKillAfterSeconds.to!string,
            timeoutSeconds.to!string,
        ] ~ command;
    return runner(command);
}

// coreutils timeout exits 124 when it sent the TERM, 137 when it had to KILL.
bool lifecycleHookTimedOut(ProcessResult result, ulong timeoutSeconds)
{
    return timeoutSeconds > 0 && (result.exitCode == 124 || result.exitCode == 137);
}

// The production NixOS activation: register the generation in the system
// profile, then switch to it -- what `nixos-rebuild switch` does around
// switch-to-configuration. switch-to-configuration builds the boot entries from
// the system-profile generations, so a bare `<path>/bin/switch-to-configuration
// switch` activates at runtime only and the host boots the previous generation
// after its next reboot. A test that overrides --switch-command or
// --rollback-command bypasses the profile write together with the switch.
string nixosSwitchCommand(string profile, string generation)
{
    import std.process : escapeShellFileName;

    return "nix-env --profile " ~ escapeShellFileName(profile)
        ~ " --set " ~ escapeShellFileName(generation)
        ~ " && " ~ escapeShellFileName(generation ~ "/bin/switch-to-configuration")
        ~ " switch";
}

// The fallback when a live switch is refused only because it needs a reboot:
// register the generation and make it the boot default, without activating it.
// `switch-to-configuration boot` rebuilds the boot entries from the profile, so
// the profile write must come first, exactly as for `switch`.
string nixosBootCommand(string profile, string generation)
{
    import std.process : escapeShellFileName;

    return "nix-env --profile " ~ escapeShellFileName(profile)
        ~ " --set " ~ escapeShellFileName(generation)
        ~ " && " ~ escapeShellFileName(generation ~ "/bin/switch-to-configuration")
        ~ " boot";
}

// True when switch-to-configuration refused the live switch and the ONLY failed
// pre-switch check was `switchInhibitors`.
//
// NixOS (switch-to-configuration-ng, NixOS >= 25.05) runs pre-switch checks
// before activating and prints "Pre-switch check '<name>' failed" for each one
// that fails (nixos/modules/system/activation/pre-switch-check.nix). The
// `switchInhibitors` check fails when /run/current-system/switch-inhibitors and
// the new generation's differ -- a change NixOS will only apply across a
// reboot, such as `services.dbus.implementation` dbus -> broker -- and it
// explicitly passes for the `boot` action
// (nixos/modules/system/activation/switchable-system.nix). Any other failed
// check is a real failure and must stay one.
bool refusedOnlyBySwitchInhibitors(string stderr)
{
    import std.algorithm : canFind, filter, startsWith;
    import std.array : array;
    import std.range.primitives : empty;
    import std.string : lineSplitter, strip;

    auto failed = stderr.lineSplitter
        .map!(line => line.strip)
        .filter!(line => line.startsWith("Pre-switch check '") && line.canFind("' failed"))
        .array;
    return failed.length > 0
        && failed.filter!(line => line != "Pre-switch check 'switchInhibitors' failed").empty;
}

@("deployApply.refusedOnlyBySwitchInhibitors recognises a reboot-only refusal")
unittest
{
    // The exact stderr nixos-ci-bare-003 produced on 2026-10-15 (dbus -> broker).
    auto refused = "Checking switch inhibitors...\n"
        ~ "Switching into this system is not recommended.\n"
        ~ "If you really want to switch into this configuration directly, then\n"
        ~ "you can set NIXOS_NO_CHECK=1 to ignore pre-switch checks.\n"
        ~ "WARNING: doing so might cause the switch to fail or your system to become unstable.\n"
        ~ "Pre-switch check 'switchInhibitors' failed\n"
        ~ "Pre-switch checks failed\n";
    assert(refusedOnlyBySwitchInhibitors(refused));
    // Another failed check alongside it is a real failure.
    assert(!refusedOnlyBySwitchInhibitors(refused
        ~ "Pre-switch check 'diskSpace' failed\n"));
    assert(!refusedOnlyBySwitchInhibitors("Pre-switch check 'diskSpace' failed\nPre-switch checks failed\n"));
    // A switch that failed for any other reason (activation error, timeout).
    assert(!refusedOnlyBySwitchInhibitors("error: Failed to start some units\n"));
    assert(!refusedOnlyBySwitchInhibitors(""));
    assert(nixosBootCommand("/nix/var/nix/profiles/system", "/nix/store/abc-nixos-system-host")
        == "nix-env --profile /nix/var/nix/profiles/system --set /nix/store/abc-nixos-system-host"
        ~ " && /nix/store/abc-nixos-system-host/bin/switch-to-configuration boot");
}

@("deployApply.nixosSwitchCommand registers the generation before switching")
unittest
{
    import std.algorithm : canFind;

    auto command = nixosSwitchCommand("/nix/var/nix/profiles/system", "/nix/store/abc-nixos-system-host");
    assert(command == "nix-env --profile /nix/var/nix/profiles/system --set /nix/store/abc-nixos-system-host"
        ~ " && /nix/store/abc-nixos-system-host/bin/switch-to-configuration switch", command);
    // A path that needs quoting is quoted rather than split by the shell.
    assert(nixosSwitchCommand("/tmp/a b", "/nix/store/x").canFind("'/tmp/a b'"));
}

ProcessResult setDarwinSystemProfile(
    ProcessRunner runner,
    string profile,
    string generation,
)
{
    return runner(["nix-env", "--profile", profile, "--set", generation]);
}

ProcessResult activateDarwinGeneration(ProcessRunner runner, string generation)
{
    return runner([generation ~ "/activate"]);
}

/// The check-only activation of a nix-darwin generation: what
/// `darwin-rebuild check` runs (nix-darwin pkgs/nix-tools/darwin-rebuild.sh).
/// With `checkActivation=1` the generation's `activate` runs `preActivation`
/// and `system.checks`, then exits 0 (modules/system/checks.nix) before any
/// other activation script, so it selects and changes nothing.
string[] darwinActivationChecksCommand(string generation)
{
    return ["env", "checkActivation=1", generation ~ "/activate"];
}

/// The reason a refusal of the activation checks is reported under.
///
/// nix-darwin's users module refuses to create or delete an account unless
/// the activation can write directory-service user records, a write TCC
/// guards (Full Disk Access) even for root; outside an `Aqua` session it
/// aborts with "users cannot be <create|delete> over SSH without Full Disk
/// Access" and one "The user <name> could not be <create|delete>" line per
/// account (nix-darwin modules/users/default.nix, `ensurePerms`). A launchd
/// daemon is never an Aqua session, so the agent can only report that refusal:
/// `needs-full-disk-access:<accounts, sorted, comma-separated>`. Any other
/// failure is `checks-failed`.
string darwinActivationChecksRefusal(string stderr)
{
    import std.algorithm : canFind, map, sort, uniq;
    import std.array : array, join;
    import std.regex : matchAll, regex;

    if (!stderr.canFind("without Full Disk Access"))
        return "checks-failed";
    return "needs-full-disk-access:" ~ stderr
        .matchAll(regex(`The user (\S+) could not be (?:create|delete)`))
        .map!(m => m[1].idup)
        .array
        .sort
        .uniq
        .join(",");
}

void validateDurableManifest(
    JSONValue manifest,
    string target,
    string trustedManifestPublicKey,
    string allowedSigners,
)
{
    enforce(manifestTarget(manifest) == target,
        "Durable latest-target state belongs to a different target.");
    manifestDeploymentId(manifest);
    manifestSequence(manifest);
    enforce(manifest.verifyManifestSignature(
            trustedManifestPublicKey, allowedSigners),
        "Durable latest-target state failed signature verification.");
}

// A failed closure restore is retryable only when the command's own output or
// exit says the cache failure was transient: HTTP 5xx, a timeout, or a
// connection reset. HTTP 4xx and anything unrecognised stay non-retryable:
// those need a human. A 4xx anywhere in the output wins, so a credential or
// missing-path failure is not retried because another line mentions a gateway
// error. Exit status 124 is GNU timeout's "timed out" code. When the caller
// opts in (deploy-agent, through backOffRetryableRestore), a retryable result
// defers the apply behind a jittered backoff instead of failing it, so it does
// not spend an attempt. A direct deploy-apply still fails with exit 1.
private bool closureRestoreFailureRetryable(ProcessResult result)
{
    import std.algorithm : canFind, filter, splitter, startsWith;
    import std.array : join;
    import std.ascii : isWhite;
    import std.regex : matchFirst, regex;
    import std.string : toLower;

    if (result.succeeded)
        return false;

    // Store paths, URLs and nix's quoted names say what was being fetched, not
    // why it failed: a closure holding async-timeout, or a URL with 500 in it,
    // must not make an unrelated failure look transient. Drop those words.
    auto text = (result.stdout ~ "\n" ~ result.stderr)
        .toLower
        .splitter!isWhite
        .filter!(word => word.length && !word.canFind('/') && !word.startsWith('\''))
        .join(" ");

    // '-' and '_' count as part of a word, so "connect-timeout" or
    // "async-timeout-4.0.3" is a name, not a timeout report.
    enum before = `(?:^|[^a-z0-9_-])`;
    enum after = `(?:$|[^a-z0-9_-])`;
    enum reasons = `(?:bad request|unauthorized|forbidden|not found|request time-?out`
        ~ `|too many requests|internal server error|bad gateway|service unavailable`
        ~ `|gateway time-?out)`;
    bool reports(string pattern)
    {
        return !text.matchFirst(regex(before ~ pattern ~ after)).empty;
    }
    bool reportsHttpClass(char hundreds)
    {
        return reports(`(?:http(?: error)? ` ~ hundreds ~ `\d\d|` ~ hundreds ~ `\d\d ` ~ reasons ~ `)`);
    }

    if (reportsHttpClass('4'))
        return false;
    return reportsHttpClass('5')
        || result.exitCode == 124
        || reports(`(?:timeout|time-out|timed out|connection reset)`);
}

// How long a transient closure-restore failure waits before the cache is
// tried again. Retries in #827 came 11 seconds apart and burned the deploy
// budget, so the first wait is two minutes, and it doubles with each
// consecutive transient failure up to one hour. A cache that stays broken is
// then polled at most about once an hour, not forever every few minutes,
// while each failed restore still emits a `cache_restore_failed` event for
// alerting. On top of the nominal delay comes up to the same again in jitter,
// derived from the host and the moment of the failure, so a fleet that misses
// the cache together does not come back together. The jitter is a pure
// function of its inputs: tests drive it through the injected clock.
enum long closureRestoreBackoffBaseSeconds = 2 * 60;
enum long closureRestoreBackoffCapSeconds = 60 * 60;

struct ClosureRestoreBackoff
{
    long retryAt;
    long backoffSeconds;
    // Consecutive transient restore failures, reset by a successful restore or
    // a non-retryable failure.
    long failures;
}

long closureRestoreBackoffNominalSeconds(long failures)
{
    long delay = closureRestoreBackoffBaseSeconds;
    foreach (_; 1 .. failures)
    {
        if (delay >= closureRestoreBackoffCapSeconds)
            break;
        delay *= 2;
    }
    return delay < closureRestoreBackoffCapSeconds ? delay : closureRestoreBackoffCapSeconds;
}

long closureRestoreBackoffSeconds(string target, long now, long failures)
{
    import std.conv : to;

    auto nominal = closureRestoreBackoffNominalSeconds(failures);
    uint hash = 2166136261;
    foreach (c; target ~ ":" ~ now.to!string ~ ":" ~ failures.to!string)
        hash = (hash ^ c) * 16777619;
    return nominal + hash % nominal;
}

// The stored deadline holds only while it is no further away than the delay
// that produced it. A clock that stepped backwards (a host booting without a
// working RTC) must not keep the host off the cache until the old deadline.
private bool closureRestoreBackoffPending(ClosureRestoreBackoff backoff, long now)
{
    return now < backoff.retryAt && backoff.retryAt - now <= backoff.backoffSeconds;
}

private string closureRestoreBackoffPath(string stateDir, string target)
{
    import std.path : buildPath;

    return stateDir.buildPath("cache-restore-backoff", safeTargetName(target) ~ ".json");
}

Nullable!ClosureRestoreBackoff loadClosureRestoreBackoff(string stateDir, string target)
{
    import std.file : exists, readText;
    import std.json : parseJSON;

    auto path = closureRestoreBackoffPath(stateDir, target);
    if (!path.exists)
        return Nullable!ClosureRestoreBackoff.init;
    try
    {
        auto json = path.readText.parseJSON;
        return Nullable!ClosureRestoreBackoff(ClosureRestoreBackoff(
            retryAt: json["retryAt"].integer,
            backoffSeconds: json["backoffSeconds"].integer,
            failures: "failures" in json.object ? json["failures"].integer : 0,
        ));
    }
    catch (Exception)
    {
        // An unreadable marker must not pin the host off the cache forever.
        return Nullable!ClosureRestoreBackoff.init;
    }
}

private void writeClosureRestoreBackoff(
    string stateDir,
    string target,
    ClosureRestoreBackoff backoff,
)
{
    import std.file : exists, mkdirRecurse, remove, rename, setAttributes, write;
    import std.json : JSONOptions, JSONValue;
    import std.path : dirName;
    import std.uuid : randomUUID;

    auto path = closureRestoreBackoffPath(stateDir, target);
    mkdirRecurse(path.dirName);
    auto temporary = path ~ ".tmp-" ~ randomUUID.toString;
    scope(failure)
        if (temporary.exists)
            temporary.remove;
    temporary.write(JSONValue([
        "target": JSONValue(target),
        "retryAt": JSONValue(backoff.retryAt),
        "backoffSeconds": JSONValue(backoff.backoffSeconds),
        "failures": JSONValue(backoff.failures),
    ]).toString(JSONOptions.doNotEscapeSlashes));
    version (Posix)
        temporary.setAttributes(416);
    temporary.rename(path);
}

private void removeClosureRestoreBackoff(string stateDir, string target)
{
    import std.file : exists, remove;

    auto path = closureRestoreBackoffPath(stateDir, target);
    if (path.exists)
        path.remove;
}

// THE ACTIVATION-CHECKS BACK-OFF (pull-agent.md, "Activation Checks Before The
// Switch"). deploy-agent records the generation nix-darwin's activation checks
// refused; while the desired generation is that one, later polls report the
// refusal without restoring, hooking or re-checking. It ends when the desired
// generation changes, or when an operator removes the file after fixing the
// cause. A manual deploy-apply never reads it.
struct ActivationChecksRefusal
{
    string generation;
    string reason;
    long refusedAt;
}

string activationChecksRefusalPath(string stateDir, string target)
{
    import std.path : buildPath;

    return stateDir.buildPath(safeTargetName(target) ~ ".activation-checks-refused.json");
}

Nullable!ActivationChecksRefusal loadActivationChecksRefusal(string stateDir, string target)
{
    import std.file : exists, readText;
    import std.json : parseJSON;

    auto path = activationChecksRefusalPath(stateDir, target);
    if (!path.exists)
        return Nullable!ActivationChecksRefusal.init;
    try
    {
        auto json = path.readText.parseJSON;
        return Nullable!ActivationChecksRefusal(ActivationChecksRefusal(
            generation: json["generation"].str,
            reason: json["reason"].str,
            refusedAt: json["refusedAt"].integer,
        ));
    }
    catch (Exception)
    {
        // An unreadable record must not hold the host off forever: the next
        // poll re-runs the checks and records a fresh one if they still refuse.
        return Nullable!ActivationChecksRefusal.init;
    }
}

void writeActivationChecksRefusal(string stateDir, string target, ActivationChecksRefusal refusal)
{
    import std.file : exists, mkdirRecurse, remove, rename, setAttributes, write;
    import std.json : JSONOptions, JSONValue;
    import std.path : dirName;
    import std.uuid : randomUUID;

    auto path = activationChecksRefusalPath(stateDir, target);
    mkdirRecurse(path.dirName);
    auto temporary = path ~ ".tmp-" ~ randomUUID.toString;
    scope(failure)
        if (temporary.exists)
            temporary.remove;
    temporary.write(JSONValue([
        "target": JSONValue(target),
        "generation": JSONValue(refusal.generation),
        "reason": JSONValue(refusal.reason),
        "refusedAt": JSONValue(refusal.refusedAt),
    ]).toString(JSONOptions.doNotEscapeSlashes));
    version (Posix)
        temporary.setAttributes(416);
    temporary.rename(path);
}

void removeActivationChecksRefusal(string stateDir, string target)
{
    import std.file : exists, remove;

    auto path = activationChecksRefusalPath(stateDir, target);
    if (path.exists)
        path.remove;
}

@("test_closure_restore_backoff_doubles_from_minutes_caps_at_an_hour_and_jitters")
unittest
{
    import std.algorithm : sort, uniq;
    import std.array : array;
    import std.conv : to;

    assert(closureRestoreBackoffNominalSeconds(1) == 120);
    assert(closureRestoreBackoffNominalSeconds(2) == 240);
    assert(closureRestoreBackoffNominalSeconds(3) == 480);
    assert(closureRestoreBackoffNominalSeconds(6) == 3600);
    assert(closureRestoreBackoffNominalSeconds(1000) == 3600);

    enum now = 1_700_000_000;
    foreach (failures; [1L, 2, 3, 5, 6, 40])
    {
        auto nominal = closureRestoreBackoffNominalSeconds(failures);
        long[] delays;
        foreach (i; 0 .. 32)
        {
            auto host = "host-" ~ i.to!string;
            auto delay = closureRestoreBackoffSeconds(host, now, failures);
            assert(delay >= nominal && delay < 2 * nominal, host);
            // Deterministic for the same host, moment and failure count.
            assert(delay == closureRestoreBackoffSeconds(host, now, failures));
            delays ~= delay;
        }
        // Hosts that failed in the same second do not come back together.
        assert(delays.sort.uniq.array.length >= 24, failures.to!string);
    }

    // A deadline further away than its own delay is a clock that went
    // backwards, and does not hold the host off the cache.
    auto backoff = ClosureRestoreBackoff(retryAt: now + 300, backoffSeconds: 300, failures: 2);
    assert(closureRestoreBackoffPending(backoff, now));
    assert(closureRestoreBackoffPending(backoff, now + 299));
    assert(!closureRestoreBackoffPending(backoff, now + 300));
    assert(!closureRestoreBackoffPending(backoff, now - 1));
}

int deployApplyImpl(DeployApplyArgs args, DeployApplyDependencies deps)
{
    import std.json : JSONOptions;

    enforce(args.target != "", "--target is required.");
    enforce(args.trustedManifestPublicKey != "" || args.allowedSigners != "",
        "--trusted-manifest-public-key or --allowed-signers is required.");
    if (args.activationMode == DeploymentActivationMode.nixDarwin)
    {
        enforce(args.systemProfile != "", "--system-profile must not be empty for nix-darwin activation.");
        // Dry-run exits before restore, generation lookup, switch, health
        // checks, and rollback.  Accepting deliberately fatal test overrides
        // in that mode lets the public wrapper prove those paths are inert.
        if (!args.dryRun)
        {
            enforce(args.switchCommand == "",
                "--switch-command is incompatible with explicit nix-darwin activation.");
            enforce(args.rollbackCommand == "",
                "--rollback-command is incompatible with explicit nix-darwin activation.");
        }
    }

    if (args.rejectSshOriginalCommand)
        enforce(environment.get("SSH_ORIGINAL_COMMAND", "") == "",
            "Forced-command deployment key does not accept arbitrary SSH commands.");

    ProcessResult defaultRunner(string[] command) { return runProcessCapture(command); }
    auto runner = deps.runProcess is null ? &defaultRunner : deps.runProcess;
    auto queryRunner = deps.queryProcess is null ? runner : deps.queryProcess;
    auto manifestBytes = readManifestText(args.manifest);
    auto manifest = manifestBytes.parseJSON;
    enforce(manifestTarget(manifest) == args.target,
        "Manifest target '" ~ manifestTarget(manifest) ~ "' does not match expected target '" ~ args.target ~ "'.");
    enforce(manifest.verifyManifestSignature(args.trustedManifestPublicKey, args.allowedSigners),
        "Manifest signature verification failed.");

    auto stateLock = deps.stateLock;
    auto ownsStateLock = false;
    scope(exit)
        if (ownsStateLock)
            stateLock.release();
    auto durableLatest = deps.durableLatest;
    if (!deps.durableLatestBound)
    {
        if (deps.beforeStateLock !is null)
            deps.beforeStateLock();
        stateLock = acquireDeployTargetStateLock(args.stateDir, args.target);
        ownsStateLock = true;
        durableLatest = loadDurableManifestSnapshot(
            args.stateDir,
            args.target,
            (JSONValue current) => validateDurableManifest(
                current,
                args.target,
                args.trustedManifestPublicKey,
                args.allowedSigners,
            ),
        );
        if (deps.afterDurableValidation !is null)
            deps.afterDurableValidation();
    }
    else
    {
        enforce(stateLock !is null,
            "A bound durable deployment snapshot requires its held target state lock.");
    }

    auto desiredDecision = recordDesiredManifestBound(
        args.stateDir, manifest, manifestBytes, durableLatest);
    if (desiredDecision == DesiredManifestDecision.superseded)
        return 0;
    if (desiredDecision == DesiredManifestDecision.conflict)
        return deployApplyManifestConflictExitCode;
    if (desiredDecision == DesiredManifestDecision.idempotent
        && !deps.retryIdempotentManifest)
        return 0;

    auto eventLogPath = args.eventLog != "" ? args.eventLog : deploymentEventLogPathFromEnv();
    auto context = DeploymentEventContext(
        eventLogPath: eventLogPath,
        deploymentId: manifestDeploymentId(manifest),
        correlationId: "",
        cache: "",
        substituters: manifestSubstituters(manifest),
        system: manifestSystem(manifest),
        kind: manifestSystem(manifest).endsWith("-darwin") ? "darwin" : "server",
        transport: args.transport,
        controller: args.controller,
    );
    auto closure = queryClosureSummary(manifestDesiredSystemPath(manifest), queryRunner);

    void emit(
        string phase,
        string commandName,
        string[] argv,
        string status,
        int exitCode,
        string errorMessage = "",
        string errorCode = "command_failed",
        string errorDetails = "",
        JSONValue[string] metadata = null,
        bool errorRetryable = false,
    )
    {
        appendDeploymentEvent(eventLogPath, deploymentEventJson(
            context,
            phase,
            manifestTarget(manifest),
            manifestDesiredSystemPath(manifest),
            commandName,
            argv,
            status,
            exitCode,
            closure,
            errorMessage,
            errorCode,
            errorDetails,
            metadata,
            errorRetryable,
        ));
    }

    emit("activate-requested", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"], "succeeded", 0,
        "", "command_failed", "", [
            "sequence": JSONValue(cast(long) manifestSequence(manifest)),
            "dryRun": JSONValue(args.dryRun),
        ]);

    if (args.dryRun)
    {
        markDeploymentState(args.stateDir, manifest, "succeeded", "Dry-run verified signed manifest.");
        emit("complete", "mcl-devops deploy-apply --dry-run", ["mcl-devops", "deploy-apply", "--dry-run"], "succeeded", 0);
        return 0;
    }

    auto desired = manifestDesiredSystemPath(manifest);
    auto previousResult = currentGeneration(args, queryRunner);
    auto previous = previousResult.stdout.strip;
    if (
        args.activationMode == DeploymentActivationMode.nixDarwin
        && (!previousResult.succeeded || previous == "")
    )
    {
        emit("switch", "query current generation", [], "failed", previousResult.exitCode,
            "Failed to determine current system generation", "generation_query_failed",
            previousResult.stderr.stderrSummary);
        markDeploymentState(args.stateDir, manifest, "failed",
            "Could not determine the previous system generation.");
        return 1;
    }

    // NixOS only: was the last switch into the selected generation started and
    // never confirmed? Then `previous == desired` does not mean "converged" --
    // activation selected the generation, but switch-to-configuration stopped
    // before it restarted and started units. See IncompleteSwitchMarker.
    long nowSeconds()
    {
        import std.datetime.systime : Clock;

        return deps.now !is null ? deps.now() : Clock.currTime.toUnixTime;
    }
    auto bootId = deps.bootId !is null ? deps.bootId() : currentBootId();
    auto tracksIncompleteSwitch = args.activationMode == DeploymentActivationMode.nixos;
    auto switchMarker = tracksIncompleteSwitch
        ? loadIncompleteSwitchMarker(args.stateDir, args.target)
        : Nullable!IncompleteSwitchMarker.init;
    if (!switchMarker.isNull && switchMarker.get.bootId != "" && bootId != ""
        && switchMarker.get.bootId != bootId)
    {
        // The host rebooted since: boot activation starts every unit of the
        // generation it boots, so whatever the interrupted switch left undone
        // is done. Keeping the marker would only force a redundant switch.
        removeIncompleteSwitchMarker(args.stateDir, args.target);
        switchMarker = Nullable!IncompleteSwitchMarker.init;
    }
    auto incompleteSwitch = previousResult.succeeded && previous == desired
        && incompleteSwitchMatches(switchMarker, previous);

    if (incompleteSwitch)
    {
        auto marker = switchMarker.get;
        if (deps.onIncompleteSwitch !is null)
            deps.onIncompleteSwitch();
        JSONValue[string] markerMetadata = [
            "previousGeneration": JSONValue(previous),
            "newGeneration": JSONValue(previous),
            "markerDeploymentId": JSONValue(marker.deploymentId),
            "markerPreviousGeneration": JSONValue(marker.previousGeneration),
            "switchStartedAt": JSONValue(marker.startedAt),
            "switchFailures": JSONValue(marker.failures),
        ];
        // Loud by construction: a half-applied host is a failure signal on
        // every run that observes it (mcl_deployment_phase_failures_total
        // {phase="switch",error_code="switch_incomplete"}), until a switch
        // completes.
        emit("switch", "detect incomplete switch", ["mcl-devops", "deploy-apply"], "failed", 1,
            "The selected generation's last switch-to-configuration did not complete",
            "switch_incomplete", "", markerMetadata, true);

        if (deps.requireAlreadyCurrent)
        {
            markDeploymentState(args.stateDir, manifest, "failed",
                "Retry budget exhausted while the selected generation's switch is incomplete.");
            markerMetadata["outcome"] = JSONValue("switch-incomplete");
            emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
                "failed", 1,
                "Retry budget exhausted; the host is half-applied and needs a completed switch",
                "switch_incomplete", "", markerMetadata);
            return 1;
        }

        auto retryAt = marker.lastFailureAt + incompleteSwitchRetryDelaySeconds(
            args.incompleteSwitchBackoffSeconds.to!long, marker.failures);
        if (nowSeconds() < retryAt)
        {
            if (deps.onIncompleteSwitchBackoff !is null)
                deps.onIncompleteSwitchBackoff();
            markDeploymentState(args.stateDir, manifest, "deferred",
                "Incomplete switch retry is backing off.");
            markerMetadata["outcome"] = JSONValue("switch-incomplete-backoff");
            markerMetadata["retryAt"] = JSONValue(retryAt);
            emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
                "skipped", deployApplyDeferredExitCode,
                "Incomplete switch retry is backing off",
                "switch_incomplete_backoff", "", markerMetadata, true);
            return deployApplyDeferredExitCode;
        }
        // Otherwise fall through to a full transaction for the same
        // generation: restore (cheap, the closure is present), the pre-switch
        // hook, and a fresh switch-to-configuration.
    }

    // A newer signed manifest identity can legitimately name the generation
    // that is already selected (for example, an infra-only revision whose m3
    // closure did not change). Authentication and monotonic durable acceptance
    // above still advance the desired-state high-water mark, but no deployment
    // transaction is required. This check must remain before closure restore
    // and every lifecycle hook: those surfaces may stop workloads in
    // preparation for a switch and are not harmless merely because activation
    // would eventually select the same store path.
    if (previousResult.succeeded && previous == desired && !incompleteSwitch)
    {
        // Tell the pull agent that this path did not start a new generation
        // transaction even when lifecycle recovery below fails. Retry budget
        // measures restore/switch attempts, not cleanup-only retries.
        if (deps.onAlreadyCurrent !is null)
            deps.onAlreadyCurrent();

        // A host with lifecycle hooks may retain authenticated recovery state
        // after the generation itself became current (for example when its
        // post-switch resource restoration failed). The ordinary pre-switch
        // hook cannot be reused here: on a clean host it may cordon workloads
        // and create exactly the transaction this shortcut avoids. Require a
        // dedicated probe/recovery contract instead, and fail closed when a
        // lifecycle-enabled caller omitted it.
        if (
            args.alreadyCurrentRecoveryHook == ""
            && (args.preSwitchHook != "" || args.postSwitchHook != "")
        )
        {
            markDeploymentState(args.stateDir, manifest, "failed",
                "Already-current lifecycle recovery hook is required.");
            emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
                "failed", 1,
                "Already-current lifecycle recovery hook is required",
                "missing_already_current_recovery_hook", "", [
                    "previousGeneration": JSONValue(previous),
                    "newGeneration": JSONValue(previous),
                    "outcome": JSONValue("already-current-recovery-failed"),
                ], true);
            return 1;
        }

        auto recovery = runLifecycleHook(
            runner, args.alreadyCurrentRecoveryHook, desired, previous);
        if (!recovery.succeeded)
        {
            markDeploymentState(args.stateDir, manifest, "failed",
                "Already-current lifecycle recovery failed.");
            emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
                "failed", recovery.exitCode,
                "Already-current lifecycle recovery failed",
                "already_current_recovery_failed", recovery.stderr.stderrSummary, [
                    "previousGeneration": JSONValue(previous),
                    "newGeneration": JSONValue(previous),
                    "outcome": JSONValue("already-current-recovery-failed"),
                    "lifecycleStage": JSONValue("already-current-recovery"),
                ], true);
            return 1;
        }

        markDeploymentState(args.stateDir, manifest, "succeeded",
            "Desired system generation was already current.");
        emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
            "succeeded", 0, "", "command_failed", "", [
                "previousGeneration": JSONValue(previous),
                "newGeneration": JSONValue(previous),
                "outcome": JSONValue("already-current"),
                "lifecycleRecoveryChecked": JSONValue(
                    args.alreadyCurrentRecoveryHook != ""),
            ]);
        return 0;
    }

    // A retry whose transaction budget is already exhausted may enter this
    // function only to complete exact-current lifecycle recovery. The agent's
    // earlier equality preflight is deliberately not trusted as an authority:
    // another activation can move the profile between that read and this one.
    // Re-check at the last boundary before restore and every ordinary lifecycle
    // or activation surface, and preserve the exhausted budget on mismatch.
    if (deps.requireAlreadyCurrent)
    {
        markDeploymentState(args.stateDir, manifest, "failed",
            "Retry budget exhausted before exact-current recovery.");
        emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
            "failed", 1,
            "Retry budget exhausted before exact-current recovery",
            "retry_budget_exhausted", "", [
                "desiredGeneration": JSONValue(desired),
                "observedGeneration": JSONValue(previous),
                "outcome": JSONValue("retry-budget-exhausted"),
            ]);
        return 1;
    }

    // A transient cache failure recorded earlier is still inside its backoff.
    // Do not touch the cache again until the deadline; the attempt budget is
    // untouched because this returns the deferred exit, not a hard failure.
    int deferRetryableClosureRestore(ClosureRestoreBackoff backoff)
    {
        if (deps.onRetryableRestoreBackoff !is null)
            deps.onRetryableRestoreBackoff();
        markDeploymentState(args.stateDir, manifest, "deferred",
            "Transient closure restore failure is backing off.");
        emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
            "skipped", deployApplyDeferredExitCode,
            "Closure restore is backing off after a transient cache failure",
            "cache_restore_backoff", "", [
                "outcome": JSONValue("cache-restore-backoff"),
                "retryAt": JSONValue(backoff.retryAt),
                "backoffSeconds": JSONValue(backoff.backoffSeconds),
                "restoreFailures": JSONValue(backoff.failures),
            ], true);
        return deployApplyDeferredExitCode;
    }

    auto pendingRestoreBackoff = deps.backOffRetryableRestore
        ? loadClosureRestoreBackoff(args.stateDir, args.target)
        : Nullable!ClosureRestoreBackoff.init;
    if (!pendingRestoreBackoff.isNull
        && closureRestoreBackoffPending(pendingRestoreBackoff.get, nowSeconds()))
        return deferRetryableClosureRestore(pendingRestoreBackoff.get);

    ProcessResult restore;
    string[] restoreArgv;
    JSONValue[string] restoreMetadata;
    if (args.restoreCommand != "")
    {
        restoreArgv = ["sh", "-c", args.restoreCommand];
        restore = shell(runner, args.restoreCommand);
    }
    else
    {
        import std.file : mkdirRecurse;
        import std.path : dirName;

        auto gcRoot = restoreGcRootPath(args.stateDir, args.target);
        mkdirRecurse(gcRoot.dirName);
        restoreArgv = restoreClosureCommand(manifest, desired, gcRoot, args.netrcFile);
        restoreMetadata["gcRoot"] = JSONValue(gcRoot);
        restore = runner(restoreArgv);
    }
    // Activation registers the generation in the system profile, which roots it
    // from then on; a failed or rolled-back generation should not stay pinned.
    scope(exit)
        if (args.restoreCommand == "")
            removeGcRoot(restoreGcRootPath(args.stateDir, args.target));
    auto restoreRetryable = closureRestoreFailureRetryable(restore);
    emit("agent-restore", "nix restore deployment closure", restoreArgv,
        restore.succeeded ? "succeeded" : "failed",
        restore.exitCode,
        restore.succeeded ? "" : "Failed to restore deployment closure",
        "cache_restore_failed",
        restore.succeeded ? "" : restore.stderr.stderrSummary,
        restoreMetadata,
        restoreRetryable);
    if (!restore.succeeded)
    {
        if (restoreRetryable && deps.backOffRetryableRestore)
        {
            auto failures = pendingRestoreBackoff.isNull
                ? 1 : pendingRestoreBackoff.get.failures + 1;
            auto now = nowSeconds();
            auto backoffSeconds = closureRestoreBackoffSeconds(args.target, now, failures);
            auto backoff = ClosureRestoreBackoff(
                retryAt: now + backoffSeconds,
                backoffSeconds: backoffSeconds,
                failures: failures,
            );
            writeClosureRestoreBackoff(args.stateDir, args.target, backoff);
            return deferRetryableClosureRestore(backoff);
        }
        // A 4xx or unrecognised failure ends the transient streak; it is an
        // ordinary failed attempt from here on.
        if (!restoreRetryable)
            removeClosureRestoreBackoff(args.stateDir, args.target);
        markDeploymentState(args.stateDir, manifest, "failed", "Closure restore failed.");
        return 1;
    }
    removeClosureRestoreBackoff(args.stateDir, args.target);

    // nix-darwin: the desired generation's activation checks run before the
    // pre-switch hook and before the profile write. A generation they refuse
    // would fail activation and be rolled back on every poll, with a CI
    // cordon each time on hosts whose hook takes one; refused here, nothing
    // is selected, hooked, activated or rolled back (pull-agent.md,
    // "Activation Checks Before The Switch").
    if (args.activationMode == DeploymentActivationMode.nixDarwin)
    {
        auto checksArgv = darwinActivationChecksCommand(desired);
        auto checks = runner(checksArgv);
        auto refusal = checks.succeeded ? "" : darwinActivationChecksRefusal(checks.stderr);
        auto checksMetadata = [
            "lifecycleStage": JSONValue("activation-checks"),
            "desiredGeneration": JSONValue(desired),
            "previousGeneration": JSONValue(previous),
        ];
        if (!checks.succeeded)
            checksMetadata["reason"] = JSONValue(refusal);
        emit("switch", "nix-darwin activation checks", checksArgv,
            checks.succeeded ? "succeeded" : "failed",
            checks.exitCode,
            checks.succeeded ? ""
                : "nix-darwin activation checks refused the desired generation: " ~ refusal,
            "activation_checks_refused",
            checks.succeeded ? "" : checks.stderr.stderrSummary,
            checksMetadata,
            false);
        if (!checks.succeeded)
        {
            markDeploymentState(args.stateDir, manifest, "failed",
                "nix-darwin activation checks refused the desired generation: " ~ refusal ~ ".");
            emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
                "failed", deployApplyActivationChecksRefusedExitCode,
                "nix-darwin activation checks refused the desired generation: " ~ refusal,
                "activation_checks_refused",
                checks.stderr.stderrSummary, [
                    "lifecycleStage": JSONValue("activation-checks"),
                    "outcome": JSONValue("activation-checks-refused"),
                    "reason": JSONValue(refusal),
                ], false);
            if (deps.onActivationChecksRefused !is null)
                deps.onActivationChecksRefused(refusal);
            return deployApplyActivationChecksRefusedExitCode;
        }
    }

    // The pre-switch hook runs after the closure is restored and before any
    // activation, while the previous generation's services still serve. It
    // gets DESIRED PREVIOUS; on an incomplete-switch retry the two are equal
    // because the generation is already selected.
    auto preHook = runLifecycleHook(runner, args.preSwitchHook, desired, previous, "",
        args.preSwitchHookTimeoutSeconds);
    auto preDeferred = preHook.exitCode == deployApplyDeferredExitCode;
    auto preTimedOut = lifecycleHookTimedOut(preHook, args.preSwitchHookTimeoutSeconds);
    auto preContinues = !preHook.succeeded && !preDeferred
        && args.preSwitchHookFailure == HookFailurePolicy.continue_;
    if (args.preSwitchHook != "")
        emit("switch", "deployment readiness hook",
            [args.preSwitchHook, desired, previous],
            preHook.succeeded ? "succeeded" : preDeferred ? "skipped" : "failed",
            preHook.exitCode,
            preHook.succeeded ? ""
                : preDeferred ? "Deployment readiness hook deferred activation"
                : preTimedOut ? "Deployment readiness hook timed out after "
                    ~ args.preSwitchHookTimeoutSeconds.to!string ~ "s"
                : "Deployment readiness hook failed",
            preHook.succeeded ? "command_failed"
                : preDeferred ? "deployment_deferred"
                : preTimedOut ? "pre_switch_hook_timeout" : "pre_switch_hook_failed",
            preHook.succeeded ? "" : preHook.stderr.stderrSummary,
            [
                "lifecycleStage": JSONValue("pre-switch"),
                "desiredGeneration": JSONValue(desired),
                "previousGeneration": JSONValue(previous),
                "timeoutSeconds": JSONValue(cast(long) args.preSwitchHookTimeoutSeconds),
                "failurePolicy": JSONValue(hookFailurePolicyName(args.preSwitchHookFailure)),
                "continuedAfterFailure": JSONValue(preContinues),
            ],
            preDeferred);
    if (!preHook.succeeded && !preContinues)
    {
        auto deferred = preDeferred;
        // The terminal event and the durable state name WHICH readiness
        // condition failed: the hook reports it on stderr. Without this the
        // outcome an operator reads said only "conditions are not met"
        // (m3, 2026-10-08), and the reason sat in an earlier event.
        auto hookReason = preHook.stderr.stderrSummary;
        markDeploymentState(args.stateDir, manifest, deferred ? "deferred" : "failed",
            (deferred
                ? "Readiness hook deferred deployment; retry budget was not consumed."
                : "Readiness hook failed.")
            ~ (hookReason.length ? " " ~ hookReason : ""));
        emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
            deferred ? "skipped" : "failed",
            deferred ? deployApplyDeferredExitCode : 1,
            deferred ? "Deployment readiness conditions are not met."
                : preTimedOut ? "Deployment readiness hook timed out."
                : "Deployment readiness hook failed.",
            deferred ? "deployment_deferred"
                : preTimedOut ? "pre_switch_hook_timeout" : "pre_switch_hook_failed",
            hookReason, [
                "lifecycleStage": JSONValue("pre-switch"),
                "outcome": JSONValue(deferred ? "deferred" : "failed"),
            ], deferred);
        return deferred ? deployApplyDeferredExitCode : 1;
    }

    bool switchOk;
    bool stagedForReboot;
    string current;
    string outcome;
    string state;
    string stateMessage;

    if (args.activationMode == DeploymentActivationMode.nixos)
    {
        auto switchCommand = args.switchCommand == ""
            ? nixosSwitchCommand(args.systemProfile, desired)
            : args.switchCommand;
        // Record the switch as started BEFORE running it, carrying the failure
        // count of an earlier attempt at the same generation for the backoff.
        auto carried = !switchMarker.isNull && switchMarker.get.generation == desired;
        writeIncompleteSwitchMarker(args.stateDir, IncompleteSwitchMarker(
            target: args.target,
            generation: desired,
            previousGeneration: carried && switchMarker.get.previousGeneration != ""
                ? switchMarker.get.previousGeneration : previous,
            bootId: bootId,
            deploymentId: manifestDeploymentId(manifest),
            sequence: cast(long) manifestSequence(manifest),
            startedAt: nowSeconds(),
            failures: carried ? switchMarker.get.failures : 0,
            lastFailureAt: carried ? switchMarker.get.lastFailureAt : 0,
        ));
        import std.process : escapeShellFileName;

        auto switched = detachedSwitch(runner, switchCommand, !args.noDetachSwitch,
            "rm -f " ~ escapeShellFileName(incompleteSwitchMarkerPath(args.stateDir, args.target)));
        auto currentResult = currentGeneration(args, queryRunner);
        current = currentResult.stdout.strip;
        switchOk = switched.succeeded;
        // A refusal that only a reboot can resolve is not a failed switch.
        auto rebootOnly = !switched.succeeded && args.switchCommand == ""
            && refusedOnlyBySwitchInhibitors(switched.stderr);
        // A failed switch that nevertheless selected the generation left the
        // host half-applied; the marker makes the next run finish it.
        auto leftIncomplete = !switched.succeeded && !rebootOnly
            && currentResult.succeeded && current == desired;
        if (switched.succeeded || rebootOnly)
            // rebootOnly: the pre-switch checks refused before activating.
            removeIncompleteSwitchMarker(args.stateDir, args.target);
        else
        {
            auto failed = loadIncompleteSwitchMarker(args.stateDir, args.target);
            if (!failed.isNull && failed.get.generation == desired)
            {
                auto marker = failed.get;
                marker.failures += 1;
                marker.lastFailureAt = nowSeconds();
                writeIncompleteSwitchMarker(args.stateDir, marker);
            }
        }
        emit("switch", "switch-to-configuration", ["sh", "-c", switchCommand],
            switched.succeeded ? "succeeded" : "failed",
            switched.exitCode,
            switched.succeeded ? ""
                : rebootOnly ? "System switch refused: a switch inhibitor changed and needs a reboot"
                : leftIncomplete ? "System switch failed after activation selected the generation; "
                    ~ "the next run re-runs the switch"
                : "System switch failed",
            rebootOnly ? "switch_inhibited" : "switch_failed",
            switched.succeeded ? "" : switched.stderr.stderrSummary,
            [
                "previousGeneration": JSONValue(previous),
                "newGeneration": JSONValue(current),
                "switchIncomplete": JSONValue(leftIncomplete),
                "incompleteSwitchRetry": JSONValue(incompleteSwitch),
            ]);

        // Install the generation as the boot default instead, so the next
        // reboot -- planned, or a crash recovery -- comes up on it. Without
        // this the host keeps booting the previous generation and the
        // deployment can never converge (2026-10-14: five office hosts stuck
        // on dbus -> dbus-broker, two of them through a reboot).
        if (rebootOnly)
        {
            auto bootCommand = nixosBootCommand(args.systemProfile, desired);
            auto staged = detachedSwitch(runner, bootCommand, !args.noDetachSwitch);
            stagedForReboot = staged.succeeded;
            emit("switch", "switch-to-configuration boot", ["sh", "-c", bootCommand],
                staged.succeeded ? "succeeded" : "failed",
                staged.exitCode,
                staged.succeeded ? "" : "Installing the generation as the boot default failed",
                "boot_stage_failed",
                staged.succeeded ? "" : staged.stderr.stderrSummary,
                [
                    "previousGeneration": JSONValue(previous),
                    "bootGeneration": JSONValue(desired),
                ]);
        }
    }
    else
    {
        auto profileSet = setDarwinSystemProfile(runner, args.systemProfile, desired);
        auto activated = profileSet.succeeded
            ? activateDarwinGeneration(runner, desired)
            : ProcessResult(profileSet.exitCode, "", profileSet.stderr);
        switchOk = profileSet.succeeded && activated.succeeded;
        current = currentGeneration(args, queryRunner).stdout.strip;
        auto switchArgv = profileSet.succeeded
            ? [desired ~ "/activate"]
            : ["nix-env", "--profile", args.systemProfile, "--set", desired];
        auto switchError = profileSet.succeeded ? activated : profileSet;
        emit("switch", "nix-darwin profile activation", switchArgv,
            switchOk ? "succeeded" : "failed",
            switchError.exitCode,
            switchOk ? "" : "nix-darwin system switch failed",
            "switch_failed",
            switchOk ? "" : switchError.stderr.stderrSummary,
            [
                "previousGeneration": JSONValue(previous),
                "newGeneration": JSONValue(current),
                "systemProfile": JSONValue(args.systemProfile),
            ]);

        if (profileSet.succeeded && !activated.succeeded)
        {
            auto profileRestored = setDarwinSystemProfile(runner, args.systemProfile, previous);
            auto generationRestored = activateDarwinGeneration(runner, previous);
            auto rollbackOk = profileRestored.succeeded && generationRestored.succeeded;
            current = currentGeneration(args, queryRunner).stdout.strip;
            auto rollbackError = !profileRestored.succeeded ? profileRestored : generationRestored;
            emit("rollback", "nix-darwin activation rollback",
                ["nix-env", "--profile", args.systemProfile, "--set", previous,
                    "&&", previous ~ "/activate"],
                rollbackOk ? "succeeded" : "failed",
                rollbackOk ? 0 : rollbackError.exitCode,
                rollbackOk ? "" : "Failed to restore previous nix-darwin generation",
                "rollback_failed",
                rollbackOk ? "" : rollbackError.stderr.stderrSummary,
                [
                    "previousGeneration": JSONValue(previous),
                    "failedGeneration": JSONValue(desired),
                    "systemProfile": JSONValue(args.systemProfile),
                ]);
        }
    }

    bool healthOk = switchOk;
    if (switchOk)
    {
        foreach (check; manifest["healthChecks"].array)
        {
            string[] command;
            if (check["kind"].str == "command")
                command = [
                    "timeout", check["timeoutSeconds"].integer.to!string,
                    "sh", "-c", check["target"].str,
                ];
            else if (check["kind"].str == "systemd")
                command = ["systemctl", "is-active", "--quiet", check["target"].str];
            else
                command = ["false"];

            auto result = runner(command);
            healthOk = healthOk && result.succeeded;
            emit("healthcheck", check["name"].str, command,
                result.succeeded ? "succeeded" : "failed",
                result.exitCode,
                result.succeeded ? "" : "Health check failed",
                "healthcheck_failed",
                result.succeeded ? "" : result.stderr.stderrSummary,
                [
                    "kind": JSONValue(check["kind"].str),
                    "target": JSONValue(check["target"].str),
                ]);
        }
    }

    if (stagedForReboot)
    {
        outcome = "reboot-required";
        state = "reboot-required";
        stateMessage = "A switch inhibitor changed; the generation is the boot default "
            ~ "and takes effect at the next reboot.";
    }
    else if (!switchOk)
    {
        outcome = "switch-failed";
        state = "failed";
        stateMessage = "System switch failed.";
    }
    else if (!healthOk)
    {
        outcome = "healthcheck-failed";
        state = "failed";
        stateMessage = "Health check failed.";
        if (automaticRollbackRequested(manifest) && previous != "")
        {
            ProcessResult rollback;
            string[] rollbackArgv;
            if (args.activationMode == DeploymentActivationMode.nixos)
            {
                auto rollbackCommand = args.rollbackCommand == ""
                    ? nixosSwitchCommand(args.systemProfile, previous)
                    : args.rollbackCommand;
                rollback = detachedSwitch(runner, rollbackCommand, !args.noDetachSwitch);
                rollbackArgv = ["sh", "-c", rollbackCommand];
            }
            else
            {
                auto profileRestored = setDarwinSystemProfile(runner, args.systemProfile, previous);
                auto generationRestored = activateDarwinGeneration(runner, previous);
                rollback = !profileRestored.succeeded ? profileRestored : generationRestored;
                rollbackArgv = ["nix-env", "--profile", args.systemProfile, "--set", previous,
                    "&&", previous ~ "/activate"];
            }
            emit("rollback", args.activationMode == DeploymentActivationMode.nixos
                    ? "switch-to-configuration rollback"
                    : "nix-darwin health-check rollback",
                rollbackArgv,
                rollback.succeeded ? "succeeded" : "failed",
                rollback.exitCode,
                rollback.succeeded ? "" : "Automatic rollback failed",
                "rollback_failed",
                rollback.succeeded ? "" : rollback.stderr.stderrSummary,
                [
                    "previousGeneration": JSONValue(previous),
                    "failedGeneration": JSONValue(current),
                ]);
            if (rollback.succeeded)
            {
                outcome = "rolled-back";
                state = "rolled-back";
                stateMessage = "Health check failed; rolled back.";
                current = currentGeneration(args, queryRunner).stdout.strip;
            }
            else
            {
                stateMessage = "Health check and rollback failed.";
            }
        }
    }
    else
    {
        outcome = "succeeded";
        state = "succeeded";
        stateMessage = "Deployment converged.";
    }

    auto postHook = runLifecycleHook(runner, args.postSwitchHook, desired, previous, outcome,
        args.postSwitchHookTimeoutSeconds);
    auto postTimedOut = lifecycleHookTimedOut(postHook, args.postSwitchHookTimeoutSeconds);
    if (args.postSwitchHook != "")
        emit("switch", "deployment cleanup hook",
            [args.postSwitchHook, desired, previous, outcome],
            postHook.succeeded ? "succeeded" : "failed",
            postHook.exitCode,
            postHook.succeeded ? ""
                : postTimedOut ? "Deployment cleanup hook timed out after "
                    ~ args.postSwitchHookTimeoutSeconds.to!string ~ "s"
                : "Deployment cleanup hook failed",
            postTimedOut ? "post_switch_hook_timeout" : "post_switch_hook_failed",
            postHook.succeeded ? "" : postHook.stderr.stderrSummary,
            [
                "lifecycleStage": JSONValue("post-switch"),
                "desiredGeneration": JSONValue(desired),
                "previousGeneration": JSONValue(previous),
                "outcome": JSONValue(outcome),
            ]);
    if (!postHook.succeeded && state == "succeeded")
    {
        state = "failed";
        stateMessage = "Post-switch lifecycle hook failed.";
    }

    if (!postHook.succeeded && state == "reboot-required")
    {
        state = "failed";
        stateMessage = "Post-switch lifecycle hook failed.";
    }

    markDeploymentState(args.stateDir, manifest, state, stateMessage);
    auto succeeded = state == "succeeded";
    auto rebootRequired = state == "reboot-required";
    emit("complete", "mcl-devops deploy-apply", ["mcl-devops", "deploy-apply"],
        succeeded ? "succeeded" : rebootRequired ? "reboot-required" : "failed",
        succeeded ? 0 : rebootRequired ? deployApplyRebootRequiredExitCode : 1,
        succeeded ? "" : rebootRequired ? "Deployment takes effect at the next reboot"
            : "Deployment did not converge",
        succeeded ? "command_failed" : rebootRequired ? "reboot_required" : "deployment_failed",
        "", [
            "previousGeneration": JSONValue(previous),
            "newGeneration": JSONValue(current),
            "outcome": JSONValue(outcome),
        ]);
    return succeeded ? 0 : rebootRequired ? deployApplyRebootRequiredExitCode : 1;
}

// A short Attic outage (HTTP 5xx, a timeout, a connection reset) must be
// recorded as retryable. HTTP 4xx and anything we do not recognise stay
// non-retryable: those need a human, not another attempt. See
// metacraft-labs/devops-modules#827.
@("test_deploy_apply_classifies_transient_closure_restore_failures_as_retryable")
unittest
{
    import std.algorithm : filter;
    import std.array : array;
    import std.conv : to;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deployment_events : readDeploymentEvents;

    auto base = uniqueDeployStateTestPath("deploy-apply-restore-retryable");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;
    auto desired = "/nix/store/22222222222222222222222222222222-nixos-system-host";
    auto previous = "/nix/store/11111111111111111111111111111111-nixos-system-host";
    manifestPath.write(signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-restore-retryable",
        target: "host",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"))
        .toString(JSONOptions.doNotEscapeSlashes));

    static struct Sample
    {
        string name;
        string stderr;
        int exitCode;
        bool retryable;
    }
    auto samples = [
        Sample("http-502",
            "error: unable to download 'https://cache.metacraft-labs.com/nar/x.nar': HTTP error 502\n"
            ~ "response body:\n<html><head><title>502 Bad Gateway</title></head></html>\n",
            1, true),
        Sample("http-500",
            "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 500 Internal Server Error\n",
            1, true),
        Sample("http-503",
            "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 503 Service Unavailable\n",
            1, true),
        Sample("http-401",
            "error: unable to download 'https://cache.metacraft-labs.com/nar/x.nar': HTTP error 401\n"
            ~ "401 Unauthorized\n",
            1, false),
        Sample("http-403",
            "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 403 Forbidden\n",
            1, false),
        Sample("http-404",
            "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 404 Not Found\n",
            1, false),
        Sample("timeout",
            "error: unable to download 'https://cache.example/nar/x.nar': curl error: Timeout was reached\n",
            1, true),
        Sample("timed-out",
            "error: unable to download 'https://cache.example/nar/x.nar': Operation timed out after 300000 milliseconds\n",
            1, true),
        Sample("connection-reset",
            "error: unable to download 'https://cache.example/nar/x.nar': Recv failure: Connection reset by peer\n",
            1, true),
        Sample("unrecognised",
            "error: path '/nix/store/22222222222222222222222222222222-nixos-system-host' is not valid\n",
            1, false),
        Sample("timeout-exit", "", 124, true),
        // Store path and URL names are not failure reports: a closure that
        // contains async-timeout or a 500-page package must not turn an
        // unrelated failure into a retryable one.
        Sample("timeout-in-store-path",
            "copying path '/nix/store/33333333333333333333333333333333-python3.12-async-timeout-4.0.3' "
            ~ "from 'https://cache.example'...\n"
            ~ "error: hash mismatch importing path "
            ~ "'/nix/store/33333333333333333333333333333333-python3.12-async-timeout-4.0.3'\n",
            1, false),
        Sample("timeout-in-unquoted-name",
            "building python3.12-async-timeout-4.0.3\n"
            ~ "error: No space left on device\n",
            1, false),
        Sample("timeout-in-setting-name",
            "warning: ignoring the client-specified setting 'connect-timeout'\n"
            ~ "error: cannot open connection to remote store 'daemon': permission denied\n",
            1, false),
        Sample("5xx-in-url",
            "error: unable to download 'https://cache.example/http 500/x.nar': hash mismatch\n",
            1, false),
        Sample("5xx-in-store-path",
            "copying path '/nix/store/44444444444444444444444444444444-nginx-error-pages-502-bad-gateway' "
            ~ "from 'https://cache.example'...\n"
            ~ "error: signature verification failed\n",
            1, false),
        Sample("http-504-gateway-timeout",
            "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 504\n"
            ~ "<title>504 Gateway Time-out</title>\n",
            1, true),
        Sample("http-4xx-wins-over-5xx",
            "warning: error: unable to download 'https://cache.example/nar/x.nar': HTTP error 500; retrying\n"
            ~ "error: unable to download 'https://cache.example/nar/y.nar': HTTP error 403 Forbidden\n",
            1, false),
    ];

    foreach (sample; samples)
    {
        auto stateDir = base ~ "." ~ sample.name ~ ".state";
        auto eventLog = base ~ "." ~ sample.name ~ ".events.jsonl";
        scope(exit)
        {
            if (stateDir.exists) stateDir.rmdirRecurse;
            if (eventLog.exists) eventLog.remove;
        }

        ProcessResult fakeRun(string[] command)
        {
            if (command == ["/bin/sh", "-c", "current-generation"])
                return ProcessResult(0, previous ~ "\n", "");
            if (command == ["/bin/sh", "-c", "restore-closure"])
                return ProcessResult(sample.exitCode, "", sample.stderr);
            return ProcessResult(99, "", "unexpected command: " ~ command.join(" "));
        }

        DeployApplyArgs args;
        args.manifest = manifestPath;
        args.target = "host";
        args.trustedManifestPublicKey = publicKey;
        args.stateDir = stateDir;
        args.eventLog = eventLog;
        args.generationCommand = "current-generation";
        args.restoreCommand = "restore-closure";

        assert(deployApplyImpl(args, DeployApplyDependencies(
            runProcess: &fakeRun,
            queryProcess: (string[] command) => ProcessResult(1, "", "closure metadata unavailable"),
        )) == 1, sample.name);
        // A direct deploy-apply has no retry loop to defer to: it fails and
        // leaves no backoff behind for a later run to honour.
        assert(loadClosureRestoreBackoff(stateDir, "host").isNull, sample.name);

        auto restores = readDeploymentEvents(eventLog)
            .filter!(event => event["phase"].str == "agent-restore")
            .array;
        assert(restores.length == 1, sample.name);
        assert(restores[0]["command"]["status"].str == "failed", sample.name);
        assert(restores[0]["error"]["code"].str == "cache_restore_failed", sample.name);
        assert(restores[0]["error"]["retryable"].boolean == sample.retryable,
            sample.name ~ ": retryable="
            ~ restores[0]["error"]["retryable"].boolean.to!string);
    }
}

@("test_deploy_apply_rejects_ssh_original_command")
unittest
{
    import std.exception : assertThrown;

    DeployApplyArgs args;
    args.target = "app-1";
    args.trustedManifestPublicKey = "ssh-ed25519 AAAATEST test";
    args.rejectSshOriginalCommand = true;

    environment["SSH_ORIGINAL_COMMAND"] = "sh";
    scope(exit) environment.remove("SSH_ORIGINAL_COMMAND");
    assertThrown!Exception(deployApplyImpl(args, DeployApplyDependencies()));
}

@("test_deploy_apply_rejects_wrong_manifest_target")
unittest
{
    import std.exception : assertThrown;
    import std.json : JSONOptions;

    auto manifestPath = deleteme ~ ".manifest.json";
    scope(exit)
    {
        if (manifestPath.exists) manifestPath.remove;
    }

    manifestPath.write(
        buildManifest(ManifestBuildRequest(
            deploymentId: "deploy-1",
            target: "app-2",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: 1,
            desiredSystemPath: "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-system",
        )).toString(JSONOptions.doNotEscapeSlashes)
    );

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "app-1";
    args.trustedManifestPublicKey = "ssh-ed25519 AAAATEST test";

    assertThrown!Exception(deployApplyImpl(args, DeployApplyDependencies()));
}

@("test_deploy_apply_rejects_post_validation_durable_state_replacement_without_partial_state")
unittest
{
    import std.file : getAttributes, rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath, targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-apply-post-validation-swap");
    auto keyPath = base ~ ".ed25519";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub"])
            if (path.exists) path.remove;
        foreach (variant; ["parse-invalid", "forged-high-water"])
        {
            auto stateDir = base ~ "." ~ variant ~ ".state";
            auto eventLog = base ~ "." ~ variant ~ ".events.jsonl";
            auto oldPath = base ~ "." ~ variant ~ ".old.json";
            auto newPath = base ~ "." ~ variant ~ ".new.json";
            if (stateDir.exists) stateDir.rmdirRecurse;
            foreach (path; [eventLog, oldPath, newPath])
                if (path.exists) path.remove;
        }
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    JSONValue signedManifest(string id, ulong sequence, string hash)
    {
        return signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: id,
            target: "target",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: sequence,
            desiredSystemPath: "/nix/store/" ~ hash ~ "-system",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    }

    foreach (variant; ["parse-invalid", "forged-high-water"])
    {
        auto stateDir = base ~ "." ~ variant ~ ".state";
        auto eventLog = base ~ "." ~ variant ~ ".events.jsonl";
        auto oldPath = base ~ "." ~ variant ~ ".old.json";
        auto newPath = base ~ "." ~ variant ~ ".new.json";
        auto oldManifest = signedManifest("deploy-11", 11,
            "11111111111111111111111111111111");
        auto newManifest = signedManifest("deploy-12", 12,
            "22222222222222222222222222222222");
        oldPath.write(oldManifest.toString(JSONOptions.doNotEscapeSlashes));
        newPath.write(newManifest.toString(JSONOptions.doNotEscapeSlashes));

        uint mutationCalls;
        uint queryCalls;
        // Process runners are deliberately inert: this test exercises real
        // parsing, OpenSSH signature verification, locking, and filesystem
        // state while proving no activation surface is reached.
        ProcessResult poisonMutation(string[] command)
        {
            mutationCalls++;
            return ProcessResult(99, "", "unexpected mutation");
        }
        ProcessResult countedQuery(string[] command)
        {
            queryCalls++;
            return ProcessResult(1, "", "closure metadata unavailable");
        }

        DeployApplyArgs args;
        args.manifest = oldPath;
        args.target = "target";
        args.trustedManifestPublicKey = publicKey;
        args.stateDir = stateDir;
        args.eventLog = eventLog;
        args.dryRun = true;

        assert(deployApplyImpl(args, DeployApplyDependencies(
            runProcess: &poisonMutation,
            queryProcess: &countedQuery,
        )) == 0);
        auto authenticTarget = targetLatestPath(stateDir, "target").readText;
        assert((targetLatestPath(stateDir, "target").getAttributes & 511) == 416);
        auto desiredBefore = manifestStatePath(stateDir, "desired", "deploy-11").readText;
        auto currentBefore = manifestStatePath(stateDir, "current", "deploy-11").readText;
        auto convergedBefore = manifestStatePath(stateDir, "converged", "deploy-11").readText;
        auto eventsBefore = eventLog.readText;
        auto queriesBefore = queryCalls;

        string replacement;
        if (variant == "parse-invalid")
            replacement = "{not-json";
        else
        {
            auto forged = authenticTarget.parseJSON;
            forged.object["sequence"] = JSONValue(999);
            replacement = forged.toString(JSONOptions.doNotEscapeSlashes);
        }

        args.manifest = newPath;
        bool seamCalled;
        bool rejected;
        try
        {
            deployApplyImpl(args, DeployApplyDependencies(
                runProcess: &poisonMutation,
                queryProcess: &countedQuery,
                afterDurableValidation: {
                    seamCalled = true;
                    targetLatestPath(stateDir, "target").write(replacement);
                },
            ));
        }
        catch (Exception)
        {
            rejected = true;
        }

        assert(seamCalled);
        assert(rejected);
        assert(targetLatestPath(stateDir, "target").readText == replacement);
        assert(manifestStatePath(stateDir, "desired", "deploy-11").readText == desiredBefore);
        assert(manifestStatePath(stateDir, "current", "deploy-11").readText == currentBefore);
        assert(manifestStatePath(stateDir, "converged", "deploy-11").readText
            == convergedBefore);
        assert(!manifestStatePath(stateDir, "desired", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "current", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "converged", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "superseded", "deploy-12").exists);
        assert(eventLog.readText == eventsBefore);
        assert(queryCalls == queriesBefore);
        assert(mutationCalls == 0);
    }
}

@("test_deploy_apply_stale_writer_fixture_releases_and_joins_during_failure_unwind")
unittest
{
    import core.time : seconds;

    auto workerPaused = new Semaphore(0);
    auto releaseWorker = new Semaphore(0);
    bool workerObservedRelease;
    auto worker = new Thread({
        workerPaused.notify();
        workerObservedRelease = releaseWorker.wait(30.seconds);
    });

    bool controlledFailureObserved;
    try
    {
        auto guard = ReleaseJoinThreadGuard(releaseWorker, worker);
        guard.start();
        assert(workerPaused.wait(30.seconds),
            "Blocked-writer teardown regression worker did not reach its pause handshake.");
        throw new Exception("controlled pre-release fixture failure");
    }
    catch (Exception error)
    {
        controlledFailureObserved = error.msg == "controlled pre-release fixture failure";
    }

    assert(controlledFailureObserved,
        "Blocked-writer teardown regression did not observe its controlled failure.");
    assert(workerObservedRelease,
        "Blocked-writer teardown did not release and join the worker during failure unwind.");
}

@("test_deploy_apply_target_lock_prevents_stale_writer_from_overtaking_newer_state")
unittest
{
    import core.time : seconds;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath, targetLatestPath;
    import mcl.utils.deployment_events : readDeploymentEvents;

    auto base = uniqueDeployStateTestPath("deploy-apply-concurrent-writers");
    auto keyPath = base ~ ".ed25519";
    auto oldPath = base ~ ".old.json";
    auto newPath = base ~ ".new.json";
    auto stateDir = base ~ ".state";
    auto eventLog = base ~ ".events.jsonl";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", oldPath, newPath, eventLog])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    JSONValue signedManifest(string id, ulong sequence, string hash)
    {
        return signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: id,
            target: "target",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: sequence,
            desiredSystemPath: "/nix/store/" ~ hash ~ "-system",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    }

    auto oldManifest = signedManifest("stable-deployment-id", 11,
        "11111111111111111111111111111111");
    auto newManifest = signedManifest("stable-deployment-id", 12,
        "22222222222222222222222222222222");
    auto oldBytes = oldManifest.toString(JSONOptions.doNotEscapeSlashes);
    auto newBytes = newManifest.toString(JSONOptions.doNotEscapeSlashes);
    oldPath.write(oldBytes);
    newPath.write(newBytes);

    ProcessResult poisonMutation(string[] command)
    {
        return ProcessResult(99, "", "unexpected mutation");
    }
    ProcessResult metadataUnavailable(string[] command)
    {
        return ProcessResult(1, "", "closure metadata unavailable");
    }

    DeployApplyArgs commonArgs(string path)
    {
        DeployApplyArgs args;
        args.manifest = path;
        args.target = "target";
        args.trustedManifestPublicKey = publicKey;
        args.stateDir = stateDir;
        args.eventLog = eventLog;
        args.dryRun = true;
        return args;
    }

    auto oldPaused = new Semaphore(0);
    auto releaseOld = new Semaphore(0);
    int oldResult = -1;
    Exception oldError;
    auto oldThread = new Thread({
        try
        {
            oldResult = deployApplyImpl(
                commonArgs(oldPath),
                DeployApplyDependencies(
                    runProcess: &poisonMutation,
                    queryProcess: &metadataUnavailable,
                    beforeStateLock: {
                        oldPaused.notify();
                        if (!releaseOld.wait(30.seconds))
                            throw new Exception(
                                "Stale-writer test fixture was not released before its safety ceiling.");
                    },
                ),
            );
        }
        catch (Exception e)
        {
            oldError = e;
        }
    });

    auto oldThreadGuard = ReleaseJoinThreadGuard(releaseOld, oldThread);
    oldThreadGuard.start();
    assert(oldPaused.wait(30.seconds),
        "Stale writer did not reach its pre-lock pause handshake.");
    assert(deployApplyImpl(
        commonArgs(newPath),
        DeployApplyDependencies(
            runProcess: &poisonMutation,
            queryProcess: &metadataUnavailable,
        ),
    ) == 0);
    auto targetAfterNew = targetLatestPath(stateDir, "target").readText;
    auto desiredAfterNew = manifestStatePath(
        stateDir, "desired", "stable-deployment-id").readText;
    auto currentAfterNew = manifestStatePath(
        stateDir, "current", "stable-deployment-id").readText;
    auto convergedAfterNew = manifestStatePath(
        stateDir, "converged", "stable-deployment-id").readText;
    auto eventsAfterNew = eventLog.readText;

    oldThreadGuard.releaseAndJoin();
    assert(oldError is null, oldError is null ? "" : oldError.msg);
    assert(oldResult == 0);
    assert(targetLatestPath(stateDir, "target").readText == targetAfterNew);
    assert(targetAfterNew == newBytes);
    assert(manifestDeploymentId(targetAfterNew.parseJSON) == "stable-deployment-id");
    assert(manifestSequence(targetAfterNew.parseJSON) == 12);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredAfterNew);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentAfterNew);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedAfterNew);
    assert(!manifestStatePath(
        stateDir, "superseded", "stable-deployment-id").exists);
    assert(eventLog.readText == eventsAfterNew);

    auto events = readDeploymentEvents(eventLog);
    assert(events.length == 2);
    assert(events[0]["deploymentId"].str == "stable-deployment-id");
    assert(events[0]["command"]["status"].str == "succeeded");
    assert(events[1]["deploymentId"].str == "stable-deployment-id");
    assert(events[1]["phase"].str == "complete");
}

@("test_deploy_apply_dry_run_does_not_touch_any_activation_surface")
unittest
{
    import std.exception : assertThrown;
    import std.file : dirEntries, rmdirRecurse, SpanMode;
    import std.json : JSONOptions;
    import std.path : buildPath;
    import mcl.utils.deploy_manifest : ManifestHealthCheck, ManifestSigningRequest,
        signManifest;
    import mcl.utils.deploy_state : manifestStatePath, targetLatestPath;
    import mcl.utils.deployment_events : readDeploymentEvents;

    auto base = uniqueDeployStateTestPath("deploy-apply-dry-run-surfaces");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    auto nonDryStateDir = base ~ ".non-dry.state";
    auto eventLog = base ~ ".events.jsonl";
    auto nonDryEventLog = base ~ ".non-dry.events.jsonl";
    auto mutationMarker = base ~ ".mutation-ran";
    auto queryMarker = base ~ ".query-ran";
    auto profilePath = base ~ ".system-profile";
    auto preHook = base ~ ".pre-hook";
    auto postHook = base ~ ".post-hook";
    scope(exit)
    {
        foreach (path; [
            base,
            keyPath,
            keyPath ~ ".pub",
            manifestPath,
            eventLog,
            nonDryEventLog,
            mutationMarker,
            queryMarker,
            profilePath,
            preHook,
            postHook,
        ])
            if (path.exists) path.remove;
        foreach (path; [stateDir, nonDryStateDir])
            if (path.exists) path.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/77777777777777777777777777777777-darwin-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-darwin-dry-run",
        target: "m3",
        system: "aarch64-darwin",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 77,
        desiredSystemPath: desired,
        healthChecks: [ManifestHealthCheck(
            name: "fatal health surface",
            target: "fatal-health-command",
            timeoutSeconds: 5,
        )],
        rollbackMode: "automatic",
        rollbackMaxAttempts: 1,
        onHealthCheckFailure: "rollback",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    auto signedText = manifest.toString(JSONOptions.doNotEscapeSlashes);
    manifestPath.write(signedText);

    uint mutationCalls;
    uint queryCalls;
    uint closureQueries;
    ProcessResult poisonMutation(string[] command)
    {
        mutationCalls++;
        mutationMarker.write(command.join("\n"));
        return ProcessResult(91, "", "poison mutation surface ran");
    }
    ProcessResult poisonQuery(string[] command)
    {
        if (command == ["nix", "path-info", "--json", "--recursive", desired])
        {
            closureQueries++;
            return ProcessResult(92, "", "closure metadata unavailable");
        }
        queryCalls++;
        queryMarker.write(command.join("\n"));
        return ProcessResult(93, "", "poison generation query surface ran");
    }

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "m3";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = profilePath;
    args.preSwitchHook = preHook;
    args.postSwitchHook = postHook;
    args.eventLog = eventLog;
    args.dryRun = true;
    args.restoreCommand = "fatal-restore";
    args.switchCommand = "fatal-switch";
    args.rollbackCommand = "fatal-rollback";
    args.generationCommand = "fatal-generation-query";

    assert(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &poisonMutation,
        queryProcess: &poisonQuery,
    )) == 0);

    // Every command-bearing surface is populated, including both lifecycle
    // hooks, restore, generation lookup, Darwin profile/activation, health,
    // and both rollback representations. Dry-run must reach none of them.
    assert(mutationCalls == 0);
    assert(queryCalls == 0);
    assert(closureQueries == 1);
    assert(!mutationMarker.exists);
    assert(!queryMarker.exists);
    assert(!profilePath.exists);
    assert(!preHook.exists);
    assert(!postHook.exists);

    assert(manifestStatePath(stateDir, "desired", "deploy-darwin-dry-run").readText
        == signedText);
    assert(targetLatestPath(stateDir, "m3").readText == signedText);
    auto current = manifestStatePath(
        stateDir, "current", "deploy-darwin-dry-run").readText.parseJSON;
    assert(current["currentState"].str == "accepted");
    assert(current["sequence"].integer == 77);
    auto converged = manifestStatePath(
        stateDir, "converged", "deploy-darwin-dry-run").readText.parseJSON;
    assert(converged["currentState"].str == "succeeded");
    assert(converged["message"].str == "Dry-run verified signed manifest.");
    assert(!manifestStatePath(stateDir, "failed", "deploy-darwin-dry-run").exists);
    assert(!manifestStatePath(stateDir, "superseded", "deploy-darwin-dry-run").exists);
    auto targetEntries = dirEntries(
        stateDir.buildPath("targets"), SpanMode.shallow).array;
    assert(targetEntries.length == 1);

    auto events = readDeploymentEvents(eventLog);
    assert(events.length == 2);
    assert(events[0]["deploymentId"].str == "deploy-darwin-dry-run");
    assert(events[0]["phase"].str == "activate-requested");
    assert(events[0]["command"]["status"].str == "succeeded");
    assert(events[0]["metadata"]["sequence"].integer == 77);
    assert(events[0]["metadata"]["dryRun"].boolean);
    assert(events[1]["deploymentId"].str == "deploy-darwin-dry-run");
    assert(events[1]["phase"].str == "complete");
    assert(events[1]["command"]["name"].str == "mcl-devops deploy-apply --dry-run");
    assert(events[1]["command"]["status"].str == "succeeded");

    // The otherwise-identical non-dry invocation must fail closed during
    // argument validation because Darwin never accepts generic switch/rollback
    // command overrides. It may not create state, events, or markers.
    args.dryRun = false;
    args.stateDir = nonDryStateDir;
    args.eventLog = nonDryEventLog;
    assertThrown!Exception(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &poisonMutation,
        queryProcess: &poisonQuery,
    )));
    assert(!nonDryStateDir.exists);
    assert(!nonDryEventLog.exists);
    assert(mutationCalls == 0);
    assert(queryCalls == 0);
    assert(closureQueries == 1);
    assert(!mutationMarker.exists);
    assert(!queryMarker.exists);
}

@("test_deploy_apply_same_id_sequence_high_water_is_signed_exact_and_monotonic")
unittest
{
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath, targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-apply-same-id-high-water");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    auto eventLog = base ~ ".events.jsonl";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath, eventLog])
            if (path.exists)
                path.remove;
        if (stateDir.exists)
            stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    string signedBytes(ulong sequence, string revision, string hash)
    {
        auto manifest = signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: "stable-deployment-id",
            target: "target",
            gitRevision: revision,
            sequence: sequence,
            desiredSystemPath: "/nix/store/" ~ hash ~ "-system",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
        return manifest.toString(JSONOptions.doNotEscapeSlashes);
    }

    auto sequence11 = signedBytes(11,
        "1123456789abcdef0123456789abcdef01234567",
        "11111111111111111111111111111111");
    auto sequence12 = signedBytes(12,
        "1223456789abcdef0123456789abcdef01234567",
        "12121212121212121212121212121212");
    auto sequence12Conflict = signedBytes(12,
        "2223456789abcdef0123456789abcdef01234567",
        "abababababababababababababababab");
    auto sequence13 = signedBytes(13,
        "1323456789abcdef0123456789abcdef01234567",
        "13131313131313131313131313131313");

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "target";
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.dryRun = true;
    args.preSwitchHook = base ~ ".must-not-run-pre";
    args.postSwitchHook = base ~ ".must-not-run-post";

    uint activationCalls;
    uint queryCalls;
    ProcessResult fatalActivation(string[] command)
    {
        activationCalls++;
        return ProcessResult(99, "", "unexpected activation");
    }
    ProcessResult queryUnavailable(string[] command)
    {
        queryCalls++;
        return ProcessResult(1, "", "metadata unavailable");
    }
    auto deps = DeployApplyDependencies(
        runProcess: &fatalActivation,
        queryProcess: &queryUnavailable,
    );

    manifestPath.write(sequence12);
    assert(deployApplyImpl(args, deps) == 0);
    assert(targetLatestPath(stateDir, "target").readText == sequence12);
    auto desiredBefore = manifestStatePath(
        stateDir, "desired", "stable-deployment-id").readText;
    auto currentBefore = manifestStatePath(
        stateDir, "current", "stable-deployment-id").readText;
    auto convergedBefore = manifestStatePath(
        stateDir, "converged", "stable-deployment-id").readText;
    auto eventsBefore = eventLog.readText;
    auto queryCallsBefore = queryCalls;

    // Equal sequence and exact signed bytes are an idempotent no-op.
    assert(deployApplyImpl(args, deps) == 0);
    assert(targetLatestPath(stateDir, "target").readText == sequence12);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedBefore);
    assert(eventLog.readText == eventsBefore);
    assert(queryCalls == queryCallsBefore);

    // A lower sequence is superseded regardless of deployment ID equality.
    manifestPath.write(sequence11);
    assert(deployApplyImpl(args, deps) == 0);
    assert(targetLatestPath(stateDir, "target").readText == sequence12);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedBefore);
    assert(eventLog.readText == eventsBefore);
    assert(queryCalls == queryCallsBefore);

    // The same sequence with different signed payload bytes is a collision.
    manifestPath.write(sequence12Conflict);
    assert(deployApplyImpl(args, deps) == deployApplyManifestConflictExitCode);
    assert(targetLatestPath(stateDir, "target").readText == sequence12);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedBefore);
    assert(eventLog.readText == eventsBefore);
    assert(queryCalls == queryCallsBefore);

    // A higher sequence is legitimate even when deploymentId is reused.
    manifestPath.write(sequence13);
    assert(deployApplyImpl(args, deps) == 0);
    assert(targetLatestPath(stateDir, "target").readText == sequence13);
    assert(manifestSequence(targetLatestPath(stateDir, "target").readText.parseJSON) == 13);
    assert(manifestSequence(
        manifestStatePath(stateDir, "current", "stable-deployment-id")
            .readText.parseJSON) == 13);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id")
        .readText.parseJSON["sequence"].integer == 13);
    assert(eventLog.readText != eventsBefore);
    assert(queryCalls == queryCallsBefore + 1);
    assert(activationCalls == 0);
}

@("test_deploy_apply_nix_darwin_switches_profile_and_activates")
unittest
{
    import std.algorithm : any, canFind;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, ManifestSubstituter,
        signManifest;
    import mcl.utils.deploy_state : manifestStatePath;

    auto base = uniqueDeployStateTestPath("deploy-apply-darwin-success");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto netrcPath = base ~ ".netrc";
    auto stateDir = base ~ ".state";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath, netrcPath])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }
    netrcPath.write("");

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/22222222222222222222222222222222-darwin-system";
    auto previous = "/nix/store/11111111111111111111111111111111-darwin-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-darwin-success",
        target: "m3",
        system: "aarch64-darwin",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
        substituters: [ManifestSubstituter(
            url: "https://cache.example/deployments",
            trustedPublicKey: "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        )],
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    string current = previous;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command == ["nix-env", "--profile", base ~ ".profile", "--set", desired])
            current = desired;
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, current ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "m3";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = base ~ ".profile";
    args.generationCommand = "current-generation";
    args.netrcFile = netrcPath;

    assert(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(current == desired);
    assert(commands.canFind([
        "nix-store", "--realise", desired, "--add-root", restoreGcRootPath(stateDir, "m3"),
        "--option", "substituters", "https://cache.example/deployments",
        "--option", "min-free", "0",
        "--option", "narinfo-cache-negative-ttl", "0",
        "--option", "trusted-public-keys",
        "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "--option", "netrc-file", netrcPath,
    ]));
    assert(commands.canFind(["nix-env", "--profile", args.systemProfile, "--set", desired]));
    assert(commands.canFind([desired ~ "/activate"]));
    assert(!commands.any!(command => command.canFind("systemd-run")));
    assert(manifestStatePath(stateDir, "converged", "deploy-darwin-success").exists);
}

@("test_deploy_apply_nixos_registers_the_generation_in_the_system_profile")
unittest
{
    import std.algorithm : any, canFind;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, ManifestSubstituter,
        signManifest;
    import mcl.utils.deploy_state : manifestStatePath;

    auto base = uniqueDeployStateTestPath("deploy-apply-nixos-profile");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/22222222222222222222222222222222-nixos-system-host";
    auto previous = "/nix/store/11111111111111111111111111111111-nixos-system-host";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-nixos-profile",
        target: "host",
        system: "x86_64-linux",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
        substituters: [ManifestSubstituter(
            url: "https://cache.example/deployments",
            trustedPublicKey: "deployments.example:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        )],
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    // The real default switch command, run in-process: the fake records it and
    // "activates" the generation when it sees it.
    auto expected = nixosSwitchCommand(base ~ ".profile", desired);
    string current = previous;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command == ["/bin/sh", "-c", expected])
            current = desired;
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, current ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "host";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.systemProfile = base ~ ".profile";
    args.generationCommand = "current-generation";
    args.noDetachSwitch = true;

    assert(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(current == desired);
    assert(commands.canFind(["/bin/sh", "-c", expected]));
    // Never a bare switch: that is the activation a reboot silently undoes.
    assert(!commands.canFind(["/bin/sh", "-c", desired ~ "/bin/switch-to-configuration switch"]));
    assert(manifestStatePath(stateDir, "converged", "deploy-nixos-profile").exists);
}

@("test_deploy_apply_nixos_stages_boot_default_when_only_a_switch_inhibitor_refuses")
unittest
{
    import std.algorithm : canFind;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath;

    auto base = uniqueDeployStateTestPath("deploy-apply-nixos-inhibited");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/22222222222222222222222222222222-nixos-system-host";
    auto previous = "/nix/store/11111111111111111111111111111111-nixos-system-host";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-nixos-inhibited",
        target: "host",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    foreach (otherCheckFails; [false, true])
    {
        if (stateDir.exists) stateDir.rmdirRecurse;
        auto switchCommand = nixosSwitchCommand(base ~ ".profile", desired);
        auto bootCommand = nixosBootCommand(base ~ ".profile", desired);
        string bootDefault = previous;
        string[][] commands;
        ProcessResult fakeRun(string[] command)
        {
            commands ~= command.dup;
            // The live switch is refused, as on nixos-ci-bare-003 (dbus -> broker).
            if (command == ["/bin/sh", "-c", switchCommand])
                return ProcessResult(1, "", "Checking switch inhibitors...\nSwitching into this system is not recommended.\n"
            ~ "Pre-switch check 'switchInhibitors' failed\nPre-switch checks failed\n"
                    ~ (otherCheckFails ? "Pre-switch check 'diskSpace' failed\n" : ""));
            if (command == ["/bin/sh", "-c", bootCommand])
                bootDefault = desired;
            return ProcessResult(0, "", "");
        }
        ProcessResult fakeQuery(string[] command)
        {
            if (command == ["/bin/sh", "-c", "current-generation"])
                return ProcessResult(0, previous ~ "\n", "");
            return ProcessResult(0, "{}", "");
        }

        DeployApplyArgs args;
        args.manifest = manifestPath;
        args.target = "host";
        args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
        args.stateDir = stateDir;
        args.systemProfile = base ~ ".profile";
        args.generationCommand = "current-generation";
        args.noDetachSwitch = true;

        auto result = deployApplyImpl(args, DeployApplyDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
        ));
        if (otherCheckFails)
        {
            // Any other failed pre-switch check stays a plain failure, with
            // nothing installed for the next boot.
            assert(result == 1);
            assert(!commands.canFind(["/bin/sh", "-c", bootCommand]));
            assert(bootDefault == previous);
        }
        else
        {
            assert(result == deployApplyRebootRequiredExitCode);
            assert(commands.canFind(["/bin/sh", "-c", bootCommand]));
            assert(bootDefault == desired);
            assert(!manifestStatePath(stateDir, "converged", "deploy-nixos-inhibited").exists);
        }
    }
}

@("test_deploy_apply_nix_darwin_restores_previous_profile_on_activation_failure")
unittest
{
    import std.algorithm : canFind;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath;

    auto base = uniqueDeployStateTestPath("deploy-apply-darwin-rollback");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/44444444444444444444444444444444-darwin-system";
    auto previous = "/nix/store/33333333333333333333333333333333-darwin-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-darwin-rollback",
        target: "m3",
        system: "aarch64-darwin",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    string current = previous;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command.length >= 5 && command[0] == "nix-env")
            current = command[$ - 1];
        if (command == [desired ~ "/activate"])
            return ProcessResult(31, "", "desired activation failed");
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, current ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "m3";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = base ~ ".profile";
    args.generationCommand = "current-generation";
    args.restoreCommand = "restore";

    assert(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 1);
    assert(current == previous);
    assert(commands.canFind(["nix-env", "--profile", args.systemProfile, "--set", desired]));
    assert(commands.canFind([desired ~ "/activate"]));
    assert(commands.canFind(["nix-env", "--profile", args.systemProfile, "--set", previous]));
    assert(commands.canFind([previous ~ "/activate"]));
    assert(manifestStatePath(stateDir, "failed", "deploy-darwin-rollback").exists);
}

@("deployApply.darwinActivationChecksRefusal names the accounts nix-darwin cannot create")
unittest
{
    // nix-darwin 25.11 modules/users/default.nix, ensurePerms, verbatim
    // including its colour codes and its "be create" grammar.
    auto create = "\x1b[1;31merror: users cannot be create over SSH without Full Disk Access,"
        ~ " aborting activation\x1b[0m\n"
        ~ "The user runquota could not be create as `darwin-rebuild` was not executed with"
        ~ " Full Disk Access over SSH.\nYou can either:\n";
    assert(darwinActivationChecksRefusal(create) == "needs-full-disk-access:runquota");
    // Several accounts, a deletion, and duplicates: sorted and unique.
    auto several = "error: users cannot be delete over SSH without Full Disk Access\n"
        ~ "The user zeta could not be delete as ...\n"
        ~ "The user alpha could not be create as ...\n"
        ~ "The user zeta could not be delete as ...\n";
    assert(darwinActivationChecksRefusal(several) == "needs-full-disk-access:alpha,zeta");
    // The Full Disk Access refusal with no account line still names the cause.
    assert(darwinActivationChecksRefusal(
        "users cannot be created over SSH without Full Disk Access") == "needs-full-disk-access:");
    // Any other failed check.
    assert(darwinActivationChecksRefusal("error: Nix daemon is not running\n") == "checks-failed");
    assert(darwinActivationChecksRefusal("") == "checks-failed");
}

@("test_deploy_apply_nix_darwin_activation_checks_refusal_selects_nothing")
unittest
{
    import std.algorithm : any, canFind, filter;
    import std.array : array;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;
    import mcl.utils.deploy_state : manifestStatePath;
    import mcl.utils.deployment_events : readDeploymentEvents;

    foreach (variant; ["full-disk-access", "other-check"])
    {
        auto base = uniqueDeployStateTestPath("deploy-apply-darwin-checks-" ~ variant);
        auto keyPath = base ~ ".ed25519";
        auto manifestPath = base ~ ".manifest.json";
        auto stateDir = base ~ ".state";
        auto eventLog = base ~ ".events.jsonl";
        scope(exit)
        {
            foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath, eventLog])
                if (path.exists) path.remove;
            if (stateDir.exists) stateDir.rmdirRecurse;
        }

        auto keygen = runProcessCapture([
            "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
        ]);
        assert(keygen.succeeded, keygen.stderr);
        auto desired = "/nix/store/66666666666666666666666666666666-darwin-system";
        auto previous = "/nix/store/55555555555555555555555555555555-darwin-system";
        auto manifest = signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: "deploy-darwin-checks-" ~ variant,
            target: "m3",
            system: "aarch64-darwin",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: 1,
            desiredSystemPath: desired,
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
        manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

        auto checks = darwinActivationChecksCommand(desired);
        auto refusal = variant == "full-disk-access"
            ? "\x1b[1;31merror: users cannot be create over SSH without Full Disk Access,"
                ~ " aborting activation\x1b[0m\nThe user runquota could not be create as"
                ~ " `darwin-rebuild` was not executed with Full Disk Access over SSH.\n"
            : "error: some other check failed\n";
        string current = previous;
        string[][] commands;
        ProcessResult fakeRun(string[] command)
        {
            commands ~= command.dup;
            if (command.length >= 5 && command[0] == "nix-env")
                current = command[$ - 1];
            if (command == checks)
                return ProcessResult(1, "", refusal);
            return ProcessResult(0, "", "");
        }
        ProcessResult fakeQuery(string[] command)
        {
            if (command == ["/bin/sh", "-c", "current-generation"])
                return ProcessResult(0, current ~ "\n", "");
            return ProcessResult(0, "{}", "");
        }

        string refusedReason;
        DeployApplyArgs args;
        args.manifest = manifestPath;
        args.target = "m3";
        args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
        args.stateDir = stateDir;
        args.activationMode = DeploymentActivationMode.nixDarwin;
        args.systemProfile = base ~ ".profile";
        args.generationCommand = "current-generation";
        args.restoreCommand = "restore";
        args.preSwitchHook = base ~ ".pre-switch";
        args.postSwitchHook = base ~ ".post-switch";
        args.eventLog = eventLog;

        assert(deployApplyImpl(args, DeployApplyDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
            onActivationChecksRefused: (string reason) { refusedReason = reason; },
        )) == deployApplyActivationChecksRefusedExitCode, variant);

        auto wantReason = variant == "full-disk-access"
            ? "needs-full-disk-access:runquota" : "checks-failed";
        assert(refusedReason == wantReason, variant ~ ": " ~ refusedReason);
        // The checks ran, on the restored desired generation...
        assert(commands.canFind(checks), variant);
        assert(commands.canFind(["/bin/sh", "-c", "restore"]), variant);
        // ...and nothing after them: no hook, no profile write, no activation,
        // no rollback.
        assert(!commands.any!(c => c.canFind(args.preSwitchHook)), variant);
        assert(!commands.any!(c => c.canFind(args.postSwitchHook)), variant);
        assert(!commands.any!(c => c.length && c[0] == "nix-env"), variant);
        assert(!commands.canFind([desired ~ "/activate"]), variant);
        assert(!commands.canFind([previous ~ "/activate"]), variant);
        assert(current == previous, variant);
        assert(manifestStatePath(stateDir, "failed", "deploy-darwin-checks-" ~ variant).exists,
            variant);

        auto events = readDeploymentEvents(eventLog);
        auto checkEvents = events
            .filter!(e => e["phase"].str == "switch"
                && e["command"]["name"].str == "nix-darwin activation checks")
            .array;
        assert(checkEvents.length == 1, variant);
        assert(checkEvents[0]["command"]["status"].str == "failed", variant);
        assert(checkEvents[0]["metadata"]["lifecycleStage"].str == "activation-checks", variant);
        assert(checkEvents[0]["metadata"]["reason"].str == wantReason, variant);
        assert(checkEvents[0]["error"]["code"].str == "activation_checks_refused", variant);
        assert(checkEvents[0]["error"]["retryable"].boolean is false, variant);
        auto completes = events.filter!(e => e["phase"].str == "complete").array;
        assert(completes.length == 1, variant);
        assert(completes[0]["command"]["status"].str == "failed", variant);
        assert(completes[0]["error"]["code"].str == "activation_checks_refused", variant);
        assert(completes[0]["error"]["retryable"].boolean is false, variant);
        assert(completes[0]["error"]["message"].str.canFind(wantReason), variant);
    }
}

@("test_deploy_apply_nix_darwin_runs_activation_checks_before_the_switch")
unittest
{
    import std.algorithm : countUntil;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestSigningRequest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-apply-darwin-checks-order");
    auto keyPath = base ~ ".ed25519";
    auto manifestPath = base ~ ".manifest.json";
    auto stateDir = base ~ ".state";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/88888888888888888888888888888888-darwin-system";
    auto previous = "/nix/store/77777777777777777777777777777777-darwin-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-darwin-checks-order",
        target: "m3",
        system: "aarch64-darwin",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    string current = previous;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command.length >= 5 && command[0] == "nix-env")
            current = command[$ - 1];
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, current ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployApplyArgs args;
    args.manifest = manifestPath;
    args.target = "m3";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = base ~ ".profile";
    args.generationCommand = "current-generation";
    args.restoreCommand = "restore";
    args.preSwitchHook = base ~ ".pre-switch";

    assert(deployApplyImpl(args, DeployApplyDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(current == desired);
    // restore < checks < pre-switch hook < profile write < activation
    auto at = (string[] c) => commands.countUntil(c);
    auto restore = at(["/bin/sh", "-c", "restore"]);
    auto checks = at(darwinActivationChecksCommand(desired));
    auto hook = at([args.preSwitchHook, desired, previous]);
    auto profile = at(["nix-env", "--profile", args.systemProfile, "--set", desired]);
    auto activate = at([desired ~ "/activate"]);
    assert(restore >= 0 && checks > restore && hook > checks && profile > hook
        && activate > profile, commands.to!string);
    assert(darwinActivationChecksCommand(desired)
        == ["env", "checkActivation=1", desired ~ "/activate"]);
}

@("test_deploy_apply_post_switch_restores_resources_on_success_and_failure")
unittest
{
    import std.algorithm : all, canFind, filter;
    import std.array : array;
    import std.file : rmdirRecurse;
    import std.json : JSONOptions;
    import mcl.utils.deploy_manifest : ManifestHealthCheck, ManifestSigningRequest,
        signManifest;
    import mcl.utils.deploy_state : manifestStatePath;
    import mcl.utils.deployment_events : readDeploymentEvents;

    auto base = uniqueDeployStateTestPath("deploy-apply-post-hook");
    auto keyPath = base ~ ".ed25519";
    auto scenarios = [
        "success",
        "profile-failure",
        "activation-failure",
        "health-failure-no-rollback",
        "health-rollback-profile-failure",
        "health-rollback-activation-failure",
    ];
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub"])
            if (path.exists) path.remove;
        foreach (scenario; scenarios)
        {
            foreach (suffix; [".manifest.json", ".events.jsonl"])
                if ((base ~ "." ~ scenario ~ suffix).exists)
                    (base ~ "." ~ scenario ~ suffix).remove;
            auto stateDir = base ~ "." ~ scenario ~ "-state";
            if (stateDir.exists) stateDir.rmdirRecurse;
        }
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/66666666666666666666666666666666-darwin-system;literal";
    auto previous = "/nix/store/55555555555555555555555555555555-darwin-system previous";
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    foreach (scenario; scenarios)
    {
        auto manifestPath = base ~ "." ~ scenario ~ ".manifest.json";
        auto eventLog = base ~ "." ~ scenario ~ ".events.jsonl";
        auto stateDir = base ~ "." ~ scenario ~ "-state";
        auto failProfileSet = scenario == "profile-failure";
        auto failActivation = scenario == "activation-failure";
        auto healthFailure = scenario.startsWith("health-");
        auto failRollbackProfile = scenario == "health-rollback-profile-failure";
        auto failRollbackActivation = scenario == "health-rollback-activation-failure";
        auto automaticRollback = failRollbackProfile || failRollbackActivation;
        ManifestHealthCheck[] healthChecks;
        if (healthFailure)
            healthChecks = [ManifestHealthCheck(
                name: "forced failure",
                target: "health-command",
                timeoutSeconds: 5,
            )];
        auto deploymentId = "deploy-post-hook-" ~ scenario;
        auto manifest = signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: deploymentId,
            target: "m3",
            system: "aarch64-darwin",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: 1,
            desiredSystemPath: desired,
            healthChecks: healthChecks,
            rollbackMode: automaticRollback ? "automatic" : "manual",
            rollbackMaxAttempts: automaticRollback ? 1 : 0,
            onHealthCheckFailure: automaticRollback ? "rollback" : "mark-failed",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
        manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

        string current = previous;
        string[][] commands;
        string[][] postCalls;
        ProcessResult fakeRun(string[] command)
        {
            commands ~= command.dup;
            if (command.length >= 5 && command[0] == "nix-env")
            {
                if (command[$ - 1] == desired && failProfileSet)
                    return ProcessResult(41, "", "profile update failed");
                if (command[$ - 1] == previous && failRollbackProfile)
                    return ProcessResult(51, "", "profile restoration failed");
                current = command[$ - 1];
            }
            if (command == [desired ~ "/activate"] && failActivation)
                return ProcessResult(42, "", "activation failed");
            if (command == [previous ~ "/activate"] && failRollbackActivation)
                return ProcessResult(52, "", "previous activation failed");
            if (command == ["timeout", "5", "sh", "-c", "health-command"])
                return ProcessResult(61, "", "health check failed");
            if (command.length > 0 && command[0] == "/hooks/post")
                postCalls ~= command.dup;
            return ProcessResult(0, "", "");
        }
        ProcessResult fakeQuery(string[] command)
        {
            if (command == ["/bin/sh", "-c", "current-generation"])
                return ProcessResult(0, current ~ "\n", "");
            return ProcessResult(0, "{}", "");
        }

        DeployApplyArgs args;
        args.manifest = manifestPath;
        args.target = "m3";
        args.trustedManifestPublicKey = publicKey;
        args.stateDir = stateDir;
        args.activationMode = DeploymentActivationMode.nixDarwin;
        args.systemProfile = base ~ ".profile";
        args.generationCommand = "current-generation";
        args.restoreCommand = "restore";
        args.postSwitchHook = "/hooks/post";
        args.eventLog = eventLog;

        auto expectSuccess = scenario == "success";
        assert(deployApplyImpl(args, DeployApplyDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
        )) == (expectSuccess ? 0 : 1));
        assert(postCalls.length == 1);
        auto expectedOutcome = expectSuccess ? "succeeded"
            : healthFailure ? "healthcheck-failed" : "switch-failed";
        assert(postCalls[0] == [args.postSwitchHook, desired, previous, expectedOutcome]);
        assert(commands[$ - 1] == postCalls[0]);

        auto stateCategory = expectSuccess ? "converged" : "failed";
        auto statePath = manifestStatePath(stateDir, stateCategory, deploymentId);
        assert(statePath.exists);
        assert(statePath.readText.parseJSON["currentState"].str
            == (expectSuccess ? "succeeded" : "failed"));

        auto events = readDeploymentEvents(eventLog);
        assert(events.length > 0);
        assert(events.all!(event => event["target"]["kind"].str == "darwin"));
        auto postEvents = events.filter!(event =>
            "metadata" in event.object
            && "lifecycleStage" in event["metadata"].object
            && event["metadata"]["lifecycleStage"].str == "post-switch").array;
        assert(postEvents.length == 1);
        assert(postEvents[0]["phase"].str == "switch");
        assert(postEvents[0]["command"]["status"].str == "succeeded");
        assert(postEvents[0]["command"]["argv"].array
            .map!(arg => arg.str).array == postCalls[0]);
        assert(postEvents[0]["metadata"]["outcome"].str == expectedOutcome);
        auto completeEvents = events.filter!(event => event["phase"].str == "complete").array;
        assert(completeEvents.length == 1);
        assert(completeEvents[0]["command"]["status"].str
            == (expectSuccess ? "succeeded" : "failed"));

        auto healthEvents = events.filter!(event => event["phase"].str == "healthcheck").array;
        assert(healthEvents.length == (healthFailure ? 1 : 0));
        if (healthFailure)
            assert(healthEvents[0]["command"]["status"].str == "failed");

        auto rollbackEvents = events.filter!(event => event["phase"].str == "rollback").array;
        auto expectsActivationRollback = failActivation;
        auto expectsHealthRollback = automaticRollback;
        assert(rollbackEvents.length == (expectsActivationRollback || expectsHealthRollback ? 1 : 0));
        if (expectsActivationRollback)
            assert(rollbackEvents[0]["command"]["status"].str == "succeeded");
        if (expectsHealthRollback)
        {
            assert(rollbackEvents[0]["command"]["status"].str == "failed");
            assert(rollbackEvents[0]["command"]["exitCode"].integer
                == (failRollbackProfile ? 51 : 52));
            assert(commands.canFind([
                "nix-env", "--profile", args.systemProfile, "--set", previous,
            ]));
            assert(commands.canFind([previous ~ "/activate"]));
        }
        if (scenario == "health-failure-no-rollback")
        {
            assert(!commands.canFind([
                "nix-env", "--profile", args.systemProfile, "--set", previous,
            ]));
            assert(!commands.canFind([previous ~ "/activate"]));
        }
    }
}
