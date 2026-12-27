module mcl.commands.deploy_agent;

import std.algorithm : canFind, filter, map, sort;
import std.array : array, join;
import std.conv : to;
import std.exception : enforce;
import std.file : SpanMode, dirEntries, exists, mkdir, mkdirRecurse,
    readText, remove, rmdirRecurse, tempDir, write;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.stdio : writeln;
import std.string : endsWith, splitLines, startsWith, strip;
import std.typecons : Nullable;
import std.uuid : randomUUID;

import argparse : Command, Description, EnvFallback, NamedArgument, Placeholder;

import mcl.commands.deploy_apply : DeploymentActivationMode, DeployApplyArgs,
    DeployApplyDependencies, HookFailurePolicy, LifecycleHookPolicyArgs,
    currentGeneration, deployApplyDeferredExitCode,
    deployApplyRebootRequiredExitCode, deployApplyManifestConflictExitCode, deployApplyImpl,
    ClosureRestoreBackoff, loadClosureRestoreBackoff, validateDurableManifest,
    deployApplyFullDiskAccessRefusedExitCode, FullDiskAccessRefusal,
    fullDiskAccessRefusalPath, loadFullDiskAccessRefusal,
    removeFullDiskAccessRefusal, writeFullDiskAccessRefusal;
import mcl.utils.deploy_manifest : manifestDeploymentId, manifestDesiredSystemPath,
    manifestSequence, manifestSystem, manifestTarget, verifyManifestSignature;
import mcl.utils.deploy_state : acquireDeployTargetStateLock,
    DurableManifestSnapshot, enforceDurableManifestSnapshotCurrent,
    ensureDeployStateDirs, loadDurableManifestSnapshot, loadIncompleteSwitchMarker,
    manifestStatePath, safeTargetName;
import mcl.utils.deployment_events : deploymentEventLogPathFromEnv, utcTimestamp;
import mcl.utils.process : ProcessResult, ProcessRunner, runProcessCapture;

version (unittest)
{
    import mcl.utils.deploy_state : uniqueDeployStateTestPath;
}

@(Command("deploy-agent")
    .Description("Target-side pull agent for signed desired-state manifests"))
struct DeployAgentArgs
{
    @(NamedArgument(["target"])
        .Placeholder("name")
        .Description("Expected deployment target name"))
    string target;

    @(NamedArgument(["manifest"])
        .Placeholder("PATH|URL")
        .Description("Signed desired-state manifest source; repeatable"))
    string[] manifests;

    @(NamedArgument(["manifest-dir"])
        .Placeholder("DIR")
        .Description("Directory containing signed desired-state manifests; repeatable"))
    string[] manifestDirs;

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
        .Description("nix-darwin system profile updated atomically before activation"))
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

    @(NamedArgument(["max-attempts"])
        .Placeholder("N")
        .Description("Maximum apply attempts for one deployment before marking it non-retryable"))
    ulong maxAttempts = 3;

    @(NamedArgument(["fetch-timeout-seconds"])
        .Placeholder("N")
        .Description("Timeout used when fetching HTTP(S) manifest sources"))
    ulong fetchTimeoutSeconds = 30;

    @(NamedArgument(["current-system-link"])
        .Placeholder("PATH")
        .Description("nix-darwin's link to the active generation, read to verify a rollback"))
    string currentSystemLink = "/run/current-system";

    @(NamedArgument(["clear-full-disk-access-refusal"])
        .Description("Operator command: remove this target's recorded Full Disk Access refusal "
            ~ "(after fixing the cause) so the next poll deploys it again, then exit"))
    bool clearFullDiskAccessRefusal;

    @(NamedArgument(["dry-run"])
        .Description("Verify and record state, but do not restore, switch, health-check, or rollback"))
    bool dryRun;

    @(NamedArgument(["restore-command"])
        .Placeholder("COMMAND")
        .Description("Override closure restore command for deterministic tests")
        .EnvFallback("MCL_DEPLOY_RESTORE_COMMAND"))
    string restoreCommand;

    @(NamedArgument(["netrc-file"])
        .Placeholder("PATH")
        .Description("netrc file the closure restore passes to Nix as `--option netrc-file`, when it exists")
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
            ~ "Detaching is the default and prevents this agent unit from deadlocking when the switch "
            ~ "restarts mcl-deploy-agent.service; disable only in environments without systemd."))
    bool noDetachSwitch;
}

struct DeployAgentDependencies
{
    ProcessRunner fetchProcess;
    ProcessRunner runProcess;
    ProcessRunner queryProcess;
    void delegate() afterDurableValidation;
    // Test seams forwarded to deploy-apply; null uses the wall clock and the
    // kernel boot id.
    long delegate() now;
    string delegate() bootId;
}

struct AgentCandidate
{
    string source;
    string bytes;
    JSONValue manifest;
}

export int deploy_agent(DeployAgentArgs args)
{
    return deployAgentImpl(args, DeployAgentDependencies(
        fetchProcess: (string[] command) => runProcessCapture(command),
        runProcess: (string[] command) => runProcessCapture(command, true),
        queryProcess: (string[] command) => runProcessCapture(command),
    ));
}

string agentStatusPath(string stateDir, string target)
{
    return stateDir.buildPath("agent-status", safeTargetName(target) ~ ".json");
}

Nullable!JSONValue loadAgentStatus(string stateDir, string target)
{
    auto path = agentStatusPath(stateDir, target);
    return path.exists ? Nullable!JSONValue(path.readText.parseJSON) : Nullable!JSONValue.init;
}

// The sequence in the last recorded agent status, or 0 when there is none or
// it cannot be read. Used where the agent records a failure that says nothing
// about which manifest the host is on, so that failure does not erase it.
ulong lastKnownSequence(string stateDir, string target)
{
    try
    {
        auto status = loadAgentStatus(stateDir, target);
        if (status.isNull || status.get.type != JSONType.object)
            return 0;
        auto sequence = "sequence" in status.get.object;
        return sequence is null || sequence.type != JSONType.integer || sequence.integer < 0
            ? 0
            : sequence.integer.to!ulong;
    }
    catch (Exception)
    {
        return 0;
    }
}

// Whether the saved agent status already records success for exactly this
// deployment and sequence. False when there is none or it cannot be read.
bool statusRecordsSuccess(string stateDir, string target, string deploymentId, ulong sequence)
{
    try
    {
        auto status = loadAgentStatus(stateDir, target);
        if (status.isNull || status.get.type != JSONType.object)
            return false;
        auto object = status.get.object;
        auto state = "currentState" in object;
        auto id = "deploymentId" in object;
        auto observed = "sequence" in object;
        return state !is null && state.type == JSONType.string && state.str == "succeeded"
            && id !is null && id.type == JSONType.string && id.str == deploymentId
            && observed !is null && observed.type == JSONType.integer
            && observed.integer >= 0 && observed.integer.to!ulong == sequence;
    }
    catch (Exception)
    {
        return false;
    }
}

ulong statusAttempts(
    Nullable!JSONValue status,
    string deploymentId,
    ulong sequence,
)
{
    if (status.isNull || status.get.type != JSONType.object)
        return 0;
    if (auto id = "deploymentId" in status.get.object)
        if (id.str != deploymentId)
            return 0;
    if (auto observedSequence = "sequence" in status.get.object)
        if (observedSequence.integer.to!ulong != sequence)
            return 0;
    if (auto attempts = "attempts" in status.get.object)
        return attempts.integer.to!ulong;
    return 0;
}

JSONValue agentStatusJson(
    string target,
    string deploymentId,
    ulong sequence,
    string state,
    ulong attempts,
    ulong maxAttempts,
    bool retryable,
    string message,
    string errorCode = "",
    string observedTarget = "",
    Nullable!ClosureRestoreBackoff restoreBackoff = Nullable!ClosureRestoreBackoff.init,
)
{
    JSONValue[string] status = [
        "target": JSONValue(target),
        "deploymentId": JSONValue(deploymentId),
        "sequence": JSONValue(cast(long) sequence),
        "currentState": JSONValue(state),
        "attempts": JSONValue(cast(long) attempts),
        "maxAttempts": JSONValue(cast(long) maxAttempts),
        "retryable": JSONValue(retryable),
        "updatedAt": JSONValue(utcTimestamp()),
        "message": JSONValue(message),
    ];
    if (errorCode != "")
        status["errorCode"] = JSONValue(errorCode);
    if (observedTarget != "")
        status["observedTarget"] = JSONValue(observedTarget);
    // Only a closure-restore backoff carries these: when the cache is tried
    // again (Unix seconds), the delay that chose it, and how many transient
    // restore failures in a row led here.
    if (!restoreBackoff.isNull)
    {
        status["retryAt"] = JSONValue(restoreBackoff.get.retryAt);
        status["backoffSeconds"] = JSONValue(restoreBackoff.get.backoffSeconds);
        status["restoreFailures"] = JSONValue(restoreBackoff.get.failures);
    }

    return JSONValue(status);
}

JSONValue writeAgentStatus(
    string stateDir,
    string target,
    string deploymentId,
    ulong sequence,
    string state,
    ulong attempts,
    ulong maxAttempts,
    bool retryable,
    string message,
    string errorCode = "",
    string observedTarget = "",
    Nullable!ClosureRestoreBackoff restoreBackoff = Nullable!ClosureRestoreBackoff.init,
)
{
    ensureDeployStateDirs(stateDir);
    auto status = agentStatusJson(
        target,
        deploymentId,
        sequence,
        state,
        attempts,
        maxAttempts,
        retryable,
        message,
        errorCode,
        observedTarget,
        restoreBackoff,
    );
    auto path = agentStatusPath(stateDir, target);
    if (path.dirName != "" && !path.dirName.exists)
        path.dirName.mkdirRecurse;
    path.write(status.toString(JSONOptions.doNotEscapeSlashes));
    return status;
}

string fullDiskAccessRefusedMessage(string reason)
{
    return "nix-darwin refused the activation for want of Full Disk Access (" ~ reason
        ~ "); it was rolled back, and is not retried until the desired generation changes "
        ~ "or an operator runs `mcl-devops deploy-agent --target <target> "
        ~ "--clear-full-disk-access-refusal` after fixing the cause.";
}

/// The operator command `mcl-devops deploy-agent --target T
/// --clear-full-disk-access-refusal [--state-dir D]` (pull-agent.md, "Full
/// Disk Access Refusals"): under the target's state lock, so it cannot race a
/// running poll, remove the recorded refusal and say what was removed. The
/// next poll deploys the desired generation again.
int clearFullDiskAccessRefusalCommand(DeployAgentArgs args)
{
    auto stateLock = acquireDeployTargetStateLock(args.stateDir, args.target);
    scope(exit) stateLock.release();
    auto refusal = loadFullDiskAccessRefusal(args.stateDir, args.target);
    auto path = fullDiskAccessRefusalPath(args.stateDir, args.target);
    auto existed = path.exists;
    removeFullDiskAccessRefusal(args.stateDir, args.target);
    JSONValue[string] result = [
        "target": JSONValue(args.target),
        "path": JSONValue(path),
        "cleared": JSONValue(existed),
    ];
    if (!refusal.isNull)
    {
        result["generation"] = JSONValue(refusal.get.generation);
        result["reason"] = JSONValue(refusal.get.reason);
    }
    writeln(JSONValue(result).toString(JSONOptions.doNotEscapeSlashes));
    return 0;
}

bool isUrlSource(string source)
{
    return source.startsWith("https://") || source.startsWith("http://");
}

bool isMissingHttpManifest(ProcessResult result)
{
    return result.exitCode == 22 && result.stderr.canFind("404");
}

Nullable!string readManifestSource(string source, ulong timeoutSeconds, ProcessRunner fetchRunner)
{
    if (!isUrlSource(source))
        return Nullable!string(source.readText);

    ProcessResult defaultFetch(string[] command) { return runProcessCapture(command); }
    auto runner = fetchRunner is null ? &defaultFetch : fetchRunner;
    auto result = runner([
        "curl",
        "-fsSL",
        "--connect-timeout",
        timeoutSeconds.to!string,
        "--max-time",
        timeoutSeconds.to!string,
        source,
    ]);
    if (!result.succeeded && isMissingHttpManifest(result))
        return Nullable!string.init;
    enforce(result.succeeded, "Manifest fetch failed for " ~ source ~ ": " ~ result.stderr.strip);
    return Nullable!string(result.stdout);
}

string[] manifestSources(DeployAgentArgs args)
{
    string[] sources = args.manifests;
    foreach (dir; args.manifestDirs)
    {
        enforce(dir.exists, "Manifest directory does not exist: " ~ dir);
        auto paths = dirEntries(dir, SpanMode.shallow)
            .filter!(entry => entry.isFile && entry.name.endsWith(".json"))
            .map!(entry => entry.name)
            .array
            .sort
            .array;
        sources ~= paths;
    }
    return sources;
}

AgentCandidate[] loadAgentCandidates(DeployAgentArgs args, ProcessRunner fetchRunner)
{
    AgentCandidate[] candidates;
    foreach (source; manifestSources(args))
    {
        auto content = readManifestSource(source, args.fetchTimeoutSeconds, fetchRunner);
        if (content.isNull)
            continue;
        candidates ~= AgentCandidate(
            source: source,
            bytes: content.get,
            manifest: content.get.parseJSON,
        );
    }
    return candidates;
}

AgentCandidate latestCandidate(AgentCandidate[] candidates)
{
    enforce(candidates.length > 0, "No desired-state manifests found.");
    auto sorted = candidates
        .sort!((a, b) => manifestSequence(a.manifest) < manifestSequence(b.manifest))
        .array;
    auto latest = sorted[$ - 1];
    foreach (candidate; sorted)
    {
        if (
            manifestSequence(candidate.manifest) == manifestSequence(latest.manifest)
            && candidate.bytes != latest.bytes
        )
            throw new Exception(
                "Ambiguous desired state: different signed manifests share sequence "
                ~ manifestSequence(latest.manifest).to!string
            );
    }
    return latest;
}

bool isConverged(string stateDir, JSONValue manifest)
{
    auto path = manifestStatePath(stateDir, "converged", manifestDeploymentId(manifest));
    if (!path.exists)
        return false;
    try
    {
        auto status = path.readText.parseJSON;
        return status["target"].str == manifestTarget(manifest)
            && status["deploymentId"].str == manifestDeploymentId(manifest)
            && status["sequence"].integer.to!ulong == manifestSequence(manifest)
            && status["desiredSystemPath"].str == manifestDesiredSystemPath(manifest)
            && status["currentState"].str == "succeeded";
    }
    catch (Exception)
    {
        return false;
    }
}

int deployAgentImpl(DeployAgentArgs args, DeployAgentDependencies deps)
{
    enforce(args.target != "", "--target is required.");
    if (args.clearFullDiskAccessRefusal)
        return clearFullDiskAccessRefusalCommand(args);
    enforce(args.trustedManifestPublicKey != "" || args.allowedSigners != "",
        "--trusted-manifest-public-key or --allowed-signers is required.");
    enforce(args.maxAttempts > 0, "--max-attempts must be greater than zero.");
    enforce(args.manifests.length > 0 || args.manifestDirs.length > 0,
        "At least one --manifest or --manifest-dir source is required.");

    // This internal lock is the correctness boundary for every agent entry
    // point, including direct CLI invocation without a service-wrapper flock.
    // Keep it through durable-state validation, all decisions, apply, and the
    // final agent status write.
    auto stateLock = acquireDeployTargetStateLock(args.stateDir, args.target);
    scope(exit) stateLock.release();
    auto eventLogPath = args.eventLog != "" ? args.eventLog : deploymentEventLogPathFromEnv();

    AgentCandidate[] candidates;
    try
    {
        candidates = loadAgentCandidates(args, deps.fetchProcess);
    }
    catch (Exception e)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, "",
            lastKnownSequence(args.stateDir, args.target), "failed", 0,
            args.maxAttempts, true, e.msg, "source_read_failed");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }

    if (candidates.length == 0)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, "", 0, "waiting", 0,
            args.maxAttempts, true, "No desired-state manifests found.");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    foreach (candidate; candidates)
    {
        auto observedTarget = manifestTarget(candidate.manifest);
        if (observedTarget != args.target)
        {
            auto status = writeAgentStatus(args.stateDir, args.target,
                manifestDeploymentId(candidate.manifest), manifestSequence(candidate.manifest),
                "non-retryable", 0, args.maxAttempts, false,
                "Manifest target does not match this agent target.", "wrong_target", observedTarget);
            writeln(status.toString(JSONOptions.doNotEscapeSlashes));
            return 1;
        }

        if (!candidate.manifest.verifyManifestSignature(args.trustedManifestPublicKey, args.allowedSigners))
        {
            auto status = writeAgentStatus(args.stateDir, args.target,
                manifestDeploymentId(candidate.manifest), manifestSequence(candidate.manifest),
                "non-retryable", 0, args.maxAttempts, false,
                "Manifest signature verification failed.", "invalid_signature");
            writeln(status.toString(JSONOptions.doNotEscapeSlashes));
            return 1;
        }
    }

    AgentCandidate selected;
    try
    {
        selected = latestCandidate(candidates);
    }
    catch (Exception e)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, "", 0, "non-retryable", 0,
            args.maxAttempts, false, e.msg, "ambiguous_sequence");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }

    auto manifest = selected.manifest;
    auto deploymentId = manifestDeploymentId(manifest);
    auto sequence = manifestSequence(manifest);
    // A convergence marker is evidence for one deployment identity, but the
    // durable targets/<target>.json record is authoritative for which identity
    // is still latest. It is allowed to affect high-water decisions only after
    // its complete signed payload has been validated with the same trust roots
    // as incoming manifests. Classify an older replay through deploy-apply's
    // supersession path before the convergence shortcut so old convergence
    // evidence cannot make a stale deployment appear current again.
    DurableManifestSnapshot durableLatest;
    try
    {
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
        enforceDurableManifestSnapshotCurrent(
            args.stateDir, args.target, durableLatest);
    }
    catch (Exception e)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "non-retryable", 0, args.maxAttempts, false,
            "Durable latest-target state is invalid; refusing deployment.",
            "invalid_durable_state");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }
    auto previousStatus = loadAgentStatus(args.stateDir, args.target);
    auto previousAttempts = statusAttempts(previousStatus, deploymentId, sequence);
    auto supersededByDurableLatest = durableLatest.present
        && manifestSequence(durableLatest.manifest) > sequence;
    auto conflictsWithDurableLatest = durableLatest.present
        && manifestSequence(durableLatest.manifest) == sequence
        && durableLatest.bytes != selected.bytes;
    auto isDurableLatest = durableLatest.present
        && manifestSequence(durableLatest.manifest) == sequence
        && durableLatest.bytes == selected.bytes;

    if (supersededByDurableLatest)
    {
        // The durable high-water decision is observable on stdout, but it must
        // not overwrite the newer deployment's status or any retry accounting.
        auto status = agentStatusJson(args.target, deploymentId, sequence,
            "superseded", previousAttempts, args.maxAttempts, false,
            "A newer deployment is already accepted for this target.",
            "deployment_superseded");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    if (conflictsWithDurableLatest)
    {
        // An equal sequence is a protocol identity: only the exact same signed
        // bytes may be retried. Never overwrite durable state or agent status
        // with a conflicting payload.
        auto status = agentStatusJson(args.target, deploymentId, sequence,
            "non-retryable", previousAttempts, args.maxAttempts, false,
            "A different signed manifest already owns this target sequence.",
            "manifest_sequence_conflict");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }

    if (isConverged(args.stateDir, manifest) && !durableLatest.present)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "non-retryable", previousAttempts, args.maxAttempts, false,
            "Convergence evidence has no durable latest-target identity; refusing shortcut.",
            "missing_durable_state");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }

    // Convergence evidence is not trusted while a switch into the desired
    // generation is recorded as started and unconfirmed: deploy-apply decides
    // whether the host is half-applied (it also discards a marker from an
    // earlier boot).
    auto switchMayBeIncomplete = args.activationMode == DeploymentActivationMode.nixos
        && !args.dryRun
        && !loadIncompleteSwitchMarker(args.stateDir, args.target).isNull;
    if (isDurableLatest && isConverged(args.stateDir, manifest) && !switchMayBeIncomplete)
    {
        // A replay over a status that already records this success stays a
        // byte-exact no-op. Any other saved status (a failure from an earlier
        // run, say) is replaced: the status file is what the host reports, so
        // it must not outlive a successful run. Still under the state lock
        // taken at the top of this function.
        auto status = statusRecordsSuccess(args.stateDir, args.target, deploymentId, sequence)
            ? agentStatusJson(args.target, deploymentId, sequence,
                "succeeded", previousAttempts, args.maxAttempts, false,
                "Deployment already converged.")
            : writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
                "succeeded", previousAttempts, args.maxAttempts, false,
                "Deployment already converged.");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    auto recoveryOnlyAtExhaustedBudget = previousAttempts >= args.maxAttempts;
    if (recoveryOnlyAtExhaustedBudget)
    {
        // Retry budget bounds restore/switch transactions, but it must never
        // strand host lifecycle recovery after a transaction selected the
        // desired generation and its cleanup failed. This authenticated,
        // lock-held, read-only preflight permits only the exact-current path
        // below; a non-current generation remains exhausted without reaching
        // deploy-apply or any mutation surface.
        DeployApplyArgs generationArgs;
        generationArgs.activationMode = args.activationMode;
        generationArgs.systemProfile = args.systemProfile;
        generationArgs.generationCommand = args.generationCommand;
        auto generation = currentGeneration(generationArgs, deps.queryProcess);
        if (!generation.succeeded
            || generation.stdout.strip != manifestDesiredSystemPath(manifest))
        {
            auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
                "non-retryable", previousAttempts, args.maxAttempts, false,
                "Retry budget exhausted for this deployment.", "retry_budget_exhausted");
            writeln(status.toString(JSONOptions.doNotEscapeSlashes));
            return 1;
        }
    }

    // THE FULL DISK ACCESS BACK-OFF (pull-agent.md, "Full Disk Access
    // Refusals"): a nix-darwin generation whose activation was refused for want
    // of Full Disk Access (and verifiably rolled back) is not restored, hooked
    // or activated again while it is still the desired one. A host that
    // reached it some other way (an operator's switch at the Mac) is let
    // through to deploy-apply's already-current path.
    if (args.activationMode == DeploymentActivationMode.nixDarwin && !args.dryRun)
    {
        auto refused = loadFullDiskAccessRefusal(args.stateDir, args.target);
        if (!refused.isNull)
        {
            DeployApplyArgs generationArgs;
            generationArgs.activationMode = args.activationMode;
            generationArgs.systemProfile = args.systemProfile;
            generationArgs.generationCommand = args.generationCommand;
            auto desiredPath = manifestDesiredSystemPath(manifest);
            auto generation = currentGeneration(generationArgs, deps.queryProcess);
            auto alreadySelected = generation.succeeded
                && generation.stdout.strip == desiredPath;
            if (refused.get.generation == desiredPath && !alreadySelected)
            {
                auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
                    "non-retryable", previousAttempts, args.maxAttempts, false,
                    fullDiskAccessRefusedMessage(refused.get.reason),
                    "needs_full_disk_access");
                writeln(status.toString(JSONOptions.doNotEscapeSlashes));
                return 1;
            }
            removeFullDiskAccessRefusal(args.stateDir, args.target);
        }
    }

    auto temp = tempDir.buildPath("mcl-deploy-agent-" ~ randomUUID.toString);
    temp.mkdir;
    auto manifestPath = temp.buildPath("manifest.json");
    scope(exit) if (temp.exists) temp.rmdirRecurse;
    manifestPath.write(selected.bytes);

    DeployApplyArgs applyArgs;
    applyArgs.manifest = manifestPath;
    applyArgs.target = args.target;
    applyArgs.trustedManifestPublicKey = args.trustedManifestPublicKey;
    applyArgs.allowedSigners = args.allowedSigners;
    applyArgs.stateDir = args.stateDir;
    applyArgs.activationMode = args.activationMode;
    applyArgs.systemProfile = args.systemProfile;
    applyArgs.currentSystemLink = args.currentSystemLink;
    applyArgs.preSwitchHook = args.preSwitchHook;
    applyArgs.postSwitchHook = args.postSwitchHook;
    applyArgs.alreadyCurrentRecoveryHook = args.alreadyCurrentRecoveryHook;
    applyArgs.preSwitchHookTimeoutSeconds = args.preSwitchHookTimeoutSeconds;
    applyArgs.preSwitchHookFailure = args.preSwitchHookFailure;
    applyArgs.postSwitchHookTimeoutSeconds = args.postSwitchHookTimeoutSeconds;
    applyArgs.incompleteSwitchBackoffSeconds = args.incompleteSwitchBackoffSeconds;
    applyArgs.eventLog = eventLogPath;
    applyArgs.dryRun = args.dryRun;
    applyArgs.restoreCommand = args.restoreCommand;
    applyArgs.netrcFile = args.netrcFile;
    applyArgs.switchCommand = args.switchCommand;
    applyArgs.rollbackCommand = args.rollbackCommand;
    applyArgs.generationCommand = args.generationCommand;
    applyArgs.noDetachSwitch = args.noDetachSwitch;
    applyArgs.transport = "pull-agent";
    applyArgs.controller = "mcl-deploy-agent";

    bool alreadyCurrent;
    bool incompleteSwitch;
    bool incompleteSwitchBackoff;
    bool retryableRestoreBackoff;
    string fullDiskAccessRefusal;
    auto result = deployApplyImpl(applyArgs, DeployApplyDependencies(
        runProcess: deps.runProcess,
        queryProcess: deps.queryProcess,
        stateLock: stateLock,
        durableLatest: durableLatest,
        durableLatestBound: true,
        retryIdempotentManifest: true,
        requireAlreadyCurrent: recoveryOnlyAtExhaustedBudget,
        backOffRetryableRestore: true,
        onAlreadyCurrent: { alreadyCurrent = true; },
        onIncompleteSwitch: { incompleteSwitch = true; },
        onIncompleteSwitchBackoff: { incompleteSwitchBackoff = true; },
        onRetryableRestoreBackoff: { retryableRestoreBackoff = true; },
        onFullDiskAccessRefused: (string reason) { fullDiskAccessRefusal = reason; },
        now: deps.now,
        bootId: deps.bootId,
    ));

    if (result == deployApplyFullDiskAccessRefusedExitCode)
    {
        // deploy-apply returns this only after the rollback was verified, so
        // the host runs its previous generation. Retrying cannot succeed until
        // an operator fixes the cause, so no attempt is spent and the refusal
        // is recorded for later polls to back off (see above).
        import std.datetime.systime : Clock;

        writeFullDiskAccessRefusal(args.stateDir, args.target, FullDiskAccessRefusal(
            generation: manifestDesiredSystemPath(manifest),
            reason: fullDiskAccessRefusal,
            refusedAt: deps.now !is null ? deps.now() : Clock.currTime.toUnixTime,
        ));
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "non-retryable", previousAttempts, args.maxAttempts, false,
            fullDiskAccessRefusedMessage(fullDiskAccessRefusal),
            "needs_full_disk_access");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }
    if (result == 0)
        removeFullDiskAccessRefusal(args.stateDir, args.target);

    if (result == deployApplyDeferredExitCode && incompleteSwitchBackoff)
    {
        // Retryable and not a consumed attempt, but not quiet either: the
        // status says the host is half-applied, and deploy-apply emitted a
        // failed `switch_incomplete` event for this run.
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "deferred", previousAttempts, args.maxAttempts, true,
            "The desired generation is selected but its last switch did not complete; "
                ~ "the switch retry is backing off.",
            "switch_incomplete_backoff");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    if (result == deployApplyDeferredExitCode && retryableRestoreBackoff)
    {
        // Same shape as an incomplete-switch backoff: deferred and retryable,
        // and not an attempt. The budget stays for real deploy failures. The
        // deadline is the one deploy-apply stored: minutes, doubling per
        // consecutive transient failure up to an hour, plus jitter.
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "deferred", previousAttempts, args.maxAttempts, true,
            "Closure restore failed with a transient cache error; the retry is backing off.",
            "cache_restore_backoff",
            "",
            loadClosureRestoreBackoff(args.stateDir, args.target));
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    if (result == deployApplyDeferredExitCode)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "deferred", previousAttempts, args.maxAttempts, true,
            "Deployment readiness conditions are not met; retry budget was not consumed.",
            "deployment_deferred");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    // The generation is installed as the boot default and only a reboot can
    // activate it (deploy-apply's switch-inhibitor fallback). Like a readiness
    // deferral this is not a failed attempt: it must not exhaust the retry
    // budget while the host waits for a convenient reboot, and after the
    // reboot the next run finds the generation already current and converges.
    if (result == deployApplyRebootRequiredExitCode)
    {
        auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
            "reboot-required", previousAttempts, args.maxAttempts, true,
            "The desired generation is the boot default and takes effect at the next reboot "
                ~ "(a switch inhibitor changed); retry budget was not consumed.",
            "reboot_required");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 0;
    }

    if (result == deployApplyManifestConflictExitCode)
    {
        auto status = agentStatusJson(args.target, deploymentId, sequence,
            "non-retryable", previousAttempts, args.maxAttempts, false,
            "A different signed manifest already owns this target sequence.",
            "manifest_sequence_conflict");
        writeln(status.toString(JSONOptions.doNotEscapeSlashes));
        return 1;
    }

    // `attempts` measures deployment transactions, not accepted manifest
    // identities. A desired generation that was already selected performed no
    // restore, lifecycle hook, activation, health check, or rollback, so it
    // succeeds without consuming the retry budget. This is distinct from a
    // readiness deferral above: the no-op is converged and non-retryable.
    auto attempts = previousAttempts
        + (alreadyCurrent || recoveryOnlyAtExhaustedBudget ? 0 : 1);
    auto succeeded = result == 0;
    auto exhausted = !succeeded && !alreadyCurrent
        && (recoveryOnlyAtExhaustedBudget || attempts >= args.maxAttempts);
    auto status = writeAgentStatus(args.stateDir, args.target, deploymentId, sequence,
        succeeded ? "succeeded" : exhausted ? "non-retryable" : "failed",
        attempts,
        args.maxAttempts,
        !succeeded && !exhausted,
        succeeded ? alreadyCurrent
            ? "Desired system generation was already current."
            : incompleteSwitch
                ? "Deployment converged; the incomplete switch was re-run to completion."
            : "Deployment converged."
            : alreadyCurrent
                ? "Already-current lifecycle recovery failed; retry remains available."
            : incompleteSwitch && exhausted
                ? "Retry budget exhausted; the desired generation is selected but its switch "
                    ~ "never completed (host is half-applied)."
            : exhausted ? "Retry budget exhausted for this deployment."
            : incompleteSwitch
                ? "Re-running the incomplete switch failed; retry remains available."
            : "Deployment apply failed; retry remains available.",
        succeeded ? "" : alreadyCurrent ? "already_current_recovery_failed"
            : incompleteSwitch && exhausted ? "switch_incomplete_retry_budget_exhausted"
            : exhausted ? "retry_budget_exhausted"
            : incompleteSwitch ? "switch_incomplete" : "apply_failed");
    writeln(status.toString(JSONOptions.doNotEscapeSlashes));
    return result;
}

@("test_deploy_agent_reports_superseded_without_consuming_retry_budget")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;
    import mcl.utils.deploy_state : targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-agent-superseded");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    JSONValue signedManifest(string id, ulong sequence, string storeHash)
    {
        return signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: id,
            target: "target",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: sequence,
            desiredSystemPath: "/nix/store/" ~ storeHash ~ "-system",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    }

    auto sequence11 = signedManifest("stable-deployment-id", 11,
        "11111111111111111111111111111111");
    manifestPath.write(sequence11.toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.maxAttempts = 1;
    args.dryRun = true;

    uint mutations;
    ProcessResult fatalRun(string[] command)
    {
        mutations++;
        return ProcessResult(99, "", "unexpected mutating command");
    }
    ProcessResult fakeQuery(string[] command)
    {
        return ProcessResult(0, "{}", "");
    }

    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);
    auto sequence11Converged = manifestStatePath(
        stateDir, "converged", "stable-deployment-id").readText;
    auto sequence11Events = eventLog.readText;

    // Replaying the durable latest converged identity is still an idempotent
    // convergence shortcut: no apply event or mutation is added.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);
    auto sameLatestStatus = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(sameLatestStatus["deploymentId"].str == "stable-deployment-id");
    assert(sameLatestStatus["sequence"].integer == 11);
    assert(sameLatestStatus["currentState"].str == "succeeded");
    assert(sameLatestStatus["attempts"].integer == 1);
    assert(eventLog.readText == sequence11Events);
    assert(mutations == 0);

    // Convergence evidence alone is insufficient: a missing or corrupt
    // durable latest-target record fails closed without apply/event mutation.
    auto sequence11Target = targetLatestPath(stateDir, "target").readText;
    targetLatestPath(stateDir, "target").remove;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 1);
    auto missingStatus = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(missingStatus["currentState"].str == "non-retryable");
    assert(missingStatus["attempts"].integer == 1);
    assert(missingStatus["errorCode"].str == "missing_durable_state");
    assert(eventLog.readText == sequence11Events);
    assert(mutations == 0);

    targetLatestPath(stateDir, "target").write("{not-json");
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 1);
    auto corruptStatus = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(corruptStatus["currentState"].str == "non-retryable");
    assert(corruptStatus["attempts"].integer == 0);
    assert(corruptStatus["errorCode"].str == "invalid_durable_state");
    assert(eventLog.readText == sequence11Events);
    assert(mutations == 0);
    targetLatestPath(stateDir, "target").write(sequence11Target);

    auto sequence12 = signedManifest("stable-deployment-id", 12,
        "22222222222222222222222222222222");
    manifestPath.write(sequence12.toString(JSONOptions.doNotEscapeSlashes));
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);
    auto desiredBefore = manifestStatePath(
        stateDir, "desired", "stable-deployment-id").readText;
    auto currentBefore = manifestStatePath(
        stateDir, "current", "stable-deployment-id").readText;
    auto convergedBefore = manifestStatePath(
        stateDir, "converged", "stable-deployment-id").readText;
    auto supersededBefore = manifestStatePath(
        stateDir, "superseded", "stable-deployment-id").readText;
    auto targetBefore = targetLatestPath(stateDir, "target").readText;
    auto statusBefore = agentStatusPath(stateDir, "target").readText;
    auto eventsBefore = eventLog.readText;

    // Exact-byte equality is a convergence no-op, including status/events.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(agentStatusPath(stateDir, "target").readText == statusBefore);
    assert(eventLog.readText == eventsBefore);

    // Sequence 11 has the same deploymentId and historical convergence
    // evidence, but sequence 12 is durably latest. The replay must be
    // superseded without consuming attempts or mutating any durable surface.
    manifestPath.write(sequence11.toString(JSONOptions.doNotEscapeSlashes));
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);

    assert(agentStatusPath(stateDir, "target").readText == statusBefore);
    assert(targetLatestPath(stateDir, "target").readText == targetBefore);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedBefore);
    assert(manifestStatePath(stateDir, "superseded", "stable-deployment-id").readText
        == supersededBefore);
    assert(convergedBefore != sequence11Converged);
    assert(mutations == 0);
    assert(eventLog.readText == eventsBefore);

    // Same ID and sequence with another valid signed payload is a collision.
    auto sequence12Conflict = signedManifest("stable-deployment-id", 12,
        "abababababababababababababababab");
    manifestPath.write(sequence12Conflict.toString(JSONOptions.doNotEscapeSlashes));
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 1);
    assert(agentStatusPath(stateDir, "target").readText == statusBefore);
    assert(targetLatestPath(stateDir, "target").readText == targetBefore);
    assert(manifestStatePath(stateDir, "desired", "stable-deployment-id").readText
        == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "stable-deployment-id").readText
        == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id").readText
        == convergedBefore);
    assert(manifestStatePath(stateDir, "superseded", "stable-deployment-id").readText
        == supersededBefore);
    assert(eventLog.readText == eventsBefore);
    assert(mutations == 0);

    // A higher sequence may reuse the deploymentId and starts a fresh retry
    // budget instead of inheriting the previous sequence's attempt count.
    auto sequence13 = signedManifest("stable-deployment-id", 13,
        "13131313131313131313131313131313");
    manifestPath.write(sequence13.toString(JSONOptions.doNotEscapeSlashes));
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fatalRun,
        queryProcess: &fakeQuery,
    )) == 0);
    auto sequence13Status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(sequence13Status["deploymentId"].str == "stable-deployment-id");
    assert(sequence13Status["sequence"].integer == 13);
    assert(sequence13Status["currentState"].str == "succeeded");
    assert(sequence13Status["attempts"].integer == 1);
    assert(manifestSequence(
        targetLatestPath(stateDir, "target").readText.parseJSON) == 13);
    assert(manifestStatePath(stateDir, "converged", "stable-deployment-id")
        .readText.parseJSON["sequence"].integer == 13);
    assert(mutations == 0);
}

@("test_deploy_agent_rejects_invalid_durable_latest_state_without_applying")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;
    import mcl.utils.deploy_state : targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-agent-invalid-durable");
    auto keyPath = base ~ ".ed25519";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub"])
            if (path.exists) path.remove;
        foreach (variant; [
            "parse-invalid",
            "wrong-types",
            "missing-fields",
            "wrong-target",
            "tampered-sequence",
            "tampered-signature",
        ])
        {
            auto root = base ~ "." ~ variant;
            foreach (suffix; [".manifest.json", ".events.jsonl"])
                if ((root ~ suffix).exists) (root ~ suffix).remove;
            if ((root ~ ".state").exists) (root ~ ".state").rmdirRecurse;
        }
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    JSONValue signedManifest(string id, string target, ulong sequence, string storeHash)
    {
        return signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: id,
            target: target,
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: sequence,
            desiredSystemPath: "/nix/store/" ~ storeHash ~ "-system",
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    }

    auto sequence11 = signedManifest("deploy-11", "target", 11,
        "11111111111111111111111111111111");
    auto sequence12 = signedManifest("deploy-12", "target", 12,
        "22222222222222222222222222222222");
    auto otherTarget = signedManifest("deploy-other", "other-target", 999,
        "99999999999999999999999999999999");

    foreach (variant; [
        "parse-invalid",
        "wrong-types",
        "missing-fields",
        "wrong-target",
        "tampered-sequence",
        "tampered-signature",
    ])
    {
        auto root = base ~ "." ~ variant;
        auto stateDir = root ~ ".state";
        auto manifestPath = root ~ ".manifest.json";
        auto eventLog = root ~ ".events.jsonl";
        manifestPath.write(sequence11.toString(JSONOptions.doNotEscapeSlashes));

        DeployAgentArgs args;
        args.target = "target";
        args.manifests = [manifestPath];
        args.trustedManifestPublicKey = publicKey;
        args.stateDir = stateDir;
        args.eventLog = eventLog;
        args.maxAttempts = 3;
        args.dryRun = true;

        uint mutations;
        ProcessResult fatalRun(string[] command)
        {
            mutations++;
            return ProcessResult(99, "", "unexpected mutating command");
        }
        ProcessResult fakeQuery(string[] command)
        {
            return ProcessResult(0, "{}", "");
        }

        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fatalRun,
            queryProcess: &fakeQuery,
        )) == 0);
        assert(mutations == 0);

        auto targetBefore = targetLatestPath(stateDir, "target").readText;
        auto desiredBefore = manifestStatePath(stateDir, "desired", "deploy-11").readText;
        auto currentBefore = manifestStatePath(stateDir, "current", "deploy-11").readText;
        auto convergedBefore = manifestStatePath(stateDir, "converged", "deploy-11").readText;
        auto eventsBefore = eventLog.readText;

        switch (variant)
        {
            case "parse-invalid":
                targetLatestPath(stateDir, "target").write("{not-json");
                break;
            case "wrong-types":
                targetLatestPath(stateDir, "target").write(
                    `{"deploymentId":42,"sequence":"bad","target":{"name":"target"}}`);
                break;
            case "missing-fields":
                targetLatestPath(stateDir, "target").write(`{}`);
                break;
            case "wrong-target":
                targetLatestPath(stateDir, "target").write(
                    otherTarget.toString(JSONOptions.doNotEscapeSlashes));
                break;
            case "tampered-sequence":
                auto tampered = targetBefore.parseJSON;
                tampered.object["sequence"] = JSONValue(999);
                targetLatestPath(stateDir, "target").write(
                    tampered.toString(JSONOptions.doNotEscapeSlashes));
                break;
            case "tampered-signature":
                auto tampered = targetBefore.parseJSON;
                auto signature = tampered["manifestSignature"];
                signature.object["signature"] = JSONValue("not-an-openssh-signature");
                tampered.object["manifestSignature"] = signature;
                targetLatestPath(stateDir, "target").write(
                    tampered.toString(JSONOptions.doNotEscapeSlashes));
                break;
            default:
                assert(false, "Unhandled durable-state fixture: " ~ variant);
        }

        manifestPath.write(sequence12.toString(JSONOptions.doNotEscapeSlashes));
        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fatalRun,
            queryProcess: &fakeQuery,
        )) == 1);

        auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
        assert(status["deploymentId"].str == "deploy-12");
        assert(status["sequence"].integer == 12);
        assert(status["currentState"].str == "non-retryable");
        assert(status["attempts"].integer == 0);
        assert(status["maxAttempts"].integer == 3);
        assert(status["retryable"].boolean is false);
        assert(status["errorCode"].str == "invalid_durable_state");
        assert(eventLog.readText == eventsBefore);
        assert(manifestStatePath(stateDir, "desired", "deploy-11").readText == desiredBefore);
        assert(manifestStatePath(stateDir, "current", "deploy-11").readText == currentBefore);
        assert(manifestStatePath(stateDir, "converged", "deploy-11").readText
            == convergedBefore);
        assert(!manifestStatePath(stateDir, "desired", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "current", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "converged", "deploy-12").exists);
        assert(!manifestStatePath(stateDir, "superseded", "deploy-12").exists);
        assert(mutations == 0);

        // Restoring the last authentic durable record must let the same later
        // signed candidate proceed. A forged high-water sequence can never
        // permanently suppress a legitimate deployment.
        targetLatestPath(stateDir, "target").write(targetBefore);
        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fatalRun,
            queryProcess: &fakeQuery,
        )) == 0);
        auto recoveredStatus = agentStatusPath(stateDir, "target").readText.parseJSON;
        assert(recoveredStatus["deploymentId"].str == "deploy-12");
        assert(recoveredStatus["sequence"].integer == 12);
        assert(recoveredStatus["currentState"].str == "succeeded");
        assert(recoveredStatus["attempts"].integer == 1);
        auto latest = targetLatestPath(stateDir, "target").readText.parseJSON;
        assert(manifestDeploymentId(latest) == "deploy-12");
        assert(latest.verifyManifestSignature(publicKey, ""));
        assert(mutations == 0);
    }
}

@("test_deploy_agent_binds_verified_durable_bytes_before_state_or_apply")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;
    import mcl.utils.deploy_state : targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-agent-bind-durable");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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

    auto oldManifest = signedManifest("deploy-11", 11,
        "11111111111111111111111111111111");
    auto newManifest = signedManifest("deploy-12", 12,
        "22222222222222222222222222222222");
    manifestPath.write(oldManifest.toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.maxAttempts = 3;
    args.dryRun = true;

    uint mutations;
    uint queries;
    // These dependency runners are poison counters, not state mocks: the test
    // uses real files and OpenSSH signatures and must fail before apply/query.
    ProcessResult poisonMutation(string[] command)
    {
        mutations++;
        return ProcessResult(99, "", "unexpected mutation");
    }
    ProcessResult countedQuery(string[] command)
    {
        queries++;
        return ProcessResult(1, "", "closure metadata unavailable");
    }

    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &countedQuery,
    )) == 0);
    auto authenticTarget = targetLatestPath(stateDir, "target").readText;
    auto desiredBefore = manifestStatePath(stateDir, "desired", "deploy-11").readText;
    auto currentBefore = manifestStatePath(stateDir, "current", "deploy-11").readText;
    auto convergedBefore = manifestStatePath(stateDir, "converged", "deploy-11").readText;
    auto eventsBefore = eventLog.readText;
    auto queriesBefore = queries;

    auto forged = authenticTarget.parseJSON;
    forged.object["sequence"] = JSONValue(999);
    auto forgedBytes = forged.toString(JSONOptions.doNotEscapeSlashes);
    manifestPath.write(newManifest.toString(JSONOptions.doNotEscapeSlashes));

    bool seamCalled;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &countedQuery,
        afterDurableValidation: {
            seamCalled = true;
            targetLatestPath(stateDir, "target").write(forgedBytes);
        },
    )) == 1);

    assert(seamCalled);
    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["deploymentId"].str == "deploy-12");
    assert(status["sequence"].integer == 12);
    assert(status["currentState"].str == "non-retryable");
    assert(status["attempts"].integer == 0);
    assert(status["errorCode"].str == "invalid_durable_state");
    assert(targetLatestPath(stateDir, "target").readText == forgedBytes);
    assert(manifestStatePath(stateDir, "desired", "deploy-11").readText == desiredBefore);
    assert(manifestStatePath(stateDir, "current", "deploy-11").readText == currentBefore);
    assert(manifestStatePath(stateDir, "converged", "deploy-11").readText
        == convergedBefore);
    assert(!manifestStatePath(stateDir, "desired", "deploy-12").exists);
    assert(!manifestStatePath(stateDir, "current", "deploy-12").exists);
    assert(!manifestStatePath(stateDir, "converged", "deploy-12").exists);
    assert(!manifestStatePath(stateDir, "superseded", "deploy-12").exists);
    assert(eventLog.readText == eventsBefore);
    assert(queries == queriesBefore);
    assert(mutations == 0);

    targetLatestPath(stateDir, "target").write(authenticTarget);
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &countedQuery,
    )) == 0);
    auto recovered = targetLatestPath(stateDir, "target").readText.parseJSON;
    assert(manifestDeploymentId(recovered) == "deploy-12");
    assert(recovered.verifyManifestSignature(publicKey, ""));
}

@("test_deploy_agent_filters_to_latest_signed_target")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-latest");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestDir = base ~ ".manifests";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub"])
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
        if (manifestDir.exists) manifestDir.rmdirRecurse;
    }
    manifestDir.mkdirRecurse;

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto publicKey = (keyPath ~ ".pub").readText.strip;

    auto oldManifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-41",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 41,
        desiredSystemPath: "/nix/store/11111111111111111111111111111111-system-old",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    auto newManifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-42",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234568",
        sequence: 42,
        desiredSystemPath: "/nix/store/22222222222222222222222222222222-system-new",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestDir.buildPath("old.json").write(oldManifest.toString(JSONOptions.doNotEscapeSlashes));
    manifestDir.buildPath("new.json").write(newManifest.toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifestDirs = [manifestDir];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.dryRun = true;

    assert(deployAgentImpl(args, DeployAgentDependencies(
        queryProcess: (string[] command) => ProcessResult(0, "{}", ""),
    )) == 0);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["deploymentId"].str == "deploy-42");
    assert(status["sequence"].integer == 42);
    assert(status["currentState"].str == "succeeded");
    assert(manifestStatePath(stateDir, "converged", "deploy-42").exists);
    assert(!manifestStatePath(stateDir, "converged", "deploy-41").exists);
}

@("test_deploy_agent_rejects_wrong_target")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-wrong-target");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto publicKey = (keyPath ~ ".pub").readText.strip;
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-1",
        target: "other-target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: "/nix/store/11111111111111111111111111111111-system",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;

    assert(deployAgentImpl(args, DeployAgentDependencies(
        queryProcess: (string[] command) => ProcessResult(0, "{}", ""),
    )) == 1);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "non-retryable");
    assert(status["errorCode"].str == "wrong_target");
    assert(status["observedTarget"].str == "other-target");
}

@("test_deploy_agent_waits_when_http_manifest_is_missing")
unittest
{
    auto stateDir = uniqueDeployStateTestPath("deploy-agent-missing-http");
    scope(exit) if (stateDir.exists) stateDir.rmdirRecurse;

    ProcessResult missingFetch(string[] command)
    {
        assert(command.canFind("curl"));
        return ProcessResult(22, "", "curl: (22) The requested URL returned error: 404");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = ["https://cache.example.test/mcl-deployments/target/latest.json"];
    args.trustedManifestPublicKey = "ssh-ed25519 test-key";
    args.stateDir = stateDir;

    assert(deployAgentImpl(args, DeployAgentDependencies(
        fetchProcess: &missingFetch,
    )) == 0);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["target"].str == "target");
    assert(status["currentState"].str == "waiting");
    assert(status["retryable"].boolean is true);
    assert(status["message"].str == "No desired-state manifests found.");
    assert(("errorCode" in status.object) is null);
}

@("test_deploy_agent_fails_on_non_missing_http_fetch_error")
unittest
{
    auto stateDir = uniqueDeployStateTestPath("deploy-agent-http-error");
    scope(exit) if (stateDir.exists) stateDir.rmdirRecurse;

    ProcessResult failingFetch(string[] command)
    {
        assert(command.canFind("curl"));
        return ProcessResult(22, "", "curl: (22) The requested URL returned error: 503");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = ["https://cache.example.test/mcl-deployments/target/latest.json"];
    args.trustedManifestPublicKey = "ssh-ed25519 test-key";
    args.stateDir = stateDir;

    assert(deployAgentImpl(args, DeployAgentDependencies(
        fetchProcess: &failingFetch,
    )) == 1);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["target"].str == "target");
    assert(status["currentState"].str == "failed");
    assert(status["retryable"].boolean is true);
    assert(status["errorCode"].str == "source_read_failed");
}

@("test_deploy_agent_converged_shortcut_persists_succeeded_over_stale_failure")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-converged-persists");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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

    manifestPath.write(signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "stable-deployment-id",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 11,
        desiredSystemPath: "/nix/store/11111111111111111111111111111111-system",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"))
        .toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.maxAttempts = 1;
    args.dryRun = true;

    uint mutations;
    ProcessResult fatalRun(string[] command)
    {
        mutations++;
        return ProcessResult(99, "", "unexpected mutating command");
    }
    ProcessResult fakeQuery(string[] command)
    {
        return ProcessResult(0, "{}", "");
    }
    auto deps = DeployAgentDependencies(runProcess: &fatalRun, queryProcess: &fakeQuery);

    assert(deployAgentImpl(args, deps) == 0);
    auto convergedEvents = eventLog.readText;

    // A transient source-read failure between converged runs leaves this
    // record behind (the shape of the failure path before it kept the last
    // known sequence).
    writeAgentStatus(stateDir, "target", "", 0, "failed", 0, args.maxAttempts, true,
        "manifest fetch timed out", "source_read_failed");

    // The next run takes the converged shortcut. The status it reports must
    // also be the status on disk, or the stale failure outlives every
    // successful run until the next real deployment.
    assert(deployAgentImpl(args, deps) == 0);
    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "succeeded", status.toString);
    assert(status["deploymentId"].str == "stable-deployment-id");
    assert(status["sequence"].integer == 11);
    assert(status["retryable"].boolean is false);
    assert("errorCode" !in status.object);
    assert(eventLog.readText == convergedEvents);
    assert(mutations == 0);

    // Once the success is on disk, a further replay is a byte-exact no-op again.
    auto repairedStatus = agentStatusPath(stateDir, "target").readText;
    assert(deployAgentImpl(args, deps) == 0);
    assert(agentStatusPath(stateDir, "target").readText == repairedStatus);
    assert(eventLog.readText == convergedEvents);
    assert(mutations == 0);
}

@("test_deploy_agent_source_read_failure_keeps_last_known_sequence")
unittest
{
    auto stateDir = uniqueDeployStateTestPath("deploy-agent-source-read-sequence");
    scope(exit) if (stateDir.exists) stateDir.rmdirRecurse;

    writeAgentStatus(stateDir, "target", "stable-deployment-id", 11, "succeeded", 0, 3,
        false, "Deployment already converged.");

    ProcessResult failingFetch(string[] command)
    {
        return ProcessResult(28, "", "curl: (28) Operation timed out");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = ["https://cache.example.test/mcl-deployments/target/latest.json"];
    args.trustedManifestPublicKey = "ssh-ed25519 test-key";
    args.stateDir = stateDir;
    args.maxAttempts = 3;

    assert(deployAgentImpl(args, DeployAgentDependencies(
        fetchProcess: &failingFetch,
    )) == 1);

    // The failure is recorded, but the sequence the agent last saw is kept:
    // a timeout says nothing about which manifest the host is on.
    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "failed");
    assert(status["errorCode"].str == "source_read_failed");
    assert(status["sequence"].integer == 11, status.toString);
}

@("test_deploy_agent_bounds_failed_apply_retries")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-retry");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto publicKey = (keyPath ~ ".pub").readText.strip;
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-1",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: "/nix/store/11111111111111111111111111111111-system",
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    uint restoreRuns;
    ProcessResult fakeRun(string[] command)
    {
        if (command.canFind("false"))
            restoreRuns++;
        return ProcessResult(1, "", "restore failed");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.maxAttempts = 2;
    args.restoreCommand = "false";

    foreach (i; 0 .. 3)
        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fakeRun,
            queryProcess: (string[] command) => ProcessResult(0, "{}", ""),
        )) == 1);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "non-retryable");
    assert(status["attempts"].integer == 2);
    assert(status["errorCode"].str == "retry_budget_exhausted");
    assert(restoreRuns == 2);
}

// A short Attic 502 window must not spend the per-manifest attempt budget, and
// the next restore waits minutes (with jitter) instead of hitting the cache
// again on the next poll. A 401 is a credential failure: it still consumes an
// attempt and becomes terminal once the budget is spent. See
// metacraft-labs/devops-modules#880.
@("test_deploy_agent_transient_closure_restore_backs_off_without_spending_attempts")
unittest
{
    import std.file : rmdirRecurse;
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-restore-backoff");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto deniedState = base ~ ".denied-state";
    auto manifestPath = base ~ ".manifest.json";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath])
            if (path.exists) path.remove;
        foreach (dir; [stateDir, deniedState])
            if (dir.exists) dir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto desired = "/nix/store/11111111111111111111111111111111-system";
    auto previous = "/nix/store/22222222222222222222222222222222-system";
    manifestPath.write(signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-restore-backoff",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"))
        .toString(JSONOptions.doNotEscapeSlashes));

    long clock = 1_700_000_000;
    uint restoreRuns;
    string restoreStderr =
        "error: unable to download 'https://cache.metacraft-labs.com/nar/x.nar': HTTP error 502\n"
        ~ "response body:\n<html><head><title>502 Bad Gateway</title></head></html>\n";
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", "restore-closure"])
        {
            restoreRuns++;
            return ProcessResult(1, "", restoreStderr);
        }
        return ProcessResult(99, "", "unexpected command: " ~ command.join(" "));
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, previous ~ "\n", "");
        return ProcessResult(1, "", "closure metadata unavailable");
    }
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        now: () => clock,
    );

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.maxAttempts = 3;
    args.restoreCommand = "restore-closure";
    args.generationCommand = "current-generation";

    // Three real HTTP 502 restores, each one after the previous backoff has
    // elapsed, leave the budget untouched and report a backoff that starts at
    // two minutes and doubles: [2, 4), [4, 8), [8, 16) minutes.
    foreach (i; 0 .. 3)
    {
        auto runsBefore = restoreRuns;
        assert(deployAgentImpl(args, deps) == 0);
        assert(restoreRuns == runsBefore + 1);
        auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
        assert(status["currentState"].str != "non-retryable", status.toString);
        assert(status["currentState"].str == "deferred", status.toString);
        assert(status["attempts"].integer == 0, status.toString);
        assert(status["retryable"].boolean is true);
        assert(status["errorCode"].str == "cache_restore_backoff", status.toString);
        assert(status["restoreFailures"].integer == i + 1, status.toString);
        auto nominal = 120L << i;
        assert(status["backoffSeconds"].integer >= nominal, status.toString);
        assert(status["backoffSeconds"].integer < 2 * nominal, status.toString);
        assert(status["retryAt"].integer == clock + status["backoffSeconds"].integer,
            status.toString);

        // A poll inside the window does not touch the cache and does not
        // spend an attempt. The reported deadline stays put.
        auto retryAt = status["retryAt"].integer;
        clock += 60;
        assert(clock < retryAt);
        assert(deployAgentImpl(args, deps) == 0);
        assert(restoreRuns == runsBefore + 1);
        auto waiting = agentStatusPath(stateDir, "target").readText.parseJSON;
        assert(waiting["currentState"].str == "deferred", waiting.toString);
        assert(waiting["attempts"].integer == 0, waiting.toString);
        assert(waiting["retryAt"].integer == retryAt, waiting.toString);
        clock = retryAt;
    }

    // HTTP 401 still consumes an attempt, and at the budget it stays terminal.
    args.stateDir = deniedState;
    args.maxAttempts = 1;
    restoreStderr =
        "error: unable to download 'https://cache.metacraft-labs.com/nar/x.nar': HTTP error 401\n"
        ~ "401 Unauthorized\n";
    assert(deployAgentImpl(args, deps) == 1);
    auto denied = agentStatusPath(deniedState, "target").readText.parseJSON;
    assert(denied["attempts"].integer == 1, denied.toString);
    assert(denied["currentState"].str == "non-retryable", denied.toString);
    assert(denied["retryable"].boolean is false);
    assert(denied["errorCode"].str == "retry_budget_exhausted", denied.toString);
    assert(("retryAt" in denied.object) is null, denied.toString);
}

// Transient and hard restore failures interleave: only the hard ones (4xx,
// unrecognised) spend attempts, a hard failure ends the transient streak so
// the next 502 backs off from two minutes again, and a restore that succeeds
// clears the backoff and converges. See metacraft-labs/devops-modules#880.
@("test_deploy_agent_mixed_closure_restore_failures_spend_only_hard_attempts")
unittest
{
    import std.file : rmdirRecurse;
    import mcl.commands.deploy_apply : nixosSwitchCommand;
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-restore-mixed");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto desired = "/nix/store/33333333333333333333333333333333-nixos-system-host";
    auto previous = "/nix/store/44444444444444444444444444444444-nixos-system-host";
    manifestPath.write(signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-restore-mixed",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"))
        .toString(JSONOptions.doNotEscapeSlashes));

    enum http502 =
        "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 502\n";
    enum http401 =
        "error: unable to download 'https://cache.example/nar/x.nar': HTTP error 401\n";
    long clock = 1_700_000_000;
    string running = previous;
    string restoreOutcome;
    uint restoreRuns;
    auto switchCommand = nixosSwitchCommand(base ~ ".profile", desired);
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", "restore-closure"])
        {
            restoreRuns++;
            return restoreOutcome == "" ? ProcessResult(0, "", "")
                : ProcessResult(1, "", restoreOutcome);
        }
        if (command == ["/bin/sh", "-c", switchCommand])
            running = desired;
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        now: () => clock,
    );

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.maxAttempts = 2;
    args.restoreCommand = "restore-closure";
    args.generationCommand = "current-generation";
    args.systemProfile = base ~ ".profile";
    args.noDetachSwitch = true;

    JSONValue run(string outcome, int expectedExit)
    {
        restoreOutcome = outcome;
        assert(deployAgentImpl(args, deps) == expectedExit);
        return agentStatusPath(stateDir, "target").readText.parseJSON;
    }
    void expectBackoff(JSONValue status, long attempts, long restoreFailures)
    {
        assert(status["currentState"].str == "deferred", status.toString);
        assert(status["errorCode"].str == "cache_restore_backoff", status.toString);
        assert(status["attempts"].integer == attempts, status.toString);
        assert(status["restoreFailures"].integer == restoreFailures, status.toString);
        auto nominal = 120L << (restoreFailures - 1);
        assert(status["backoffSeconds"].integer >= nominal, status.toString);
        assert(status["backoffSeconds"].integer < 2 * nominal, status.toString);
        clock = status["retryAt"].integer;
    }

    // 502, 502: two transient failures, no attempt spent, the backoff grows.
    expectBackoff(run(http502, 0), 0, 1);
    expectBackoff(run(http502, 0), 0, 2);

    // 401: a hard failure spends the first attempt and ends the streak.
    auto denied = run(http401, 1);
    assert(denied["currentState"].str == "failed", denied.toString);
    assert(denied["attempts"].integer == 1, denied.toString);
    assert(("restoreFailures" in denied.object) is null, denied.toString);
    assert(loadClosureRestoreBackoff(stateDir, "target").isNull);

    // 502 again: back to a two-minute backoff, still one attempt spent, and the
    // next run is not held back by the 401.
    expectBackoff(run(http502, 0), 1, 1);

    // The cache recovers: the restore succeeds, the deployment converges with
    // one attempt spent, and no backoff is left behind.
    auto runsBefore = restoreRuns;
    auto converged = run("", 0);
    assert(restoreRuns == runsBefore + 1);
    assert(converged["currentState"].str == "succeeded", converged.toString);
    assert(converged["attempts"].integer == 2, converged.toString);
    assert(("retryAt" in converged.object) is null, converged.toString);
    assert(loadClosureRestoreBackoff(stateDir, "target").isNull);
    assert(running == desired);
}

@("test_deploy_agent_reboot_required_keeps_the_retry_budget_and_converges_after_reboot")
unittest
{
    import std.file : rmdirRecurse;
    import mcl.commands.deploy_apply : nixosBootCommand, nixosSwitchCommand;
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-reboot-required");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto desired = "/nix/store/77777777777777777777777777777777-nixos-system-host";
    auto previous = "/nix/store/88888888888888888888888888888888-nixos-system-host";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-reboot-required",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    auto switchCommand = nixosSwitchCommand(base ~ ".profile", desired);
    auto bootCommand = nixosBootCommand(base ~ ".profile", desired);
    string running = previous;
    string bootDefault = previous;
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", switchCommand])
        {
            if (running == previous)
                return ProcessResult(1, "", "Checking switch inhibitors...\nSwitching into this system is not recommended.\n"
            ~ "Pre-switch check 'switchInhibitors' failed\nPre-switch checks failed\n");
            return ProcessResult(0, "", "");
        }
        if (command == ["/bin/sh", "-c", bootCommand])
            bootDefault = desired;
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.maxAttempts = 1;
    args.restoreCommand = "restore";
    args.generationCommand = "current-generation";
    args.systemProfile = base ~ ".profile";
    args.noDetachSwitch = true;
    args.eventLog = eventLog;

    // Before the reboot: every run stages the boot default and reports
    // reboot-required, and a budget of one attempt is never exhausted.
    foreach (_; 0 .. 3)
        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
        )) == 0);
    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "reboot-required");
    assert(status["attempts"].integer == 0);
    assert(status["retryable"].boolean);
    assert(status["errorCode"].str == "reboot_required");
    assert(bootDefault == desired);

    // The host reboots onto the staged generation: the deployment converges.
    running = bootDefault;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "succeeded", status.toString);
}

@("test_deploy_agent_deferred_pre_switch_does_not_consume_retry_budget")
unittest
{
    import std.file : rmdirRecurse;
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-deferred");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto desired = "/nix/store/77777777777777777777777777777777-system";
    auto previous = "/nix/store/88888888888888888888888888888888-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-deferred",
        target: "target",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    uint readinessRuns;
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/hooks/readiness", desired, previous])
        {
            readinessRuns++;
            return ProcessResult(deployApplyDeferredExitCode, "", "host is busy");
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, previous ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.maxAttempts = 1;
    args.restoreCommand = "restore";
    args.generationCommand = "current-generation";
    args.preSwitchHook = "/hooks/readiness";
    args.eventLog = eventLog;

    foreach (_; 0 .. 3)
        assert(deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
        )) == 0);

    auto status = agentStatusPath(stateDir, "target").readText.parseJSON;
    assert(status["currentState"].str == "deferred");
    assert(status["attempts"].integer == 0);
    assert(status["maxAttempts"].integer == 1);
    assert(status["retryable"].boolean is true);
    assert(status["errorCode"].str == "deployment_deferred");
    assert(readinessRuns == 3);

    // Every deferral's terminal event names the failing readiness condition
    // (the hook's stderr), not only the generic outcome.
    import std.algorithm : filter;
    import std.array : array;
    import std.string : splitLines;
    auto completes = eventLog.readText.splitLines
        .filter!(line => line.length)
        .map!(line => line.parseJSON)
        .filter!(event => event["phase"].str == "complete")
        .array;
    assert(completes.length == 3, eventLog.readText);
    foreach (event; completes)
    {
        assert(event["error"]["code"].str == "deployment_deferred");
        assert(event["error"]["details"]["stderrSummary"].str == "host is busy",
            event.toString);
    }
    assert(!manifestStatePath(stateDir, "converged", "deploy-deferred").exists);
}

@("test_deploy_agent_darwin_full_disk_access_refusal_backs_off_and_only_it_is_non_retryable")
unittest
{
    import std.algorithm : canFind;
    import std.file : rmdirRecurse;
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-darwin-fda");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPaths = [base ~ ".1.json", base ~ ".2.json", base ~ ".3.json",
        base ~ ".4.json", base ~ ".5.json"];
    auto eventLog = base ~ ".events.jsonl";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub", eventLog] ~ manifestPaths)
            if (path.exists) path.remove;
        if (stateDir.exists) stateDir.rmdirRecurse;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);
    auto previous = "/nix/store/cccccccccccccccccccccccccccccccc-darwin-system";
    auto refused = "/nix/store/dddddddddddddddddddddddddddddddd-darwin-system";
    auto brokenOtherwise = "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-darwin-system";
    auto refusedToo = "/nix/store/ffffffffffffffffffffffffffffffff-darwin-system";
    void writeManifest(string path, ulong sequence, string desired)
    {
        path.write(signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: "deploy-darwin-fda-" ~ sequence.to!string,
            target: "m3",
            system: "aarch64-darwin",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: sequence,
            desiredSystemPath: desired,
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"))
            .toString(JSONOptions.doNotEscapeSlashes));
    }
    writeManifest(manifestPaths[0], 1, refused);
    // A new deployment identity for the SAME generation (CI republishes often).
    writeManifest(manifestPaths[1], 2, refused);

    enum fdaRefusal = "error: users cannot be create over SSH without Full Disk Access,"
        ~ " aborting activation\nThe user runquota could not be create as"
        ~ " `darwin-rebuild` was not executed with Full Disk Access over SSH.\n";
    bool refuses = true;
    // When set, every activation except the refusing one fails: the rollback.
    bool rollbackFails;
    string current = previous;
    // What nix-darwin's /run/current-system names: moved only by an activation
    // that completes.
    string active = previous;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command.length >= 5 && command[0] == "nix-env")
            current = command[$ - 1];
        if (command.length == 1 && command[0].endsWith("/activate"))
        {
            auto generation = command[0][0 .. $ - "/activate".length];
            if ((refuses && generation == refused) || generation == refusedToo)
                return ProcessResult(1, "", fdaRefusal);
            if (generation == brokenOtherwise)
                return ProcessResult(31, "", "error: some other activation step failed\n");
            if (rollbackFails)
                return ProcessResult(5, "", "error: the rollback failed too\n");
            active = generation;
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, current ~ "\n", "");
        if (command == ["readlink", "-f", base ~ ".current-system"])
            return ProcessResult(0, active ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    DeployAgentArgs args;
    args.target = "m3";
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.maxAttempts = 3;
    args.restoreCommand = "restore";
    args.generationCommand = "current-generation";
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = base ~ ".profile";
    args.currentSystemLink = base ~ ".current-system";
    args.eventLog = eventLog;
    int run(string manifestPath)
    {
        args.manifests = [manifestPath];
        return deployAgentImpl(args, DeployAgentDependencies(
            runProcess: &fakeRun,
            queryProcess: &fakeQuery,
        ));
    }
    JSONValue status() { return agentStatusPath(stateDir, "m3").readText.parseJSON; }
    auto recordPath = fullDiskAccessRefusalPath(stateDir, "m3");

    // 1. The real activation refuses: rolled back, named, non-retryable,
    // no attempt spent.
    assert(run(manifestPaths[0]) == 1);
    assert(current == previous);
    assert(commands.canFind([refused ~ "/activate"]));
    assert(commands.canFind([previous ~ "/activate"]));
    assert(status["currentState"].str == "non-retryable", status.toString);
    assert(status["errorCode"].str == "needs_full_disk_access", status.toString);
    assert(status["retryable"].boolean is false);
    assert(status["attempts"].integer == 0);
    assert(status["message"].str.canFind("needs-full-disk-access:runquota"), status.toString);
    assert(recordPath.exists);

    // 2. The same deployment, and 3. a new identity for the same generation:
    // ZERO commands, not even a restore.
    auto before = commands.length;
    assert(run(manifestPaths[0]) == 1);
    assert(run(manifestPaths[1]) == 1);
    assert(commands.length == before, commands[before .. $].to!string);
    assert(current == previous);
    assert(status["errorCode"].str == "needs_full_disk_access");

    // 4. The operator fixed the cause and removed the record: deployed.
    refuses = false;
    recordPath.remove;
    assert(run(manifestPaths[1]) == 0, status.toString);
    assert(current == refused);

    // 5. Any OTHER activation failure is retryable exactly as before: an
    // attempt is spent, nothing is recorded, and it is rolled back.
    writeManifest(manifestPaths[2], 3, brokenOtherwise);
    assert(run(manifestPaths[2]) == 1);
    assert(current == refused);
    assert(status["currentState"].str == "failed", status.toString);
    assert(status["retryable"].boolean is true);
    assert(status["attempts"].integer == 1);
    assert(status["errorCode"].str != "needs_full_disk_access");
    assert(!recordPath.exists);

    // 6. A refusal is classified only after a verified rollback. Here the
    // same refusal comes with a ROLLBACK that fails.
    // Nothing is recorded that would suppress retries; it stays an ordinary,
    // retryable, attempt-spending failure (and keeps its rollback_failed event).
    rollbackFails = true;
    writeManifest(manifestPaths[3], 4, refusedToo);
    assert(run(manifestPaths[3]) == 1);
    assert(!recordPath.exists);
    assert(status["currentState"].str == "failed", status.toString);
    assert(status["retryable"].boolean is true);
    assert(status["attempts"].integer == 1);
    assert(status["errorCode"].str != "needs_full_disk_access");

    // 7. The operator command clears a recorded refusal, under the lock, and
    // the next poll of that generation deploys it again.
    rollbackFails = false;
    writeManifest(manifestPaths[4], 5, refusedToo);
    assert(run(manifestPaths[4]) == 1);
    assert(recordPath.exists);
    auto clear = args;
    clear.clearFullDiskAccessRefusal = true;
    assert(deployAgentImpl(clear, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(!recordPath.exists);
    // Clearing again is harmless.
    assert(deployAgentImpl(clear, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    auto beforeRetry = commands.length;
    assert(run(manifestPaths[4]) == 1);
    assert(commands.length > beforeRetry, "the cleared generation was not tried again");
}

@("test_deploy_agent_accepts_higher_already_current_manifest_without_activation_attempt")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;
    import mcl.utils.deploy_state : targetLatestPath;

    auto base = uniqueDeployStateTestPath("deploy-agent-already-current");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto publicKey = (keyPath ~ ".pub").readText.strip;
    auto desired = "/nix/store/77777777777777777777777777777777-system";

    JSONValue signedManifest(string id, ulong sequence, string revision, string path)
    {
        return signManifest(buildManifest(ManifestBuildRequest(
            deploymentId: id,
            target: "target",
            gitRevision: revision,
            sequence: sequence,
            desiredSystemPath: path,
        )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    }

    auto sequence10 = signedManifest(
        "deploy-10",
        10,
        "1010101010101010101010101010101010101010",
        desired,
    );
    auto sequence11 = signedManifest(
        "deploy-11",
        11,
        "1111111111111111111111111111111111111111",
        desired,
    );
    manifestPath.write(sequence10.toString(JSONOptions.doNotEscapeSlashes));

    DeployAgentArgs args;
    args.target = "target";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = publicKey;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.maxAttempts = 1;
    args.dryRun = true;

    uint restoreRuns;
    uint preHookRuns;
    uint recoveryHookRuns;
    uint otherUnsafeMutations;
    ProcessResult poisonMutation(string[] command)
    {
        if (command == ["/bin/sh", "-c", "poison-restore"])
        {
            restoreRuns++;
            return ProcessResult(0, "", "");
        }
        if (command == ["/hooks/poison-pre", desired, desired])
        {
            preHookRuns++;
            return ProcessResult(97, "", "poison pre-switch hook ran");
        }
        if (command == ["/hooks/already-current-recovery", desired, desired])
        {
            recoveryHookRuns++;
            return ProcessResult(0, "", "");
        }
        otherUnsafeMutations++;
        return ProcessResult(97, "", "unsafe deployment surface ran: " ~ command.join(" "));
    }
    ProcessResult realEngineQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, desired ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }

    // Seed a lower, authentic durable high-water identity without activating.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &realEngineQuery,
    )) == 0);
    assert(restoreRuns == 0);
    assert(preHookRuns == 0);
    assert(otherUnsafeMutations == 0);

    // A new signed identity and higher sequence can legitimately name the
    // generation that is already selected. It must advance durable identity
    // and convergence without spending an activation attempt or entering any
    // restore/lifecycle/activation/health/rollback surface.
    manifestPath.write(sequence11.toString(JSONOptions.doNotEscapeSlashes));
    args.dryRun = false;
    args.restoreCommand = "poison-restore";
    args.generationCommand = "current-generation";
    args.preSwitchHook = "/hooks/poison-pre";
    args.postSwitchHook = "/hooks/poison-post";
    auto statusPath = agentStatusPath(stateDir, "target");
    auto desiredPath = manifestStatePath(stateDir, "desired", "deploy-11");
    auto currentPath = manifestStatePath(stateDir, "current", "deploy-11");
    auto convergedPath = manifestStatePath(stateDir, "converged", "deploy-11");

    // Lifecycle-enabled callers fail closed when they omit the dedicated
    // equality recovery contract. The authentic high-water identity is kept,
    // but the generation is not converged and no transaction attempt or unsafe
    // deployment surface is consumed.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &realEngineQuery,
    )) == 1);
    auto missingHookStatus = statusPath.readText.parseJSON;
    assert(missingHookStatus["currentState"].str == "failed");
    assert(missingHookStatus["attempts"].integer == 0);
    assert(missingHookStatus["retryable"].boolean);
    assert(missingHookStatus["errorCode"].str == "already_current_recovery_failed");
    assert(!convergedPath.exists);
    assert(restoreRuns == 0);
    assert(preHookRuns == 0);
    assert(recoveryHookRuns == 0);
    assert(otherUnsafeMutations == 0);

    args.alreadyCurrentRecoveryHook = "/hooks/already-current-recovery";
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &realEngineQuery,
    )) == 0);

    auto exactManifestBytes = manifestPath.readText;
    auto status = statusPath.readText.parseJSON;
    assert(status["deploymentId"].str == "deploy-11");
    assert(status["sequence"].integer == 11);
    assert(status["currentState"].str == "succeeded");
    assert(status["attempts"].integer == 0);
    assert(status["maxAttempts"].integer == 1);
    assert(status["retryable"].boolean is false);
    assert(targetLatestPath(stateDir, "target").readText == exactManifestBytes);
    assert(desiredPath.readText.parseJSON == sequence11);
    assert(currentPath.readText.parseJSON["currentState"].str == "accepted");
    assert(convergedPath.readText.parseJSON["currentState"].str == "succeeded");
    assert(restoreRuns == 0);
    assert(preHookRuns == 0);
    assert(recoveryHookRuns == 1);
    assert(otherUnsafeMutations == 0);

    auto events = eventLog.readText
        .splitLines
        .filter!(line => line.strip != "")
        .map!(line => line.parseJSON)
        .filter!(event => event["deploymentId"].str == "deploy-11")
        .array;
    assert(events.length == 4);
    assert(events[0]["phase"].str == "activate-requested");
    assert(events[1]["phase"].str == "complete");
    assert(events[1]["command"]["status"].str == "failed");
    assert(events[1]["error"]["code"].str == "missing_already_current_recovery_hook");
    assert(events[2]["phase"].str == "activate-requested");
    assert(events[3]["phase"].str == "complete");
    assert(events[3]["command"]["status"].str == "succeeded");
    assert(events[3]["metadata"]["outcome"].str == "already-current");
    assert(!events.canFind!(event => event["phase"].str == "agent-restore"));
    assert(!events.canFind!(event => event["phase"].str == "switch"));
    assert(!events.canFind!(event => event["phase"].str == "healthcheck"));
    assert(!events.canFind!(event => event["phase"].str == "rollback"));

    auto targetBeforeReplay = targetLatestPath(stateDir, "target").readText;
    auto desiredBeforeReplay = desiredPath.readText;
    auto currentBeforeReplay = currentPath.readText;
    auto convergedBeforeReplay = convergedPath.readText;
    auto statusBeforeReplay = statusPath.readText;
    auto eventsBeforeReplay = eventLog.readText;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &poisonMutation,
        queryProcess: &realEngineQuery,
    )) == 0);
    assert(targetLatestPath(stateDir, "target").readText == targetBeforeReplay);
    assert(desiredPath.readText == desiredBeforeReplay);
    assert(currentPath.readText == currentBeforeReplay);
    assert(convergedPath.readText == convergedBeforeReplay);
    assert(statusPath.readText == statusBeforeReplay);
    assert(eventLog.readText == eventsBeforeReplay);
    assert(restoreRuns == 0);
    assert(preHookRuns == 0);
    assert(recoveryHookRuns == 1);
    assert(otherUnsafeMutations == 0);
}

@("test_deploy_agent_already_current_completes_pending_recovery_before_convergence")
unittest
{
    import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
        buildManifest, signManifest;

    auto base = uniqueDeployStateTestPath("deploy-agent-already-current-recovery");
    auto keyPath = base ~ ".ed25519";
    auto stateDir = base ~ ".state";
    auto manifestPath = base ~ ".manifest.json";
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
    auto desired = "/nix/store/88888888888888888888888888888888-darwin-system";
    auto previous = "/nix/store/99999999999999999999999999999999-darwin-system";
    auto manifest = signManifest(buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-recovery",
        target: "m3",
        system: "aarch64-darwin",
        gitRevision: "8888888888888888888888888888888888888888",
        sequence: 8,
        desiredSystemPath: desired,
    )), ManifestSigningRequest(keyPath: keyPath, keyId: "mcl-deployment"));
    manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));

    string current = previous;
    bool retainedRecovery;
    bool failRecovery = true;
    bool simulateGenerationRace;
    uint generationRaceReads;
    uint restoreRuns;
    uint preRuns;
    uint profileSets;
    uint activations;
    uint postRuns;
    uint recoveryRuns;
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", "restore"])
        {
            restoreRuns++;
            return ProcessResult(0, "", "");
        }
        if (command == ["/hooks/pre", desired, previous])
        {
            preRuns++;
            return ProcessResult(0, "", "");
        }
        if (command == ["nix-env", "--profile", base ~ ".profile", "--set", desired])
        {
            profileSets++;
            current = desired;
            return ProcessResult(0, "", "");
        }
        if (command == [desired ~ "/activate"])
        {
            activations++;
            return ProcessResult(0, "", "");
        }
        if (command == ["/hooks/post", desired, previous, "succeeded"])
        {
            postRuns++;
            retainedRecovery = true;
            return ProcessResult(91, "", "CI restoration failed");
        }
        if (command == ["/hooks/already-current-recovery", desired, desired])
        {
            recoveryRuns++;
            assert(retainedRecovery);
            if (failRecovery)
                return ProcessResult(92, "", "CI recovery still failed");
            retainedRecovery = false;
            return ProcessResult(0, "", "");
        }
        return ProcessResult(97, "", "unexpected mutation: " ~ command.join(" "));
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
        {
            if (simulateGenerationRace)
            {
                generationRaceReads++;
                return ProcessResult(0,
                    (generationRaceReads == 1 ? desired : previous) ~ "\n", "");
            }
            return ProcessResult(0, current ~ "\n", "");
        }
        return ProcessResult(0, "{}", "");
    }

    DeployAgentArgs args;
    args.target = "m3";
    args.manifests = [manifestPath];
    args.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
    args.stateDir = stateDir;
    args.eventLog = eventLog;
    args.maxAttempts = 1;
    args.activationMode = DeploymentActivationMode.nixDarwin;
    args.systemProfile = base ~ ".profile";
    args.generationCommand = "current-generation";
    args.restoreCommand = "restore";
    args.preSwitchHook = "/hooks/pre";
    args.postSwitchHook = "/hooks/post";
    args.alreadyCurrentRecoveryHook = "/hooks/already-current-recovery";

    // The generation transaction succeeds, but its lifecycle cleanup fails and
    // leaves authenticated recovery state behind. This consumes one attempt.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 1);
    auto statusPath = agentStatusPath(stateDir, "m3");
    auto status = statusPath.readText.parseJSON;
    assert(status["currentState"].str == "non-retryable");
    assert(status["attempts"].integer == 1);
    assert(!status["retryable"].boolean);
    assert(status["errorCode"].str == "retry_budget_exhausted");
    assert(current == desired);
    assert(retainedRecovery);
    assert(restoreRuns == 1);
    assert(preRuns == 1);
    assert(profileSets == 1);
    assert(activations == 1);
    assert(postRuns == 1);
    assert(recoveryRuns == 0);

    // The profile can change after the max-attempt preflight but before the
    // apply-side equality decision. That race must fail closed at the last
    // boundary before restore and ordinary lifecycle/activation work, while
    // preserving the exhausted attempt count.
    simulateGenerationRace = true;
    generationRaceReads = 0;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 1);
    simulateGenerationRace = false;
    status = statusPath.readText.parseJSON;
    assert(generationRaceReads == 2);
    assert(status["currentState"].str == "non-retryable");
    assert(status["attempts"].integer == 1);
    assert(!status["retryable"].boolean);
    assert(status["errorCode"].str == "retry_budget_exhausted");
    assert(!manifestStatePath(stateDir, "converged", "deploy-recovery").exists);
    assert(retainedRecovery);
    assert(recoveryRuns == 0);
    assert(restoreRuns == 1);
    assert(preRuns == 1);
    assert(profileSets == 1);
    assert(activations == 1);
    assert(postRuns == 1);

    // Exact-current is not convergence while retained lifecycle recovery still
    // fails. Recovery is not a second deployment transaction, so the attempt
    // count stays at one and the retry remains available.
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 1);
    status = statusPath.readText.parseJSON;
    assert(status["currentState"].str == "failed");
    assert(status["attempts"].integer == 1);
    assert(status["maxAttempts"].integer == 1);
    assert(status["retryable"].boolean);
    assert(!manifestStatePath(stateDir, "converged", "deploy-recovery").exists);
    assert(retainedRecovery);
    assert(recoveryRuns == 1);
    assert(restoreRuns == 1);
    assert(preRuns == 1);
    assert(profileSets == 1);
    assert(activations == 1);
    assert(postRuns == 1);

    // A later recovery-only success clears the retained state before the same
    // generation can be declared converged. It still consumes no new attempt
    // and does not re-enter any deployment mutation surface.
    failRecovery = false;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    status = statusPath.readText.parseJSON;
    assert(status["currentState"].str == "succeeded");
    assert(status["attempts"].integer == 1);
    assert(!status["retryable"].boolean);
    assert(!retainedRecovery);
    assert(recoveryRuns == 2);
    assert(restoreRuns == 1);
    assert(preRuns == 1);
    assert(profileSets == 1);
    assert(activations == 1);
    assert(postRuns == 1);
    assert(manifestStatePath(stateDir, "converged", "deploy-recovery").exists);

    auto statusBeforeReplay = statusPath.readText;
    auto eventsBeforeReplay = eventLog.readText;
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
    )) == 0);
    assert(statusPath.readText == statusBeforeReplay);
    assert(eventLog.readText == eventsBeforeReplay);
    assert(recoveryRuns == 2);
}

version (unittest)
{
    // A signed single-manifest fixture for the NixOS incomplete-switch and
    // pre-switch-hook tests. The fake host starts on `previous`; the manifest
    // names `desired`.
    private struct HalfAppliedFixture
    {
        string base;
        string keyPath;
        string stateDir;
        string manifestPath;
        string eventLog;
        string desired = "/nix/store/99999999999999999999999999999999-nixos-system-host";
        string previous = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-nixos-system-host";

        static HalfAppliedFixture create(string label)
        {
            import mcl.utils.deploy_manifest : ManifestBuildRequest, ManifestSigningRequest,
                buildManifest, signManifest;

            HalfAppliedFixture f;
            f.base = uniqueDeployStateTestPath(label);
            f.keyPath = f.base ~ ".ed25519";
            f.stateDir = f.base ~ ".state";
            f.manifestPath = f.base ~ ".manifest.json";
            f.eventLog = f.base ~ ".events.jsonl";
            auto keygen = runProcessCapture([
                "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", f.keyPath,
            ]);
            assert(keygen.succeeded, keygen.stderr);
            auto manifest = signManifest(buildManifest(ManifestBuildRequest(
                deploymentId: "deploy-half-applied",
                target: "target",
                gitRevision: "0123456789abcdef0123456789abcdef01234567",
                sequence: 1,
                desiredSystemPath: f.desired,
            )), ManifestSigningRequest(keyPath: f.keyPath, keyId: "mcl-deployment"));
            f.manifestPath.write(manifest.toString(JSONOptions.doNotEscapeSlashes));
            return f;
        }

        void cleanup()
        {
            foreach (path; [base, keyPath, keyPath ~ ".pub", manifestPath, eventLog])
                if (path.exists) path.remove;
            foreach (dir; [stateDir, base ~ ".control-state"])
                if (dir.exists) dir.rmdirRecurse;
        }

        DeployAgentArgs args()
        {
            DeployAgentArgs a;
            a.target = "target";
            a.manifests = [manifestPath];
            a.trustedManifestPublicKey = (keyPath ~ ".pub").readText.strip;
            a.stateDir = stateDir;
            a.eventLog = eventLog;
            a.maxAttempts = 3;
            a.restoreCommand = "restore";
            a.switchCommand = "switch";
            a.generationCommand = "current-generation";
            a.noDetachSwitch = true;
            a.incompleteSwitchBackoffSeconds = 0;
            return a;
        }

        JSONValue status()
        {
            return agentStatusPath(stateDir, "target").readText.parseJSON;
        }

        JSONValue[] events()
        {
            return eventLog.exists
                ? eventLog.readText.splitLines
                    .filter!(line => line.strip != "")
                    .map!(line => line.parseJSON)
                    .array
                : [];
        }

        size_t failedEvents(string phase, string code)
        {
            return events
                .filter!(e => e["phase"].str == phase
                    && e["command"]["status"].str == "failed"
                    && "error" in e.object && e["error"]["code"].str == code)
                .array.length;
        }
    }
}

@("test_deploy_agent_reruns_a_switch_that_failed_after_activation")
unittest
{
    import mcl.utils.deploy_state : incompleteSwitchMarkerPath;

    auto f = HalfAppliedFixture.create("deploy-agent-half-applied");
    scope(exit) f.cleanup();

    // macbook-2012, 2026-11-21: activation pointed /run/current-system at the
    // new generation, then switch-to-configuration failed before restarting
    // units. Only the first switch fails; a re-run completes.
    string running = f.previous;
    uint switchRuns;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command == ["/bin/sh", "-c", "switch"])
        {
            switchRuns++;
            running = f.desired;
            return switchRuns == 1
                ? ProcessResult(1, "", "Error: systemd daemon reload failed, timeout after 180s")
                : ProcessResult(0, "", "");
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        bootId: () => "boot-1",
    );
    auto args = f.args;

    // Run 1: the switch fails after activation selected the generation.
    assert(deployAgentImpl(args, deps) == 1);
    assert(running == f.desired);
    assert(switchRuns == 1);
    assert(f.status["errorCode"].str == "apply_failed");
    assert(f.status["attempts"].integer == 1);
    auto markerPath = incompleteSwitchMarkerPath(f.stateDir, "target");
    assert(markerPath.exists);
    auto marker = markerPath.readText.parseJSON;
    assert(marker["generation"].str == f.desired);
    assert(marker["previousGeneration"].str == f.previous);
    assert(marker["failures"].integer == 1);
    auto switchEvent = f.events.filter!(e => e["phase"].str == "switch").array[$ - 1];
    assert(switchEvent["metadata"]["switchIncomplete"].boolean);

    // Negative control: the same state WITHOUT the marker is the pre-fix
    // behaviour -- `current == desired` reads as converged and the half-applied
    // host is never finished.
    auto controlState = f.base ~ ".control-state";
    auto copy = runProcessCapture(["cp", "-a", f.stateDir, controlState]);
    assert(copy.succeeded, copy.stderr);
    incompleteSwitchMarkerPath(controlState, "target").remove;
    auto controlArgs = args;
    controlArgs.stateDir = controlState;
    controlArgs.eventLog = "";
    assert(deployAgentImpl(controlArgs, deps) == 0);
    auto controlStatus = agentStatusPath(controlState, "target").readText.parseJSON;
    assert(controlStatus["currentState"].str == "succeeded");
    assert(controlStatus["message"].str == "Desired system generation was already current.",
        controlStatus.toString);
    assert(switchRuns == 1);

    // Run 2: the marker makes the agent re-run the switch for the SAME
    // generation, consuming one attempt, and the host converges.
    assert(deployAgentImpl(args, deps) == 0);
    assert(switchRuns == 2);
    auto status = f.status;
    assert(status["currentState"].str == "succeeded", status.toString);
    assert(status["message"].str
        == "Deployment converged; the incomplete switch was re-run to completion.", status.toString);
    assert(status["attempts"].integer == 2);
    assert(!markerPath.exists);
    assert(f.failedEvents("switch", "switch_incomplete") == 1);
    auto completes = f.events.filter!(e => e["phase"].str == "complete").array;
    assert(completes[$ - 1]["command"]["status"].str == "succeeded");
    assert(manifestStatePath(f.stateDir, "converged", "deploy-half-applied").exists);
    // The retry was a full transaction: restore ran again before the switch.
    assert(commands.filter!(c => c == ["/bin/sh", "-c", "restore"]).array.length == 2);

    // Run 3: converged; no further switch.
    assert(deployAgentImpl(args, deps) == 0);
    assert(switchRuns == 2);
}

@("test_deploy_agent_incomplete_switch_retries_are_bounded_backed_off_and_alerting")
unittest
{
    import mcl.utils.deploy_state : incompleteSwitchMarkerPath;

    auto f = HalfAppliedFixture.create("deploy-agent-half-applied-bounded");
    scope(exit) f.cleanup();

    // A switch that selects the generation and then fails every time.
    string running = f.previous;
    uint switchRuns;
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", "switch"])
        {
            switchRuns++;
            running = f.desired;
            return ProcessResult(1, "", "Error: systemd daemon reload failed, timeout after 180s");
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    long clock = 1000;
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        now: () => clock,
        bootId: () => "boot-1",
    );
    auto args = f.args;
    args.incompleteSwitchBackoffSeconds = 300;

    // t=1000: the first apply fails half-applied.
    assert(deployAgentImpl(args, deps) == 1);
    assert(switchRuns == 1);

    // t=1100: inside the 300 s backoff -- deferred, no switch, no attempt
    // consumed, but still a failed switch_incomplete event.
    clock = 1100;
    assert(deployAgentImpl(args, deps) == 0);
    assert(switchRuns == 1);
    assert(f.status["currentState"].str == "deferred");
    assert(f.status["errorCode"].str == "switch_incomplete_backoff");
    assert(f.status["attempts"].integer == 1);
    assert(f.failedEvents("switch", "switch_incomplete") == 1);

    // t=1300: backoff elapsed -- retry, fail again (attempt 2).
    clock = 1300;
    assert(deployAgentImpl(args, deps) == 1);
    assert(switchRuns == 2);
    assert(f.status["currentState"].str == "failed");
    assert(f.status["errorCode"].str == "switch_incomplete");
    assert(f.status["retryable"].boolean);
    assert(incompleteSwitchMarkerPath(f.stateDir, "target").readText.parseJSON["failures"].integer == 2);

    // t=1800: the delay doubled to 600 s -- still backing off.
    clock = 1800;
    assert(deployAgentImpl(args, deps) == 0);
    assert(switchRuns == 2);

    // t=1900: retry, fail (attempt 3 of 3) -- the budget is exhausted.
    clock = 1900;
    assert(deployAgentImpl(args, deps) == 1);
    assert(switchRuns == 3);
    assert(f.status["currentState"].str == "non-retryable");
    assert(f.status["errorCode"].str == "switch_incomplete_retry_budget_exhausted");
    assert(!f.status["retryable"].boolean);

    // Much later: the budget stays exhausted -- no further switch -- but every
    // run keeps reporting the half-applied host as a failure, so the alert
    // keeps firing instead of the host looking converged.
    clock = 100_000;
    auto alertsBefore = f.failedEvents("switch", "switch_incomplete");
    foreach (_; 0 .. 2)
        assert(deployAgentImpl(args, deps) == 1);
    assert(switchRuns == 3);
    assert(f.failedEvents("switch", "switch_incomplete") == alertsBefore + 2);
    assert(f.status["currentState"].str == "non-retryable");
    assert(f.status["errorCode"].str == "switch_incomplete_retry_budget_exhausted");
    assert(f.failedEvents("complete", "switch_incomplete") == 2);
    assert(!manifestStatePath(f.stateDir, "converged", "deploy-half-applied").exists);
}

@("test_deploy_agent_reboot_discards_an_incomplete_switch_marker")
unittest
{
    import mcl.utils.deploy_state : incompleteSwitchMarkerPath;

    auto f = HalfAppliedFixture.create("deploy-agent-half-applied-reboot");
    scope(exit) f.cleanup();

    string running = f.previous;
    uint switchRuns;
    ProcessResult fakeRun(string[] command)
    {
        if (command == ["/bin/sh", "-c", "switch"])
        {
            switchRuns++;
            running = f.desired;
            return ProcessResult(1, "", "switch failed");
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    string boot = "boot-1";
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        bootId: () => boot,
    );
    auto args = f.args;

    assert(deployAgentImpl(args, deps) == 1);
    assert(incompleteSwitchMarkerPath(f.stateDir, "target").exists);

    // The host rebooted into the generation: boot activation started every
    // unit, so the marker is stale and the generation is genuinely current.
    boot = "boot-2";
    assert(deployAgentImpl(args, deps) == 0);
    assert(switchRuns == 1);
    assert(!incompleteSwitchMarkerPath(f.stateDir, "target").exists);
    assert(f.status["message"].str == "Desired system generation was already current.");
}

@("test_deploy_agent_nixos_pre_switch_hook_runs_before_switch_and_aborts_by_default")
unittest
{
    import std.algorithm : countUntil;
    import std.datetime.stopwatch : StopWatch, AutoStart;
    import std.file : setAttributes;

    auto f = HalfAppliedFixture.create("deploy-agent-nixos-pre-switch-hook");
    scope(exit) f.cleanup();

    string running = f.previous;
    int hookExit;
    string[][] commands;
    ProcessResult fakeRun(string[] command)
    {
        commands ~= command.dup;
        if (command.length && command[0] == "/hooks/pre-switch")
            return ProcessResult(hookExit, "", hookExit ? "hub backup failed" : "");
        if (command == ["/bin/sh", "-c", "switch"])
            running = f.desired;
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    auto deps = DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        bootId: () => "boot-1",
    );
    auto args = f.args;
    args.preSwitchHook = "/hooks/pre-switch";

    // Default policy is abort: a failing hook stops the apply before any
    // switch, the attempt is retryable, and the old generation keeps running.
    assert(args.preSwitchHookFailure == HookFailurePolicy.abort);
    hookExit = 1;
    assert(deployAgentImpl(args, deps) == 1);
    assert(!commands.canFind(["/bin/sh", "-c", "switch"]));
    assert(running == f.previous);
    assert(f.status["currentState"].str == "failed");
    assert(f.status["retryable"].boolean);
    assert(f.failedEvents("complete", "pre_switch_hook_failed") == 1);

    // A passing hook runs after restore and before the switch, with the
    // candidate and current system paths.
    hookExit = 0;
    commands = null;
    assert(deployAgentImpl(args, deps) == 0);
    auto restoreAt = commands.countUntil(["/bin/sh", "-c", "restore"]);
    auto hookAt = commands.countUntil(["/hooks/pre-switch", f.desired, f.previous]);
    auto switchAt = commands.countUntil(["/bin/sh", "-c", "switch"]);
    assert(restoreAt >= 0 && hookAt > restoreAt && switchAt > hookAt, commands.to!string);
    assert(running == f.desired);
    assert(f.status["currentState"].str == "succeeded");

    // The "continue" policy records the failure and switches anyway.
    auto g = HalfAppliedFixture.create("deploy-agent-nixos-pre-switch-continue");
    scope(exit) g.cleanup();
    running = g.previous;
    hookExit = 1;
    commands = null;
    auto continueArgs = g.args;
    continueArgs.preSwitchHook = "/hooks/pre-switch";
    continueArgs.preSwitchHookFailure = HookFailurePolicy.continue_;
    assert(deployAgentImpl(continueArgs, deps) == 0);
    assert(commands.canFind(["/bin/sh", "-c", "switch"]));
    auto hookEvent = g.events
        .filter!(e => e["phase"].str == "switch"
            && e["command"]["name"].str == "deployment readiness hook")
        .array;
    assert(hookEvent.length == 1);
    assert(hookEvent[0]["command"]["status"].str == "failed");
    assert(hookEvent[0]["metadata"]["continuedAfterFailure"].boolean);
    assert(g.status["currentState"].str == "succeeded");

    // The timeout fires on a real hook: a hook that would sleep 60 s is killed
    // after 1 s and the apply aborts with a timeout error, no switch.
    auto h = HalfAppliedFixture.create("deploy-agent-nixos-pre-switch-timeout");
    scope(exit) h.cleanup();
    auto slowHook = h.base ~ ".slow-hook";
    scope(exit) if (slowHook.exists) slowHook.remove;
    slowHook.write("#!/bin/sh\nsleep 60\n");
    slowHook.setAttributes(493);
    running = h.previous;
    commands = null;
    ProcessResult realHookRun(string[] command)
    {
        if (command.length > 3 && command[0] == "timeout")
        {
            commands ~= command.dup;
            return runProcessCapture(command);
        }
        return fakeRun(command);
    }
    auto timeoutArgs = h.args;
    timeoutArgs.preSwitchHook = slowHook;
    timeoutArgs.preSwitchHookTimeoutSeconds = 1;
    auto watch = StopWatch(AutoStart.yes);
    assert(deployAgentImpl(timeoutArgs, DeployAgentDependencies(
        runProcess: &realHookRun,
        queryProcess: &fakeQuery,
        bootId: () => "boot-1",
    )) == 1);
    assert(watch.peek.total!"seconds" < 30, watch.peek.toString);
    assert(commands.canFind(["timeout", "--kill-after=30", "1", slowHook, h.desired, h.previous]),
        commands.to!string);
    assert(!commands.canFind(["/bin/sh", "-c", "switch"]));
    assert(running == h.previous);
    assert(h.failedEvents("switch", "pre_switch_hook_timeout") == 1);
    assert(h.failedEvents("complete", "pre_switch_hook_timeout") == 1);
    assert(h.status["retryable"].boolean);
}

@("test_deploy_agent_detached_switch_confirms_its_own_completion")
unittest
{
    import mcl.utils.deploy_state : incompleteSwitchMarkerPath;

    // The detached switch can restart the agent unit that launched it, killing
    // the agent before it records the outcome. The transient unit therefore
    // clears the marker itself after a successful switch, so a completed
    // switch is never mistaken for a half-applied one.
    auto f = HalfAppliedFixture.create("deploy-agent-detached-self-confirm");
    scope(exit) f.cleanup();
    auto markerPath = incompleteSwitchMarkerPath(f.stateDir, "target");

    string running = f.previous;
    bool markerExistedBeforeSwitch;
    bool markerGoneInsideUnit;
    ProcessResult fakeRun(string[] command)
    {
        if (command.length && command[0] == "systemd-run")
        {
            // Execute the transient unit's payload for real, with the switch
            // stubbed to `true`.
            assert(command[$ - 3 .. $ - 1] == ["/bin/sh", "-c"], command.to!string);
            markerExistedBeforeSwitch = markerPath.exists;
            auto result = runProcessCapture(["/bin/sh", "-c", command[$ - 1]]);
            markerGoneInsideUnit = !markerPath.exists;
            running = f.desired;
            return result;
        }
        return ProcessResult(0, "", "");
    }
    ProcessResult fakeQuery(string[] command)
    {
        if (command == ["/bin/sh", "-c", "current-generation"])
            return ProcessResult(0, running ~ "\n", "");
        return ProcessResult(0, "{}", "");
    }
    auto args = f.args;
    args.noDetachSwitch = false;
    args.switchCommand = "true";
    assert(deployAgentImpl(args, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        bootId: () => "boot-1",
    )) == 0);
    assert(markerExistedBeforeSwitch);
    assert(markerGoneInsideUnit);

    // A failing detached switch keeps the marker (exit status preserved).
    auto g = HalfAppliedFixture.create("deploy-agent-detached-failure-keeps-marker");
    scope(exit) g.cleanup();
    running = g.previous;
    markerPath = incompleteSwitchMarkerPath(g.stateDir, "target");
    auto failingArgs = g.args;
    failingArgs.noDetachSwitch = false;
    failingArgs.switchCommand = "exit 3";
    assert(deployAgentImpl(failingArgs, DeployAgentDependencies(
        runProcess: &fakeRun,
        queryProcess: &fakeQuery,
        bootId: () => "boot-1",
    )) == 1);
    assert(!markerGoneInsideUnit);
    assert(markerPath.exists);
    auto switchEvent = g.events.filter!(e => e["phase"].str == "switch").array[$ - 1];
    assert(switchEvent["command"]["exitCode"].integer == 3);
}
