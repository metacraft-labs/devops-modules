module mcl.commands.ci_matrix;

import std.stdio : writeln, stderr, stdout;
import std.traits : EnumMembers;
import std.string : indexOf, splitLines, strip;
import std.algorithm : map, filter, reduce, chunkBy, find, any, sort, startsWith, endsWith, each, canFind, fold;
import std.file : write, readText, dirEntries, SpanMode, append, exists, mkdirRecurse;
import std.range : array, enumerate, empty, front, indexed, iota, join, chain, split;
import std.exception : ifThrown;
import std.conv : to, text;
import std.json : JSONValue, parseJSON, JSONOptions, JSONType;
import std.regex : matchFirst;
import core.cpuid : threadsPerCPU;
import std.path : buildPath, dirName;
import std.process : pipeProcess, wait, Redirect, kill;
import std.exception : enforce;
import std.format : fmt = format;
import std.logger : tracef, infof, errorf, warningf;

import argparse : Command, Description, NamedArgument, Placeholder, EnvFallback;

import mcl.utils.string : enumToString, enumFromString, StringRepresentation, MaxWidth, writeRecordAsTable;
import mcl.utils.json : toJSON, fromJSON;
import mcl.utils.path : rootDir, resultDir, gcRootsDir, createResultDirs;
import mcl.utils.process : execute, forEachStdoutLineDrainingStderr;
import mcl.utils.nix : nix;

import mcl.commands.ci: CiArgs;
import mcl.commands.deploy_spec: DeploySpecArgs;

version (OSX)
{
    import core.sys.darwin.mach.kern_return : KERN_SUCCESS;
    import core.sys.darwin.mach.port : mach_port_t;

    private alias vm_size_t = ulong;
    private alias natural_t = uint;
    private alias integer_t = int;
    private alias mach_msg_type_number_t = natural_t;

    private struct vm_statistics64_data_t
    {
        natural_t free_count;
        natural_t active_count;
        natural_t inactive_count;
        natural_t wire_count;
        ulong zero_fill_count;
        ulong reactivations;
        ulong pageins;
        ulong pageouts;
        ulong faults;
        ulong cow_faults;
        ulong lookups;
        ulong hits;
        ulong purges;
        natural_t purgeable_count;
        natural_t speculative_count;
        ulong decompressions;
        ulong compressions;
        ulong swapins;
        ulong swapouts;
        natural_t compressor_page_count;
        natural_t throttled_count;
        natural_t external_page_count;
        natural_t internal_page_count;
        ulong total_uncompressed_pages_in_compressor;
    }

    private enum HOST_VM_INFO64 = 4;
    private enum HOST_VM_INFO64_COUNT = cast(mach_msg_type_number_t)(
        vm_statistics64_data_t.sizeof / integer_t.sizeof);

    private extern (C) mach_port_t mach_host_self() nothrow @nogc;
    private extern (C) int host_statistics64(mach_port_t host, int flavor,
        void* host_info, mach_msg_type_number_t* count) nothrow @nogc;
    private extern (C) int host_page_size(mach_port_t host, vm_size_t* page_size) nothrow @nogc;
}

alias GHRunner = string[];

struct NixSystemToGHRunner
{
    GHRunner[NixSystem] inner;

    this(string json)
    {
        this.inner = json.parseJSON.fromJSON!(typeof(this.inner));
    }

    GHRunner opIndex(NixSystem system) => this.inner[system];
}

enum NixSystem
{
    @StringRepresentation("x86_64-linux") x86_64_linux,

    @StringRepresentation("aarch64-linux") aarch64_linux,

    @StringRepresentation("x86_64-darwin") x86_64_darwin,

    @StringRepresentation("aarch64-darwin") aarch64_darwin,
}

version (linux)
{
    version (X86_64)
        enum currentSystem = NixSystem.x86_64_linux;
    else version (AArch64)
        enum currentSystem = NixSystem.aarch64_linux;
    else
        static assert (0, "Unsupported architecture");
}
else version (OSX)
{
    version (X86_64)
        enum currentSystem = NixSystem.x86_64_darwin;
    else version (AArch64)
        enum currentSystem = NixSystem.aarch64_darwin;
    else
        static assert (0, "Unsupported architecture");
}
else
    static assert (0, "Unsupported OS");

struct Package
{
    string name;
    bool allowedToFail = false;
    string attrPath;
    string[] cachedAt = [];
    GHRunner ghRunner;
    NixSystem system;
    string derivation;
    string output;
    bool deploymentTarget = false;
    string deploymentKind = "";

    string getNarInfoUrl(string binaryCacheHttpEndpoint) const
    {
        import mcl.utils.string : appendUrlPath;

        const storePathDigest = this.output.matchFirst("^/nix/store/(?P<hash>[^-]+)-")["hash"];

        return binaryCacheHttpEndpoint.appendUrlPath(storePathDigest) ~ ".narinfo";
    }
}

version (unittest)
{
    static immutable Package[] testPackageArray = [
        Package("testPackage", false, "testPackagePath", ["https://testPackage.com"], ["ubuntu-latest"], NixSystem.x86_64_linux, "testPackageOutput"),
        Package("testPackage2", true, "testPackagePath2", [], ["macos"], NixSystem.aarch64_darwin, "testPackageOutput2")
    ];
}

struct Matrix
{
    Package[] include;
}

version (unittest)
{
    JSONValue githubOutputValue(string output, string key)
    {
        const prefix = key ~ "=";
        foreach (line; output.splitLines)
            if (line.startsWith(prefix))
                return line[prefix.length .. $].parseJSON;

        assert(0, "Missing GitHub output key: " ~ key);
    }

    string[] matrixPackageNames(JSONValue matrix)
    {
        return matrix["include"].array.map!(pkg => pkg["name"].str).array;
    }
}

/// Whether a flake output gets a build job.
///
/// Uncached outputs always do. A deployment target that is already cached is
/// rebuilt only when `rebuildCachedDeploymentTargets` is set: the run that
/// publishes deployment closures needs a job per target to push it and prove
/// the closure substitutes. A run that publishes nothing (PR checks) gains
/// nothing from it: the target already evaluated in this run, and its
/// toplevel is in the cache, so the job would only download the closure.
/// The default keeps the previous behaviour for callers that do not say.
bool shouldIncludeInBuildMatrix(in Package pkg, bool rebuildCachedDeploymentTargets = true)
{
    return pkg.cachedAt.empty || (rebuildCachedDeploymentTargets && pkg.deploymentTarget);
}

bool isCachedPackageJson(JSONValue pkg)
{
    if (pkg.type != JSONType.object)
        return false;

    if (auto cachedAt = "cachedAt" in pkg)
        return cachedAt.type == JSONType.array && cachedAt.array.length > 0;

    return false;
}

bool isDeploymentTargetPackageJson(JSONValue pkg)
{
    if (pkg.type != JSONType.object)
        return false;

    if (auto deploymentTarget = "deploymentTarget" in pkg)
        return deploymentTarget.type == JSONType.true_;

    return false;
}

bool shouldIncludeInBuildMatrix(JSONValue pkg, bool rebuildCachedDeploymentTargets = true)
{
    return !isCachedPackageJson(pkg)
        || (rebuildCachedDeploymentTargets && isDeploymentTargetPackageJson(pkg));
}

/// Environment switch for `shouldIncludeInBuildMatrix`. The reusable
/// flake-checks workflow sets it to its `push-deployment-caches` input. Only
/// an explicit `false` drops cached deployment targets; unset or anything
/// else keeps them.
enum rebuildCachedDeploymentTargetsEnv = "MCL_REBUILD_CACHED_DEPLOYMENT_TARGETS";

bool parseRebuildCachedDeploymentTargets(string value)
{
    import std.uni : toLower;

    return value.strip.toLower != "false";
}

bool rebuildCachedDeploymentTargetsFromEnv()
{
    import std.process : environment;

    return environment.get(rebuildCachedDeploymentTargetsEnv, "true")
        .parseRebuildCachedDeploymentTargets;
}

@("cached deployment targets are dropped only when not publishing")
unittest
{
    auto cachedDeploymentTarget = Package(
        name: "cached-deployment-target",
        cachedAt: ["https://cache.example/cached-deployment-target.narinfo"],
        deploymentTarget: true,
    );
    auto uncachedDeploymentTarget = Package(
        name: "uncached-deployment-target",
        deploymentTarget: true,
    );
    auto cachedPackage = Package(
        name: "cached-package",
        cachedAt: ["https://cache.example/cached-package.narinfo"],
    );

    assert(cachedDeploymentTarget.shouldIncludeInBuildMatrix(true));
    assert(!cachedDeploymentTarget.shouldIncludeInBuildMatrix(false));
    // A changed (uncached) machine is always built, publishing or not.
    assert(uncachedDeploymentTarget.shouldIncludeInBuildMatrix(false));
    assert(!cachedPackage.shouldIncludeInBuildMatrix(false));

    auto json = JSONValue([
        "cachedAt": JSONValue([JSONValue("https://cache.example/x.narinfo")]),
        "deploymentTarget": JSONValue(true),
    ]);
    assert(json.shouldIncludeInBuildMatrix(true));
    assert(!json.shouldIncludeInBuildMatrix(false));
}

@("parseRebuildCachedDeploymentTargets")
unittest
{
    // Only an explicit false drops cached targets; the workflow passes the
    // boolean input as `true` / `false`.
    assert(parseRebuildCachedDeploymentTargets("true"));
    assert(parseRebuildCachedDeploymentTargets(""));
    assert(parseRebuildCachedDeploymentTargets("yes"));
    assert(!parseRebuildCachedDeploymentTargets("false"));
    assert(!parseRebuildCachedDeploymentTargets(" False "));
}

@("build matrix includes cached deployment targets")
unittest
{
    auto cachedPackage = Package(
        name: "cached-package",
        cachedAt: ["https://cache.example/cached-package.narinfo"],
    );
    auto cachedDeploymentTarget = Package(
        name: "cached-deployment-target",
        cachedAt: ["https://cache.example/cached-deployment-target.narinfo"],
        deploymentTarget: true,
    );
    auto uncachedPackage = Package(
        name: "uncached-package",
    );

    assert(!cachedPackage.shouldIncludeInBuildMatrix);
    assert(cachedDeploymentTarget.shouldIncludeInBuildMatrix);
    assert(uncachedPackage.shouldIncludeInBuildMatrix);
}

@("ci matrix GitHub build output includes cached deployment targets")
unittest
{
    import std.file : deleteme, exists, readText, remove;

    auto outputPath = deleteme ~ ".ci-matrix-output.env";
    scope(exit)
        if (outputPath.exists)
            outputPath.remove;

    auto packages = [
        Package(
            name: "cached-package",
            cachedAt: ["https://cache.example/cached-package.narinfo"],
        ),
        Package(
            name: "cached-deployment-target",
            cachedAt: ["https://cache.example/cached-deployment-target.narinfo"],
            deploymentTarget: true,
        ),
        Package(
            name: "uncached-package",
        ),
    ];
    auto args = CiMatrixArgs(
        githubOutput: outputPath,
        precalcMatrix: `{"include":[]}`,
    );

    appendGHCIBuildOutput(packages, args.githubOutput);

    const output = outputPath.readText;
    assert(output.githubOutputValue("build_matrix").matrixPackageNames == [
        "cached-deployment-target",
        "uncached-package",
    ]);
    assert(output.githubOutputValue("full_matrix").matrixPackageNames == [
        "cached-package",
        "cached-deployment-target",
        "uncached-package",
    ]);
}

@("ci matrix GitHub output creates missing parent directory")
unittest
{
    import std.file : deleteme, exists, readText, rmdirRecurse;

    auto outputDir = deleteme ~ ".ci-matrix-output";
    auto outputPath = outputDir.buildPath("missing", "output.env");
    scope(exit)
        if (outputDir.exists)
            outputDir.rmdirRecurse;

    auto packages = [
        Package(name: "testPackage"),
        Package(name: "testPackage2"),
    ];

    appendGHCIBuildOutput(packages, outputPath);

    const output = outputPath.readText;
    assert(output.githubOutputValue("build_matrix").matrixPackageNames == [
        "testPackage",
        "testPackage2",
    ]);
    assert(output.githubOutputValue("full_matrix").matrixPackageNames == [
        "testPackage",
        "testPackage2",
    ]);
}

@("merged build matrix includes cached deployment target JSON")
unittest
{
    auto cachedPackage = JSONValue([
        "cachedAt": JSONValue([JSONValue("https://cache.example/cached-package.narinfo")]),
        "deploymentTarget": JSONValue(false),
    ]);
    auto cachedDeploymentTarget = JSONValue([
        "cachedAt": JSONValue([JSONValue("https://cache.example/cached-deployment-target.narinfo")]),
        "deploymentTarget": JSONValue(true),
    ]);
    auto uncachedPackage = JSONValue([
        "cachedAt": JSONValue(cast(JSONValue[]) []),
        "deploymentTarget": JSONValue(false),
    ]);

    assert(!cachedPackage.shouldIncludeInBuildMatrix);
    assert(cachedDeploymentTarget.shouldIncludeInBuildMatrix);
    assert(uncachedPackage.shouldIncludeInBuildMatrix);
}

@("merge ci matrices GitHub build output includes cached deployment targets")
unittest
{
    import std.file : deleteme, exists, mkdirRecurse, readText, rmdirRecurse, write;

    auto testDir = deleteme ~ ".merge-ci-matrices";
    if (testDir.exists)
        testDir.rmdirRecurse;
    scope(exit)
        if (testDir.exists)
            testDir.rmdirRecurse;

    testDir.buildPath("shard-a").mkdirRecurse;
    testDir.buildPath("shard-b").mkdirRecurse;

    testDir.buildPath("shard-a", "matrix-pre.json").write(JSONValue([
        "include": JSONValue([
            JSONValue([
                "name": JSONValue("cached-package"),
                "cachedAt": JSONValue([JSONValue("https://cache.example/cached-package.narinfo")]),
                "deploymentTarget": JSONValue(false),
            ]),
            JSONValue([
                "name": JSONValue("cached-deployment-target"),
                "cachedAt": JSONValue([JSONValue("https://cache.example/cached-deployment-target.narinfo")]),
                "deploymentTarget": JSONValue(true),
            ]),
        ]),
    ]).toString(JSONOptions.doNotEscapeSlashes));
    testDir.buildPath("shard-b", "matrix-pre.json").write(JSONValue([
        "include": JSONValue([
            JSONValue([
                "name": JSONValue("uncached-package"),
                "cachedAt": JSONValue(cast(JSONValue[]) []),
                "deploymentTarget": JSONValue(false),
            ]),
        ]),
    ]).toString(JSONOptions.doNotEscapeSlashes));

    auto outputPath = testDir.buildPath("gh-output.env");
    assert(mergeCiMatrices(MergeMatricesArgs(githubOutput: outputPath), testDir) == 0);

    const output = outputPath.readText;
    assert(output.githubOutputValue("build_matrix").matrixPackageNames == [
        "cached-deployment-target",
        "uncached-package",
    ]);
    assert(output.githubOutputValue("full_matrix").matrixPackageNames == [
        "cached-package",
        "cached-deployment-target",
        "uncached-package",
    ]);
}

@("merge ci matrices drops cached deployment targets when not publishing")
unittest
{
    import std.file : deleteme, exists, mkdirRecurse, readText, rmdirRecurse, write;

    auto testDir = deleteme ~ ".merge-ci-matrices-no-publish";
    if (testDir.exists)
        testDir.rmdirRecurse;
    scope(exit)
        if (testDir.exists)
            testDir.rmdirRecurse;

    testDir.buildPath("shard-a").mkdirRecurse;
    testDir.buildPath("shard-a", "matrix-pre.json").write(JSONValue([
        "include": JSONValue([
            JSONValue([
                "name": JSONValue("cached-deployment-target"),
                "cachedAt": JSONValue([JSONValue("https://cache.example/cached-deployment-target.narinfo")]),
                "deploymentTarget": JSONValue(true),
            ]),
            JSONValue([
                "name": JSONValue("changed-deployment-target"),
                "cachedAt": JSONValue(cast(JSONValue[]) []),
                "deploymentTarget": JSONValue(true),
            ]),
            JSONValue([
                "name": JSONValue("uncached-package"),
                "cachedAt": JSONValue(cast(JSONValue[]) []),
                "deploymentTarget": JSONValue(false),
            ]),
        ]),
    ]).toString(JSONOptions.doNotEscapeSlashes));

    auto outputPath = testDir.buildPath("gh-output.env");
    assert(mergeCiMatrices(MergeMatricesArgs(githubOutput: outputPath), testDir, false) == 0);

    const output = outputPath.readText;
    assert(output.githubOutputValue("build_matrix").matrixPackageNames == [
        "changed-deployment-target",
        "uncached-package",
    ]);
    // The cached target is still reported (comment table, Final Results).
    assert(output.githubOutputValue("full_matrix").matrixPackageNames == [
        "cached-deployment-target",
        "changed-deployment-target",
        "uncached-package",
    ]);
}

struct SummaryTableEntry_x86_64
{
    string linux;
    string darwin;
}

struct SummaryTableEntry_aarch64
{
    string darwin;
}

struct SummaryTableEntry
{
    string name;
    SummaryTableEntry_x86_64 x86_64;
    SummaryTableEntry_aarch64 aarch64;
}

mixin template CiMatrixBaseArgs()
{
    import std.conv : to;
    import std.json : parseJSON;
    import std.stdio : writeln, stderr, stdout;

    import argparse : Command, Description, NamedArgument, Placeholder, EnvFallback;

    import mcl.utils.json : fromJSON;
    import mcl.utils.cachix : cachixNixStoreUrl;
    import mcl.commands.ci_matrix : NixSystemToGHRunner;

    @(NamedArgument(["flake-attribute-path"])
        .Placeholder("flake.attr.path")
        .EnvFallback("FLAKE_ATTR_PATH")
    )
    string flakeAttrPath = "checks";

    @(NamedArgument(["max-workers"])
        .Placeholder("count")
    )
    int maxWorkers;

    @(NamedArgument(["max-memory"])
        .Placeholder("mb")
    )
    int maxMemory;

    @(NamedArgument(["is-initial"])
        .Description("Is this the initial run of the CI?")
        .EnvFallback("IS_INITIAL")
    )
    bool isInitial = true;

    // True only on the post-build comment of a live/main push, after this
    // workflow has uploaded deployment closures. A miss is then unexpected.
    // A pull request does not upload, so a miss there is a new output path.
    @(NamedArgument(["expect-published"])
        .Description("Deployment closures were published to Attic before this probe")
        .EnvFallback("EXPECT_DEPLOYMENT_PUBLISHED")
    )
    bool expectPublished = false;

    // Per-output results of this run's build jobs: a file, or a directory
    // with one file per build job (see `BuildResult`). Final Results passes
    // them so the comment shows what each build job did for each output.
    @(NamedArgument(["build-results"])
        .Placeholder("path")
        .Description("File or directory of per-output build job results")
        .EnvFallback("BUILD_RESULTS")
    )
    string buildResults;

    // `needs.build.result` in Final Results. Empty before any build ran.
    @(NamedArgument(["build-job-result"])
        .Placeholder("result")
        .Description("Overall result of the build jobs (success, failure, cancelled, skipped)")
        .EnvFallback("BUILD_JOB_RESULT")
    )
    string buildJobResult;

    @(NamedArgument(["cachix-cache"])
        .Placeholder("cache-name")
        .EnvFallback("CACHIX_CACHE")
    )
    string cachixCache;

    @(NamedArgument(["extra-cachix-caches"])
        .Placeholder("cache-name")
        .EnvFallback("EXTRA_CACHIX_CACHES")
    )
    string[] extraCachixCaches;

    @(NamedArgument(["extra-caches-urls"])
        .Placeholder("cache-url")
        .EnvFallback("EXTRA_CACHE_URLS")
    )
    string[] extraCacheUrls = ["https://cache.nixos.org"];

    string[] binaryCacheUrls() const
    {
        import std.algorithm.iteration : filter, joiner, map;
        import std.range : array, chain;
        import std.string : split;

        const string[] cachixCaches = (
            this.cachixCache.length
                ? [this.cachixCache]
                : []
        )
            .chain(this.extraCachixCaches)
            .filter!(cache => cache.length)
            .array;

        return cachixCaches
            .map!cachixNixStoreUrl
            .chain(this.extraCacheUrls.map!(urls => urls.split).joiner)
            .filter!(url => url.length)
            .array
            .to!(string[]);
    }

    @(NamedArgument(["attic-substituter"])
        .Placeholder("url")
        .EnvFallback("ATTIC_SUBSTITUTER")
    )
    string atticSubstituter;

    @(NamedArgument(["attic-auth-token"])
        .Placeholder("token")
        .EnvFallback("ATTIC_TOKEN")
    )
    string atticAuthToken;

    // Authorization header for the cache-status (narinfo) probe of one cache
    // URL. Each bearer token is scoped to its own host, so a token is never
    // transmitted to an unrelated substituter (e.g. cache.nixos.org):
    //   * the Attic ATTIC_TOKEN is sent only to the configured Attic host
    //     (derived from ATTIC_SUBSTITUTER). Required because the Attic
    //     deployment cache is private — an unauthenticated narinfo GET 401s.
    //   * the legacy Cachix token is sent only to *.cachix.org hosts.
    string[string] cacheStatusAuthHeadersForUrl(string url) const
    {
        import mcl.commands.ci_matrix : cacheUrlHost;
        import std.algorithm.searching : endsWith;

        const host = cacheUrlHost(url);
        if (this.atticAuthToken.length && this.atticSubstituter.length
            && host == cacheUrlHost(this.atticSubstituter))
            return ["Authorization": "Bearer " ~ this.atticAuthToken];
        if (this.cachixAuthToken.length && host.endsWith(".cachix.org"))
            return ["Authorization": "Bearer " ~ this.cachixAuthToken];
        return null;
    }

    @(NamedArgument(["cachix-auth-token"])
        .Placeholder("token")
        .EnvFallback("CACHIX_AUTH_TOKEN")
    )
    string cachixAuthToken;

    @(NamedArgument(["precalc-matrix"])
        .Placeholder("matrix")
        .EnvFallback("PRECALC_MATRIX")
    )
    string precalcMatrix = "";

    @(NamedArgument(["system-to-github-runner-labels"])
        .Placeholder("json")
        .Description("Mapping of Nix Systems to GitHub Runner Labels")
        .EnvFallback("SYSTEM_TO_GITHUB_RUNNER_LABELS")
    )
    string nixSystemToGHRunner;

    @(NamedArgument(["github-output"])
        .Placeholder("output")
        .Description("Output to GitHub Actions")
        .EnvFallback("GITHUB_OUTPUT")
    )
    string githubOutput;
}

@(Command("ci-matrix", "ci_matrix")
    .Description("Print a table of the cache status of each package"))
struct CiMatrixArgs
{
    mixin CiMatrixBaseArgs!();
}

@("ci matrix cache URLs do not require Cachix")
unittest
{
    auto args = CiMatrixArgs(
        cachixCache: "",
        extraCachixCaches: ["", "team-cache"],
        extraCacheUrls: ["https://attic.example/cache https://mirror.example/cache", ""],
        cachixAuthToken: "",
    );

    assert(args.binaryCacheUrls == [
        "https://team-cache.cachix.org",
        "https://attic.example/cache",
        "https://mirror.example/cache",
    ]);
    // No tokens configured -> no auth header for any URL.
    assert(args.cacheStatusAuthHeadersForUrl("https://team-cache.cachix.org") is null);
    assert(args.cacheStatusAuthHeadersForUrl("https://attic.example/cache") is null);
}

@("ci matrix cache status authorization is optional and host-scoped")
unittest
{
    auto args = CiMatrixArgs(
        cachixCache: "primary-cache",
        extraCachixCaches: [],
        extraCacheUrls: ["https://cache.nixos.org"],
        cachixAuthToken: "secret",
    );

    assert(args.binaryCacheUrls == [
        "https://primary-cache.cachix.org",
        "https://cache.nixos.org",
    ]);
    // Legacy Cachix token is sent only to *.cachix.org hosts.
    assert(args.cacheStatusAuthHeadersForUrl("https://primary-cache.cachix.org")["Authorization"] == "Bearer secret");
    assert(args.cacheStatusAuthHeadersForUrl("https://cache.nixos.org") is null);
}

@("ci matrix cache status sends ATTIC_TOKEN only to the Attic host")
unittest
{
    auto args = CiMatrixArgs(
        cachixCache: "",
        extraCachixCaches: [],
        extraCacheUrls: [
            "https://cache.nixos.org https://cache.metacraft-labs.com/metacraft-private-infrastructure"
        ],
        cachixAuthToken: "",
        atticSubstituter: "https://cache.metacraft-labs.com/metacraft-private-infrastructure",
        atticAuthToken: "attic-secret",
    );

    // The private Attic cache gets the bearer token (otherwise its narinfo
    // GET 401s); cache.nixos.org must NOT receive the Attic token.
    assert(args.cacheStatusAuthHeadersForUrl(
        "https://cache.metacraft-labs.com/metacraft-private-infrastructure"
    )["Authorization"] == "Bearer attic-secret");
    assert(args.cacheStatusAuthHeadersForUrl("https://cache.nixos.org") is null);
}

@(Command("print-table", "print_table")
    .Description("Print the build result or cache provenance of every matrix output"))
struct PrintTableArgs
{
    mixin CiMatrixBaseArgs!();
}

export int ci_matrix(CiMatrixArgs args)
{
    auto packages = args.flakeAttrPath.startsWith("mcl.shard-matrix.result.shards")
        ? nixEvalJobs(args.flakeAttrPath, args)
        : nixEvalForAllSystems(args);

    printTableForCacheStatus(packages, args);

    return 0;
}

export int print_table(PrintTableArgs args)
{
    getPrecalcMatrix(args)
        .checkCacheStatus(args)
        .printTableForCacheStatus(args);

    return 0;
}

string flakeAttr(string prefix, NixSystem system, string[] attrs...)
{
    return [prefix, system.enumToString].chain(attrs).join(".");
}

Package[] checkCacheStatus(T)(Package[] packages, auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    import std.array : appender;
    import std.parallelism : parallel;
    import mcl.utils.tui : supportsOscLinks;

    string formatCachedAtLink(size_t index, string url, bool useOscLinks)
    {
        return useOscLinks
            ? i"\033]8;;$(url)\033\\<$(index)>\033]8;;\033\\".text
            : url;
    }

    struct Output {
        string ok;
        string runner;
        @MaxWidth(3) string at;
        @MaxWidth(50) string attr;
        @MaxWidth(80) string output;
    }

    const useOscLinks = supportsOscLinks();
    foreach (ref pkg; packages.parallel) {
        // Skip cache check if already has cached URLs
        if (pkg.cachedAt.empty)
        {
            pkg.cachedAt ~= args.binaryCacheUrls
                .filter!(url => pkg.isCached(url, args.cacheStatusAuthHeadersForUrl(url)))
                .map!(url => pkg.getNarInfoUrl(url))
                .array;
        }

        Output(
            ok: !pkg.cachedAt.empty ? "✅" : "❌",
            runner: pkg.ghRunner.join(", "),
            at: pkg.cachedAt
                .enumerate
                .map!(t => formatCachedAtLink(t.index, t.value, useOscLinks))
                .join(", "),
            attr: pkg.attrPath,
            output: pkg.output,
        ).writeRecordAsTable(stderr.lockingTextWriter);
    }

    return packages;
}

static immutable string[] uselessWarnings =
    ["allowed-users", "trusted-users", "bash-prompt-prefix"].map!(
        setting => "warning: unknown setting '" ~ setting ~ "'").array ~
    [
        "warning: ignoring untrusted flake configuration setting 'extra-substituters'.",
        "warning: ignoring untrusted flake configuration setting 'extra-trusted-public-keys'.",
        "Pass '--accept-flake-config' to trust it",
        "SQLite database",
        "trace: warning: The legacy table is outdated and should not be used. We recommend using the gpt type instead.",
        "Please note that certain features, such as the test framework, may not function properly with the legacy table type.",
        "If you encounter errors similar to:",
        "error: The option `disko.devices.disk.disk1.content.partitions",
        "this is likely due to the use of the legacy table type.",
        "warning: system.stateVersion is not set, defaulting to",
        "warning: Runner registration tokens have been deprecated and disabled by default in GitLab >= 17.0.",
        "Consider migrating to runner authentication tokens by setting `services.gitlab-runner.services.codetracer.authenticationTokenConfigFile`.",
        "https://docs.gitlab.com/17.0/ee/ci/runners/new_creation_workflow.html",
        "for a migration you can follow the guide at https://github.com/nix-community/disko/blob/master/docs/table-to-gpt.md"
    ];

Package packageFromNixEvalJobsJson(
    JSONValue json,
    string flakeAttrPath,
    NixSystemToGHRunner nixSystemToRunnerLabels,
    const(string)[] deploymentTargetNames = [],
)
{
    auto sys = json["system"].fromJSON!NixSystem;
    const attr = json["attr"].str;
    // A per-system shard (`shardsPerSystem.<system>.shard-NN`) names its
    // outputs WITHOUT the `/<system>` suffix the all-systems `shards` add.
    // Restore it, so an output carries the same name whichever way it was
    // evaluated: the PR comment, Final Results, deployment-target detection
    // (`machine/<host>/<system>`) and deploy-spec's agent names all key on it.
    // `attrPath` stays the real attribute, which is what gets built.
    const perSystem = flakeAttrPath.shardsPerSystemSystem;
    const name = perSystem != "" ? attr ~ "/" ~ perSystem : attr;

    // WARN: The `isCached` property coming from `nix-eval-jobs` is
    //       insufficient as it just says if the package is cached
    //       "somewhere" (including in the local store)
    return Package(
        name: name,
        allowedToFail: false,
        attrPath: flakeAttrPath ~ "." ~ attr,
        cachedAt: [],
        system: sys,
        ghRunner: nixSystemToRunnerLabels[sys],
        derivation: json["drvPath"].str,
        output: json["outputs"]["out"].str,
        deploymentTarget: isDeployableServerMachineAttr(flakeAttrPath, name, deploymentTargetNames),
        deploymentKind: deploymentKindFor(flakeAttrPath, name, deploymentTargetNames),
    );
}

enum deployableServerMachinesAttrPath = "legacyPackages.x86_64-linux.serverMachines";

bool isShardMatrixAttrPath(string flakeAttrPath)
{
    return flakeAttrPath.startsWith("mcl.shard-matrix.result.shards");
}

enum shardsPerSystemAttrPrefix = "mcl.shard-matrix.result.shardsPerSystem.";

/// The system of a per-system shard attribute path
/// (`mcl.shard-matrix.result.shardsPerSystem.<system>.shard-NN`), or "".
string shardsPerSystemSystem(string flakeAttrPath)
{
    if (!flakeAttrPath.startsWith(shardsPerSystemAttrPrefix))
        return "";
    const rest = flakeAttrPath[shardsPerSystemAttrPrefix.length .. $];
    const dot = rest.indexOf('.');
    return dot < 0 ? rest : rest[0 .. dot];
}

@("shardsPerSystemSystem")
unittest
{
    assert("mcl.shard-matrix.result.shardsPerSystem.x86_64-linux.shard-03".shardsPerSystemSystem == "x86_64-linux");
    assert("mcl.shard-matrix.result.shardsPerSystem.aarch64-darwin".shardsPerSystemSystem == "aarch64-darwin");
    assert("mcl.shard-matrix.result.shards.shard-03".shardsPerSystemSystem == "");
    assert("legacyPackages.x86_64-linux.checks".shardsPerSystemSystem == "");
}

@("per-system shard outputs keep the all-systems name and deployment detection")
unittest
{
    const flakeAttrPath = "mcl.shard-matrix.result.shardsPerSystem.x86_64-linux.shard-03";
    auto server = `{
        "attr": "machine/gpu-node-001",
        "drvPath": "/nix/store/server.drv",
        "outputs": { "out": "/nix/store/11111111111111111111111111111111-server" },
        "system": "x86_64-linux"
    }`.parseJSON.packageFromNixEvalJobsJson(
        flakeAttrPath,
        NixSystemToGHRunner(`{ "x86_64-linux": ["self-hosted"] }`),
        ["gpu-node-001"],
    );
    // Same name an all-systems shard gives the same output ...
    assert(server.name == "machine/gpu-node-001/x86_64-linux");
    // ... but the attribute that is BUILT is the real per-system one.
    assert(server.attrPath == flakeAttrPath ~ ".machine/gpu-node-001");
    assert(server.deploymentTarget);
    assert(server.deploymentKind == "server");
}

/// The systems a CI call asked to evaluate, from `MCL_EVAL_SYSTEMS` (a JSON
/// array of Nix systems, as the reusable workflow's `build-systems` input).
/// Empty (unset, blank or `[]`) means "every system", today's behaviour.
NixSystem[] requestedEvalSystems(string raw)
{
    const trimmed = raw.strip;
    if (trimmed == "")
        return [];
    const json = parseJSON(trimmed);
    enforce(json.type == JSONType.array,
        "MCL_EVAL_SYSTEMS must be a JSON array of Nix systems, got: " ~ trimmed);
    return json.fromJSON!(NixSystem[]);
}

NixSystem[] requestedEvalSystems()
{
    import std.process : environment;
    return requestedEvalSystems(environment.get("MCL_EVAL_SYSTEMS", ""));
}

/// `systems` restricted to `requested`; `requested` empty keeps them all.
NixSystem[] restrictToEvalSystems(NixSystem[] systems, const(NixSystem)[] requested)
{
    return requested.empty
        ? systems
        : systems.filter!(s => requested.canFind(s)).array;
}

@("requestedEvalSystems / restrictToEvalSystems")
unittest
{
    import std.exception : assertThrown;

    assert(requestedEvalSystems("") == []);
    assert(requestedEvalSystems("  ") == []);
    assert(requestedEvalSystems("[]") == []);
    assert(requestedEvalSystems(`["x86_64-linux"]`) == [NixSystem.x86_64_linux]);
    assert(requestedEvalSystems(`["aarch64-darwin", "x86_64-linux"]`)
        == [NixSystem.aarch64_darwin, NixSystem.x86_64_linux]);
    assertThrown(requestedEvalSystems(`"x86_64-linux"`));

    auto all = [NixSystem.x86_64_linux, NixSystem.aarch64_darwin];
    // Nothing requested: every system, exactly as before.
    assert(all.restrictToEvalSystems([]) == all);
    assert(all.restrictToEvalSystems([NixSystem.x86_64_linux]) == [NixSystem.x86_64_linux]);
    assert(all.restrictToEvalSystems([NixSystem.aarch64_darwin]) == [NixSystem.aarch64_darwin]);
    // A system the flake does not build contributes nothing.
    assert(all.restrictToEvalSystems([NixSystem.aarch64_linux]) == []);
}

string shardMatrixMachineName(string attr)
{
    import std.string : split;

    auto parts = attr.split("/");
    return parts.length >= 3 && parts[0] == "machine"
        ? parts[1]
        : "";
}

bool isDeployableServerMachineAttr(
    string flakeAttrPath,
    string attr,
    const(string)[] deploymentTargetNames = [],
)
{
    if (flakeAttrPath == deployableServerMachinesAttrPath
        || flakeAttrPath.startsWith(deployableServerMachinesAttrPath ~ "."))
        return true;

    if (!flakeAttrPath.isShardMatrixAttrPath)
        return false;

    if (attr == "serverMachines" || attr.startsWith("serverMachines/"))
        return true;

    return attr.shardMatrixMachineName != ""
        && deploymentTargetNames.canFind(attr.shardMatrixMachineName);
}

string deploymentKindFor(string flakeAttrPath, string attr, const(string)[] deploymentTargetNames = [])
{
    return isDeployableServerMachineAttr(flakeAttrPath, attr, deploymentTargetNames) ? "server" : "";
}

@("packageFromNixEvalJobsJson")
unittest
{
    {
        auto testJSON = `{
            "attr": "home/bean-desktop",
            "attrPath": [ "home/bean-desktop" ],
            "cacheStatus": "notBuilt",
            "drvPath": "/nix/store/jp7qgm9mgikksypzljrbhmxa31xmmq1x-home-manager-generation.drv",
            "inputDrvs": {
                "/nix/store/0hkqmn0z40yx89kd5wgfjxzqckvjkiw3-home-manager-files.drv": [ "out" ],
                "/nix/store/0khqc4m8jrv5gkg2jwf5xz46bkmz2qxl-dconf-keys.json.drv": [ "out" ],
                "/nix/store/5rydfkrpd5vdpz4qxsypivxwy9y6z8gl-bash-5.2p26.drv": [ "out" ],
                "/nix/store/7vgw0fqilqwa9l26arqpym1l4iisgff1-stdenv-linux.drv": [ "out" ],
                "/nix/store/96ji6f4cijfc23jz98x45xm1dvzz5hq8-activation-script.drv": [ "out" ],
                "/nix/store/m60vlf9j0g8y82avg5x90nbg554wshva-home-manager-path.drv": [ "out" ]
            },
            "isCached": false,
            "name": "home-manager-generation",
            "outputs": {
                "out": "/nix/store/30qrziyj0vbg6n43bbh08ql0xbnsy76d-home-manager-generation"
            },
            "system": "x86_64-linux"
        }`.parseJSON;

        auto testPackage = testJSON.packageFromNixEvalJobsJson(
            "legacyPackages.x86_64-linux.mcl.matrix.shards.0",
            // TODO: uncomment when `NixSystemToGHRunner` stops being a `string`
            // [NixSystem.x86_64_linux: ["self-hosted"]],
            NixSystemToGHRunner("{ \"x86_64-linux\": [\"self-hosted\"] }"),
        );
        assert(testPackage == Package(
            name: "home/bean-desktop",
            allowedToFail: false,
            attrPath: "legacyPackages.x86_64-linux.mcl.matrix.shards.0.home/bean-desktop",
            system: NixSystem.x86_64_linux,
            ghRunner: ["self-hosted"],
            derivation: "/nix/store/jp7qgm9mgikksypzljrbhmxa31xmmq1x-home-manager-generation.drv",
            output: "/nix/store/30qrziyj0vbg6n43bbh08ql0xbnsy76d-home-manager-generation",
        ));

        assert(
            testPackage.getNarInfoUrl("https://binary-cache.internal") ==
            "https://binary-cache.internal/30qrziyj0vbg6n43bbh08ql0xbnsy76d.narinfo"
        );
    }
}

@("deployment target metadata is limited to serverMachines")
unittest
{
    const deploymentTargetNames = [
        "bare-metal-001",
        "gpu-node-001",
        "gpu-node-002",
        "gpu-node-003",
        "app-node-002",
        "app-node-003",
        "example-site-server",
    ];

    assert(isDeployableServerMachineAttr(
        "legacyPackages.x86_64-linux.serverMachines",
        "app-server-01"
    ));
    assert(isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "serverMachines/app-server-01/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/gpu-node-001/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/example-site-server/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/app-node-002/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/bare-metal-001/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(!isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/elitsa-dimitrova-001/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(!isDeployableServerMachineAttr(
        "mcl.shard-matrix.result.shards.shard-42",
        "machine/usb-drive/x86_64-linux",
        deploymentTargetNames,
    ));
    assert(!isDeployableServerMachineAttr(
        "legacyPackages.x86_64-linux.checks",
        "machine/gpu-node-001/x86_64-linux",
        deploymentTargetNames,
    ));

    auto server = `{
        "attr": "machine/gpu-node-001/x86_64-linux",
        "drvPath": "/nix/store/server.drv",
        "outputs": { "out": "/nix/store/11111111111111111111111111111111-server" },
        "system": "x86_64-linux"
    }`.parseJSON.packageFromNixEvalJobsJson(
        "mcl.shard-matrix.result.shards.shard-42",
        NixSystemToGHRunner(`{ "x86_64-linux": ["self-hosted"] }`),
        deploymentTargetNames,
    );
    assert(server.deploymentTarget);
    assert(server.deploymentKind == "server");

    auto workstation = `{
        "attr": "machine/elitsa-dimitrova-001/x86_64-linux",
        "drvPath": "/nix/store/workstation.drv",
        "outputs": { "out": "/nix/store/22222222222222222222222222222222-workstation" },
        "system": "x86_64-linux"
    }`.parseJSON.packageFromNixEvalJobsJson(
        "mcl.shard-matrix.result.shards.shard-42",
        NixSystemToGHRunner(`{ "x86_64-linux": ["self-hosted"] }`),
        deploymentTargetNames,
    );
    assert(!workstation.deploymentTarget);
    assert(workstation.deploymentKind == "");

    auto installMedia = `{
        "attr": "machine/usb-drive/x86_64-linux",
        "drvPath": "/nix/store/install-media.drv",
        "outputs": { "out": "/nix/store/33333333333333333333333333333333-install-media" },
        "system": "x86_64-linux"
    }`.parseJSON.packageFromNixEvalJobsJson(
        "mcl.shard-matrix.result.shards.shard-42",
        NixSystemToGHRunner(`{ "x86_64-linux": ["self-hosted"] }`),
        deploymentTargetNames,
    );
    assert(!installMedia.deploymentTarget);
    assert(installMedia.deploymentKind == "");

    Package[] matrixPackages = [server, workstation, installMedia];
    auto matrix = JSONValue([
        "include": JSONValue(matrixPackages.map!toJSON.array),
    ]);
    assert(matrix["include"][0]["deploymentTarget"].boolean);
    assert(matrix["include"][0]["deploymentKind"].str == "server");
    assert(!matrix["include"][1]["deploymentTarget"].boolean);
    assert(matrix["include"][1]["deploymentKind"].str == "");
    assert(!matrix["include"][2]["deploymentTarget"].boolean);
    assert(matrix["include"][2]["deploymentKind"].str == "");
}

Package[] nixEvalJobs(T)(string flakeAttrPath, auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    Package[] result = [];

    bool hasError = false;

    // nix-eval-jobs' `--max-memory-size` is a PER-WORKER limit, so passing
    // the whole machine's available memory lets N workers use N times what the
    // job has. In a memory-capped runner container that is a cgroup OOM kill
    // of nix-eval-jobs (and the runner with it), not a slow eval.
    const budget = evalWorkerBudget(getAvailableMemoryMB(args),
        getNixEvalWorkerCount(args), args.maxWorkers != 0);
    int maxMemoryMB = budget.perWorkerMB;
    int maxWorkers = budget.workers;

    const nixArgs = [
        "nix-eval-jobs", "--quiet", "--option", "warn-dirty", "false",
        "--check-cache-status", "--gc-roots-dir", gcRootsDir, "--workers",
        maxWorkers.to!string, "--max-memory-size", maxMemoryMB.to!string,
        "--flake", rootDir ~ "#" ~ flakeAttrPath
    ];
    const deploymentTargetNames = flakeAttrPath.isShardMatrixAttrPath
        ? getDeployableServerMachineNames()
        : [];

    const commandString = nixArgs.join(" ");

    tracef("%-(%s %)", nixArgs);

    auto pipes = pipeProcess(nixArgs, Redirect.stdout | Redirect.stderr);

    void logWarning(const char[] msg)
    {
        warningf("Command `%s` stderr:\n---\n%s\n---", commandString, msg);
    }

    void logError(const char[] msg)
    {
        errorf("Command `%s` failed with error:\n---\n%s\n---", commandString, msg);
    }

    // Drain stderr while streaming stdout: see forEachStdoutLineDrainingStderr.
    bool errorsReported = false;
    const stderrLines = forEachStdoutLineDrainingStderr(pipes, (line) {
        auto json = parseJSON(line);

        if (auto err = "error" in json)
        {
            logError((*err).str);
            errorsReported = true;
            return;
        }

        Package pkg = json.packageFromNixEvalJobsJson(
            flakeAttrPath,
            NixSystemToGHRunner(args.nixSystemToGHRunner),
            deploymentTargetNames,
        );

        pkg = checkCacheStatus([pkg], args)[0];

        result ~= pkg;
    });

    const stderrLogs = stderrLines
        .filter!(line => !uselessWarnings.any!(w => line.canFind(w)))
        .join("\n");

    if (stderrLogs.strip != "")
        logWarning(stderrLogs);

    int status = wait(pipes.pid);

    enforce(status == 0 && !errorsReported, "Command `%s` failed with status %s".fmt(commandString, status));

    return result;
}

string[] getDeployableServerMachineNames(string flakeRef = rootDir)
{
    return nix.eval!JSONValue(flakeRef ~ "#" ~ deployableServerMachinesAttrPath, [
            "--apply",
            "builtins.attrNames",
        ])
        .ifThrown(parseJSON("[]"))
        .fromJSON!(string[]);
}

NixSystem[] getSupportedSystems(string flakeRef = ".")
{
    import std.path : isValidPath, absolutePath, buildNormalizedPath;

    if (flakeRef.isValidPath) {
        flakeRef = flakeRef.absolutePath.buildNormalizedPath;
    }

    // The leading `.` makes the attribute path absolute. Without it `nix eval`
    // first tries `packages.<system>.mcl...`, and in a flake whose
    // `packages.<system>.mcl` throws (this repo's rename tombstone) that throw
    // is fatal instead of falling through to the top-level `mcl.shard-matrix`
    // output. The eval then "fails", we fall back to every system, and the
    // runner lookup for a system the caller never mapped dies with a
    // RangeError.
    return nix.eval!JSONValue(flakeRef ~ `#.mcl.shard-matrix.systemsToBuild`)
        .ifThrown(nix.eval!JSONValue(flakeRef ~ `#legacyPackages`, [
            "--apply",
            `builtins.attrNames`
        ]))
        .ifThrown(JSONValue([ currentSystem.enumToString ]))
        .fromJSON!(NixSystem[])
        // A caller that builds only some systems evaluates only those
        // (MCL_EVAL_SYSTEMS; see `requestedEvalSystems`).
        .restrictToEvalSystems(requestedEvalSystems);
}

Package[] nixEvalForAllSystems(T)(auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    const systems = getSupportedSystems();

    infof("Evaluating flake for: %s", systems);

    if (systems.empty)
        return [];

    return systems.map!(system =>
            flakeAttr(args.flakeAttrPath, system)
                .nixEvalJobs(args)
        )
        .reduce!((a, b) => a ~ b)
        .array
        .sort!((a, b) => a.name < b.name)
        .array;
}

/// How far ONE attribute can grow a nix-eval-jobs worker past its
/// `--max-memory-size`. That limit is only checked after an attribute
/// finishes, so a worker's peak is the limit plus the growth of the attribute
/// it is on. Measured on infra's `live` eval-matrix shard-03 in a 24 GiB
/// runner container (gpu-server-001, 2026-10-29): under a 3 GiB limit the
/// workers sat at 3.9, 5.3, 6.7 and 7.3 GiB when the cgroup OOM killer fired,
/// three attempts in a row.
///
/// Raised to 12 GiB on 2026-11-18: infra's `check/home-net-nm-profile`
/// (seven NixOS configurations extended with a module, plus negative
/// controls, in one attribute) peaks at 12.0 GiB in a FRESH worker under a
/// 1405 MiB limit (nix-eval-jobs, `--workers 1`, cgroup MemoryPeak, no
/// swap). With 6 GiB, a 20 GiB container got 2 workers and was OOM-killed on
/// that attribute (infra#2394, eval-matrix shard-07 on nixos-ci-bare-003).
/// A container smaller than about 14 GiB cannot evaluate that attribute
/// with any worker count.
enum evalAttrGrowthMB = 12_288;

/// Lowest `--max-memory-size` handed to a worker. Below this a worker would
/// restart (and re-load the flake) after nearly every attribute.
enum evalWorkerMinLimitMB = 1024;

struct EvalWorkerBudget
{
    int workers;
    int perWorkerMB;
}

/// Split the memory available to this job across nix-eval-jobs workers.
/// Plans for 3/4 of `availableMB` and sizes each worker for its restart limit
/// plus `evalAttrGrowthMB`, the overshoot of the attribute it is on. Unless
/// the worker count was pinned, reduces the count so that every worker fits
/// with at least `evalWorkerMinLimitMB` of limit.
EvalWorkerBudget evalWorkerBudget(int availableMB, int workers, bool workersPinned)
{
    import std.algorithm.comparison : clamp, max;

    enum minFootprintMB = evalWorkerMinLimitMB + evalAttrGrowthMB;
    const planMB = max(availableMB * 3 / 4, minFootprintMB);
    int n = workers < 1 ? 1 : workers;
    if (!workersPinned)
        n = clamp(planMB / minFootprintMB, 1, n);
    return EvalWorkerBudget(n, max(planMB / n - evalAttrGrowthMB, evalWorkerMinLimitMB));
}

@("evalWorkerBudget")
unittest
{
    // 64 GiB container (hms's generic slots), 6 CPUs: 3 workers that
    // restart past 4 GiB, each peaking near 16 GiB, 48 GiB together.
    assert(evalWorkerBudget(65_536, 6, false) == EvalWorkerBudget(3, 4096));
    // 24 GiB container (the GPU hosts' generic and deploy-pipeline slots):
    // 1 worker that restarts past 6 GiB, so it peaks near 18 GiB.
    assert(evalWorkerBudget(24_576, 6, false) == EvalWorkerBudget(1, 6144));
    // 20 GiB container (nixos-ci-bare-002/003): 1 worker. With the old 6 GiB
    // growth this was 2 workers at 1405 MiB, which OOM-killed at 20 GiB.
    assert(evalWorkerBudget(20_480, 6, false) == EvalWorkerBudget(1, 3072));
    // 12 GiB container: 1 worker at the floor.
    assert(evalWorkerBudget(12_288, 6, false) == EvalWorkerBudget(1, 1024));
    // 10 GiB container: the same.
    assert(evalWorkerBudget(10_240, 6, false) == EvalWorkerBudget(1, 1024));
    // A large host keeps the CPU-derived count and splits memory across it.
    assert(evalWorkerBudget(300_000, 8, false) == EvalWorkerBudget(8, 15_837));
    // A pinned worker count is kept; the limit falls to the floor.
    assert(evalWorkerBudget(12_288, 6, true) == EvalWorkerBudget(6, 1024));
    // Tiny or unknown memory still yields one worker with a floor.
    assert(evalWorkerBudget(0, 8, false) == EvalWorkerBudget(1, 1024));
}

int getNixEvalWorkerCount(T)(auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    return args.maxWorkers == 0 ? (threadsPerCPU() < 8 ? threadsPerCPU() : 8) : args.maxWorkers;
}

@("getNixEvalWorkerCount")
unittest
{
    CiMatrixArgs args;
    args.maxWorkers = 0;
    assert(getNixEvalWorkerCount(args) == (threadsPerCPU() < 8 ? threadsPerCPU() : 8));

    args.maxWorkers = 4;
    assert(getNixEvalWorkerCount(args) == 4);
}

int getAvailableMemoryMB(T)(auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    if (args.maxMemory != 0)
        return args.maxMemory;

    version (linux)
    {
        int free = "/proc/meminfo".readText
            .splitLines
            .find!(a => a.indexOf("MemFree") != -1)
            .front
            .split[1].to!int;
        int cached = "/proc/meminfo".readText
            .splitLines
            .find!(a => a.indexOf("Cached") != -1 && a.indexOf("SwapCached") == -1)
            .front
            .split[1].to!int;
        int buffers = "/proc/meminfo".readText
            .splitLines
            .find!(a => a.indexOf("Buffers") != -1)
            .front
            .split[1].to!int;
        int shmem = "/proc/meminfo".readText
            .splitLines
            .find!(a => a.indexOf("Shmem:") != -1)
            .front
            .split[1].to!int;
        const meminfoMB = (free + cached + buffers - shmem) / 1024;
        // /proc/meminfo is the cgroup's view only where something (lxcfs, as
        // in the incus runner containers) virtualises it. In a plain
        // container or a systemd slice it is the HOST's memory, and sizing
        // workers to that is a cgroup OOM kill. Clamp to the cgroup's limit.
        const cgroupMB = cgroupMemoryHeadroomMB(
            "/proc/self/cgroup".readText.ifThrown(""), "/sys/fs/cgroup");
        return cgroupMB < 0 || cgroupMB > meminfoMB ? meminfoMB : cgroupMB;
    }
    else version (OSX)
    {
        vm_statistics64_data_t vmStats;
        mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
        vm_size_t pageSize;

        auto host = mach_host_self();

        if (host_page_size(host, &pageSize) != KERN_SUCCESS)
            throw new Exception("Failed to get page size");

        if (host_statistics64(host, HOST_VM_INFO64, &vmStats, &count) != KERN_SUCCESS)
            throw new Exception("Failed to get VM statistics");

        // Available memory: free + inactive + speculative (pages that can be reclaimed)
        ulong availablePages = vmStats.free_count + vmStats.inactive_count + vmStats.purgeable_count + vmStats.speculative_count;
        ulong availableBytes = availablePages * pageSize;
        return cast(int)(availableBytes / (1024 * 1024));
    }
    else
    {
        static assert(false, "getAvailableMemoryMB not implemented for this platform");
    }
}

/// The memory left under the tightest cgroup v2 `memory.max` on the path from
/// this process's cgroup up to the root, in MiB, or -1 when no ancestor sets a
/// limit (or cgroup v2 is not mounted at `root`). `procSelfCgroup` is the
/// content of /proc/self/cgroup; only its v2 line (`0::/path`) is read.
int cgroupMemoryHeadroomMB(string procSelfCgroup, string root)
{
    import std.algorithm.comparison : min;
    import std.path : buildNormalizedPath;

    string rel = null;
    foreach (line; procSelfCgroup.splitLines)
        if (line.startsWith("0::"))
            rel = line[3 .. $].strip;
    if (rel is null)
        return -1;

    long best = -1;
    for (string dir = buildNormalizedPath(root, "." ~ rel);; dir = dir.dirName)
    {
        const maxText = buildPath(dir, "memory.max").readText.ifThrown("").strip;
        if (maxText.length && maxText != "max")
        {
            const limit = maxText.to!long.ifThrown(-1L);
            const current = buildPath(dir, "memory.current").readText.ifThrown("0")
                .strip.to!long.ifThrown(0L);
            if (limit >= 0)
            {
                const headroom = limit > current ? limit - current : 0;
                best = best < 0 ? headroom : min(best, headroom);
            }
        }
        if (dir.length <= root.length || dir == root)
            break;
    }
    return best < 0 ? -1 : cast(int)(best / (1024 * 1024));
}

@("cgroupMemoryHeadroomMB")
unittest
{
    import std.file : tempDir, rmdirRecurse;

    const root = buildPath(tempDir, "mcl-cgroup-test");
    if (root.exists)
        rmdirRecurse(root);
    scope (exit)
        if (root.exists)
            rmdirRecurse(root);
    mkdirRecurse(buildPath(root, "outer/job"));
    // The job's own cgroup has no limit; its parent caps it at 20 GiB, of
    // which 4 GiB is in use.
    write(buildPath(root, "outer/job/memory.max"), "max\n");
    write(buildPath(root, "outer/memory.max"), "21474836480\n");
    write(buildPath(root, "outer/memory.current"), "4294967296\n");
    assert(cgroupMemoryHeadroomMB("0::/outer/job\n", root) == 16_384);
    // No v2 line, or no limit anywhere.
    assert(cgroupMemoryHeadroomMB("1:name=systemd:/x\n", root) == -1);
    assert(cgroupMemoryHeadroomMB("0::/\n", root) == -1);
}

@("getAvailableMemoryMB")
unittest
{
    CiMatrixArgs args;
    args.maxMemory = 0;
    assert(getAvailableMemoryMB(args) > 0);

    args.maxMemory = 1024;
    assert(getAvailableMemoryMB(args) == 1024);
}

void saveCachixDeploySpec(Package[] packages)
{
    // TODO: check if we really need to filter out the cached packages
    auto agents = packages
        .filter!(pkg => pkg.cachedAt.empty)
        .map!(pkg => JSONValue([
            "package": pkg.name,
            "out": pkg.output,
        ]))
        .array;
    auto resPath = resultDir.buildPath("cachix-deploy-spec.json");
    resPath.write(JSONValue(agents).toString(JSONOptions.doNotEscapeSlashes));
}

@("saveCachixDeploySpec")
unittest
{
    import std.file : rmdirRecurse;

    createResultDirs();
    saveCachixDeploySpec(cast(Package[]) testPackageArray);
    JSONValue deploySpec = parseJSON(resultDir.buildPath("cachix-deploy-spec.json").readText);
    assert(testPackageArray[1].name == deploySpec[0]["package"].str);
    assert(testPackageArray[1].output == deploySpec[0]["out"].str);
}

void saveGHCIMatrix(T)(Package[] packages, auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    auto matrix = JSONValue([
        "include": JSONValue(packages.map!toJSON.array)
    ]);
    string resPath = rootDir.buildPath(args.isInitial ? "matrix-pre.json" : "matrix-post.json");
    resPath.write(JSONValue(matrix).toString(JSONOptions.doNotEscapeSlashes));
}

@("saveGHCIMatrix")
unittest
{
    import std.file : rmdirRecurse;

    createResultDirs();
    CiMatrixArgs args;
    args.isInitial = false;
    saveGHCIMatrix(cast(Package[]) testPackageArray, args);
    JSONValue matrix = rootDir
        .buildPath(args.isInitial ? "matrix-pre.json" : "matrix-post.json")
        .readText
        .parseJSON;
    assert(testPackageArray[0].name == matrix["include"][0]["name"].str);
}

/// How the build job that owned a flake output ended for that output.
enum BuildOutcome
{
    /// `nix build` of the output succeeded.
    passed,
    /// `nix build` of the output failed.
    failed,
    /// The job ended before its Build step reached the output.
    notBuilt,
}

/// One flake output's result in a `build` job of
/// `reusable-flake-checks-ci-matrix.yml`. Each build job writes one
/// tab-separated row per output it owns:
///
///     <run attempt> <system> <attribute> <name> <pass|fail|not-built> <job status>
///
/// `Final Results` collects the rows of every build job and passes them to
/// print-table (`BUILD_RESULTS`), so the comment reports what each build
/// job actually did instead of guessing it from a cache probe.
struct BuildResult
{
    uint attempt;
    string system;
    string attrPath;
    string name;
    BuildOutcome outcome;
    string jobStatus;
}

alias BuildResults = BuildResult[string];

string buildResultKey(string system, string attrPath)
{
    return system ~ "\t" ~ attrPath;
}

const(BuildResult)* buildResultFor(const BuildResults results, in Package pkg)
{
    return buildResultKey(pkg.system.enumToString, pkg.attrPath) in results;
}

BuildResults parseBuildResults(string text)
{
    import std.array : split;

    BuildResults results;
    foreach (line; text.splitLines.filter!(line => line.strip.length))
    {
        const fields = line.split("\t");
        if (fields.length < 5)
        {
            warningf("Ignoring malformed build result row: %s", line);
            continue;
        }

        BuildOutcome outcome;
        switch (fields[4])
        {
            case "pass": outcome = BuildOutcome.passed; break;
            case "fail": outcome = BuildOutcome.failed; break;
            case "not-built": outcome = BuildOutcome.notBuilt; break;
            default:
                warningf("Ignoring build result row with unknown outcome: %s", line);
                continue;
        }

        const row = BuildResult(
            attempt: fields[0].to!uint.ifThrown(0u),
            system: fields[1],
            attrPath: fields[2],
            name: fields[3],
            outcome: outcome,
            jobStatus: fields.length > 5 ? fields[5] : "",
        );
        const key = buildResultKey(row.system, row.attrPath);
        // A re-run attempt supersedes an earlier one. Within one attempt, no
        // other row for the same output hides a failure.
        if (auto seen = key in results)
            if (seen.attempt > row.attempt
                || (seen.attempt == row.attempt && row.outcome != BuildOutcome.failed))
                continue;
        results[key] = row;
    }
    return results;
}

/// Reads build result rows from a file, or from every file under a directory
/// (one artifact per build job). An empty path means none were passed.
BuildResults loadBuildResults(string path)
{
    import std.file : isDir;

    if (path.empty)
        return null;
    if (!path.exists)
    {
        warningf("Build results '%s' do not exist; no output has a build result", path);
        return null;
    }
    return path.isDir
        ? path.dirEntries(SpanMode.depth)
            .filter!(entry => entry.isFile)
            .map!(entry => entry.name.readText)
            .join("\n")
            .parseBuildResults
        : path.readText.parseBuildResults;
}

@("parseBuildResults")
unittest
{
    const results = parseBuildResults(
        "1\tx86_64-linux\tchecks.x86_64-linux.a\ta\tfail\tfailure\n"
        ~ "2\tx86_64-linux\tchecks.x86_64-linux.a\ta\tpass\tsuccess\n"
        ~ "\n"
        ~ "1\taarch64-darwin\tchecks.aarch64-darwin.a\ta\tpass\tfailure\n"
        ~ "1\taarch64-darwin\tchecks.aarch64-darwin.a\ta\tfail\tfailure\n"
        ~ "1\taarch64-darwin\tchecks.aarch64-darwin.a\ta\tpass\tfailure\n"
        ~ "1\tx86_64-linux\tchecks.x86_64-linux.b\tb\tnot-built\tcancelled\n"
        ~ "malformed row\n"
        ~ "1\tx86_64-linux\tchecks.x86_64-linux.c\tc\tmaybe\tsuccess\n"
    );
    assert(results.length == 3);
    // The re-run attempt replaces the first attempt's failure.
    assert(results[buildResultKey("x86_64-linux", "checks.x86_64-linux.a")].outcome == BuildOutcome.passed);
    // Within one attempt a pass never hides a failure.
    assert(results[buildResultKey("aarch64-darwin", "checks.aarch64-darwin.a")].outcome == BuildOutcome.failed);
    const notBuilt = results[buildResultKey("x86_64-linux", "checks.x86_64-linux.b")];
    assert(notBuilt.outcome == BuildOutcome.notBuilt);
    assert(notBuilt.jobStatus == "cancelled");
    assert(buildResultKey("x86_64-linux", "checks.x86_64-linux.c") !in results);
}

/// Links to the narinfo of the evaluated output path in each cache that
/// holds it. The output path is fixed by the evaluated derivation, so a hit is
/// that derivation's own output, not an older build of the same attribute.
string cacheProvenance(in Package pkg)
{
    return pkg.cachedAt
        .map!(url => "[%s](%s)".fmt(url.cacheUrlHost, url))
        .join(", ");
}

/// The result cell of one flake output on one system. A build result comes
/// first: it is what the build job did. Without one, a cache hit is shown with
/// its provenance. Only a build job's own failure is labelled failed.
string outputStatus(in Package pkg, const(BuildResult)* result, string buildJobResult)
{
    const allowedToFail = pkg.allowedToFail ? " (allowed to fail)" : "";
    const alsoCached = pkg.cachedAt.empty ? "" : "; in cache: " ~ pkg.cacheProvenance;

    if (result !is null)
    {
        final switch (result.outcome)
        {
            case BuildOutcome.passed:
                return "✅ built and passed" ~ alsoCached;
            case BuildOutcome.failed:
                return "❌ build failed" ~ allowedToFail;
            case BuildOutcome.notBuilt:
                return result.jobStatus == "failure"
                    ? "❌ build job failed before building it" ~ allowedToFail
                    : "⚠️ not built: build job " ~ (result.jobStatus.empty ? "ended" : result.jobStatus)
                        ~ " before building it";
        }
    }

    return !pkg.cachedAt.empty
        ? "✅ cached: " ~ pkg.cacheProvenance
        : buildJobResult.empty
            ? "⏳ to be built"
            : "⚠️ no build result recorded (build jobs: " ~ buildJobResult ~ ")";
}

/// The cell of one deployment closure on one system. A closure is published
/// only on a live push, so a miss before it is expected. After it, a miss is
/// reported, but it is not a failed build unless the build job said so.
string deploymentClosureStatus(const(Package)* pkg, const(BuildResult)* result, bool expectPublished)
{
    if (pkg is null)
        return "🚫 not supported";

    if (!pkg.cachedAt.empty)
        return fmt!"✅ in Attic %-(%s%||%)"(
            pkg.cachedAt
                .enumerate()
                .map!(t => "[<%s>](%s)".fmt(t.index, t.value))
        );

    if (result !is null && result.outcome == BuildOutcome.failed)
        return "❌ build failed";
    if (result !is null && result.outcome == BuildOutcome.notBuilt && result.jobStatus == "failure")
        return "❌ build job failed before building it";

    const built = result !is null && result.outcome == BuildOutcome.passed;
    return expectPublished
        ? (built
            ? "⚠️ built, not found in Attic after publish"
            : "⚠️ not found in Attic after publish; no build result")
        : (built ? "not in Attic yet (✅ built)" : "not in Attic yet");
}

SummaryTableEntry[] convertNixEvalToTableSummary(
    const Package[] packages,
    bool expectPublished,
    const BuildResults results = null,
)
{
    import std.algorithm : uniq;

    return packages
        .filter!(pkg => pkg.deploymentTarget)
        .map!(pkg => pkg.name.to!string)
        .array
        .sort
        .uniq
        .map!((name) {
            string status(NixSystem system)
            {
                auto found = packages.find!(
                    pkg => pkg.deploymentTarget && pkg.name == name && pkg.system == system);
                const(Package)* pkg = found.empty ? null : &found[0];
                return deploymentClosureStatus(
                    pkg, pkg is null ? null : results.buildResultFor(*pkg), expectPublished);
            }

            return SummaryTableEntry(
                name,
                SummaryTableEntry_x86_64(status(NixSystem.x86_64_linux), status(NixSystem.x86_64_darwin)),
                SummaryTableEntry_aarch64(status(NixSystem.aarch64_darwin)),
            );
        })
        .array;
}

@("convertNixEvalToTableSummary/deploymentClosureStatus")
unittest
{
    auto published = Package(
        name: "testPackage",
        cachedAt: ["https://testPackage.com"],
        system: NixSystem.x86_64_linux,
        deploymentTarget: true,
    );
    auto ignored = Package(
        name: "testPackage2",
        system: NixSystem.aarch64_darwin,
    );
    auto missing = Package(
        name: "changed-host",
        attrPath: "serverMachines.changed-host",
        system: NixSystem.x86_64_linux,
        deploymentTarget: true,
    );

    auto tableSummary = convertNixEvalToTableSummary(
        [published, ignored, missing],
        expectPublished: false
    );
    assert(tableSummary.length == 2);
    assert(tableSummary[0].name == "changed-host");
    assert(tableSummary[0].x86_64.linux == "not in Attic yet");
    assert(tableSummary[1].name == "testPackage");
    assert(tableSummary[1].x86_64.linux == "✅ in Attic [<0>](https://testPackage.com)");
    assert(tableSummary[1].x86_64.darwin == "🚫 not supported");
    assert(tableSummary[1].aarch64.darwin == "🚫 not supported");

    // The cache probe alone never labels a closure failed.
    tableSummary = convertNixEvalToTableSummary([missing], expectPublished: true);
    assert(tableSummary.length == 1);
    assert(tableSummary[0].x86_64.linux == "⚠️ not found in Attic after publish; no build result");

    tableSummary = convertNixEvalToTableSummary([missing], expectPublished: true,
        "1\tx86_64-linux\tserverMachines.changed-host\tchanged-host\tpass\tsuccess".parseBuildResults);
    assert(tableSummary[0].x86_64.linux == "⚠️ built, not found in Attic after publish");

    tableSummary = convertNixEvalToTableSummary([missing], expectPublished: true,
        "1\tx86_64-linux\tserverMachines.changed-host\tchanged-host\tfail\tfailure".parseBuildResults);
    assert(tableSummary[0].x86_64.linux == "❌ build failed");

    assert(convertNixEvalToTableSummary([ignored], expectPublished: false).empty);
}

/// The sticky matrix comment. It lists every output the matrix evaluated, on
/// each of its systems, with the build job's result or the cache provenance
/// of the evaluated output path (metacraft-pm
/// spec/Testing/Nix-Catalog-CI-Output-Inventory.md: no header-only or
/// placeholder comment). Deployment closures follow in their own section.
string renderGHCIComment(
    const Package[] packages,
    const BuildResults results,
    bool expectPublished,
    string buildJobResult,
)
{
    auto order = iota(packages.length).array;
    order.sort!((a, b) => packages[a].name != packages[b].name
        ? packages[a].name < packages[b].name
        : packages[a].system < packages[b].system);

    string comment = "## Flake outputs\n\n";
    comment ~= packages.empty
        ? "⚠️ This matrix evaluated no outputs.\n"
        : "Every output this matrix evaluated, on each system. "
            ~ "A built output shows its build job's result. "
            ~ "A cached output links the narinfo of its evaluated output path "
            ~ "in each cache that holds it, so it needed no build.\n\n"
            ~ "| output | system | attribute | result |\n"
            ~ "| ------ | ------ | --------- | ------ |\n"
            ~ order
                .map!(index => packages[index])
                .map!(pkg => "| %s | `%s` | `%s` | %s |\n".fmt(
                    pkg.name,
                    pkg.system.enumToString,
                    pkg.attrPath,
                    outputStatus(pkg, results.buildResultFor(pkg), buildJobResult)))
                .join;

    const closures = convertNixEvalToTableSummary(packages, expectPublished, results);
    if (!closures.empty)
    {
        comment ~= "\n## Deployment closures in Attic\n\n"
            ~ "Only host closures this workflow publishes are listed. "
            ~ "A closure already in Attic is unchanged. "
            ~ "One that is absent has a new output path, or was never published. "
            ~ "A pull request does not upload it. "
            ~ "After a live publish, a missing row is unexpected.";
        comment ~= "\n\n| package | `x86_64-linux` | `x86_64-darwin` | `aarch64-darwin` |";
        comment ~= "\n| ------- | -------------- | --------------- | ---------------- |";
        comment ~= closures.map!(
            pkg => "\n| " ~ pkg.name ~ " | " ~ pkg.x86_64.linux ~ " | " ~ pkg.x86_64.darwin ~ " | " ~ pkg.aarch64.darwin ~ " |")
            .join("");
        comment ~= "\n";
    }

    return comment;
}

void saveGHCIComment(string comment)
{
    import std.path : buildNormalizedPath;

    auto outputPath = rootDir.buildNormalizedPath("comment.md");
    write(outputPath, comment);
    infof("Wrote GitHub comment file to '%s'", outputPath);
}

version (unittest)
{
    string renderTestComment(
        const Package[] packages,
        string buildResultRows,
        bool expectPublished = false,
        string buildJobResult = "success",
    )
    {
        return renderGHCIComment(
            packages, buildResultRows.parseBuildResults, expectPublished, buildJobResult);
    }

    /// The table row of `attrPath` on `system`, or "" when it is not listed.
    string commentRow(string comment, string system, string attrPath)
    {
        auto rows = comment.splitLines.find!(
            line => line.indexOf("| `" ~ system ~ "` | `" ~ attrPath ~ "` |") != -1);
        return rows.empty ? "" : rows.front;
    }

    // A catalog flake such as nix-nim-development: no deployment closures,
    // on both supported systems.
    Package[] catalogOutputs()
    {
        return [
            Package(name: "langserver", attrPath: "checks.x86_64-linux.langserver",
                system: NixSystem.x86_64_linux,
                output: "/nix/store/0aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-langserver"),
            Package(name: "langserver", attrPath: "checks.aarch64-darwin.langserver",
                system: NixSystem.aarch64_darwin,
                output: "/nix/store/0bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-langserver"),
            Package(name: "chronos", attrPath: "checks.x86_64-linux.chronos",
                cachedAt: ["https://cache.nixos.org/0ccccccccccccccccccccccccccccccc.narinfo"],
                system: NixSystem.x86_64_linux,
                output: "/nix/store/0ccccccccccccccccccccccccccccccc-chronos"),
            Package(name: "chronos", attrPath: "checks.aarch64-darwin.chronos",
                cachedAt: ["https://cache.nixos.org/0ddddddddddddddddddddddddddddddd.narinfo"],
                system: NixSystem.aarch64_darwin,
                output: "/nix/store/0ddddddddddddddddddddddddddddddd-chronos"),
        ];
    }

    enum catalogBuildResults =
        "1\tx86_64-linux\tchecks.x86_64-linux.langserver\tlangserver\tpass\tsuccess\n"
        ~ "1\taarch64-darwin\tchecks.aarch64-darwin.langserver\tlangserver\tpass\tsuccess\n";
}

@("print-table lists every output of a matrix without deployment closures")
unittest
{
    createResultDirs();
    const resultsDir = resultDir.buildPath("print-table-catalog-build-results");
    mkdirRecurse(resultsDir);
    // One file per build job, as Final Results downloads them.
    resultsDir.buildPath("x86_64-linux.tsv").write(catalogBuildResults.splitLines[0] ~ "\n");
    resultsDir.buildPath("aarch64-darwin.tsv").write(catalogBuildResults.splitLines[1] ~ "\n");

    PrintTableArgs args;
    args.precalcMatrix = "precalculated";
    args.githubOutput = resultDir.buildPath("print-table-catalog-test.env");
    args.buildResults = resultsDir;
    args.buildJobResult = "success";

    printTableForCacheStatus(catalogOutputs, args);

    const comment = rootDir.buildPath("comment.md").readText;
    assert(comment.indexOf("no deployment closures") == -1, comment);
    foreach (pkg; catalogOutputs)
        assert(comment.commentRow(pkg.system.enumToString, pkg.attrPath) != "",
            pkg.attrPath ~ " missing from:\n" ~ comment);
    foreach (system; ["x86_64-linux", "aarch64-darwin"])
    {
        assert(comment.commentRow(system, "checks." ~ system ~ ".langserver")
            .indexOf("✅ built and passed") != -1, comment);
    }
    assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.chronos").indexOf(
        "✅ cached: [cache.nixos.org](https://cache.nixos.org/0ccccccccccccccccccccccccccccccc.narinfo)") != -1,
        comment);
    assert(comment.commentRow("aarch64-darwin", "checks.aarch64-darwin.chronos").indexOf(
        "✅ cached: [cache.nixos.org](https://cache.nixos.org/0ddddddddddddddddddddddddddddddd.narinfo)") != -1,
        comment);
}

@("print-table never labels a built uncached output failed")
unittest
{
    // Uncached after a live publish: the probe misses, but the build passed.
    auto closure = Package(name: "host/x86_64-linux", attrPath: "serverMachines.host",
        system: NixSystem.x86_64_linux, deploymentTarget: true,
        output: "/nix/store/0eeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-host");
    const comment = renderTestComment(
        catalogOutputs ~ closure,
        catalogBuildResults ~ "1\tx86_64-linux\tserverMachines.host\thost/x86_64-linux\tpass\tsuccess\n",
        expectPublished: true,
    );

    assert(comment.indexOf("❌") == -1, comment);
    assert(comment.commentRow("x86_64-linux", "serverMachines.host").indexOf("✅ built and passed") != -1, comment);
    assert(comment.indexOf("| host/x86_64-linux | ⚠️ built, not found in Attic after publish |") != -1, comment);
    foreach (system; ["x86_64-linux", "aarch64-darwin"])
        assert(comment.commentRow(system, "checks." ~ system ~ ".langserver")
            .indexOf("✅ built and passed") != -1, comment);
}

@("print-table labels an output failed when its build job failed")
unittest
{
    auto closure = Package(name: "host/x86_64-linux", attrPath: "serverMachines.host",
        system: NixSystem.x86_64_linux, deploymentTarget: true,
        output: "/nix/store/0eeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-host");
    auto unreached = Package(name: "nimble", attrPath: "checks.x86_64-linux.nimble",
        system: NixSystem.x86_64_linux,
        output: "/nix/store/0fffffffffffffffffffffffffffffff-nimble");
    const comment = renderTestComment(
        catalogOutputs ~ closure ~ unreached,
        "1\tx86_64-linux\tchecks.x86_64-linux.langserver\tlangserver\tfail\tfailure\n"
        ~ "1\taarch64-darwin\tchecks.aarch64-darwin.langserver\tlangserver\tpass\tsuccess\n"
        ~ "1\tx86_64-linux\tserverMachines.host\thost/x86_64-linux\tfail\tfailure\n"
        ~ "1\tx86_64-linux\tchecks.x86_64-linux.nimble\tnimble\tnot-built\tfailure\n",
        expectPublished: false,
        buildJobResult: "failure",
    );

    assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.langserver")
        .indexOf("❌ build failed") != -1, comment);
    assert(comment.commentRow("aarch64-darwin", "checks.aarch64-darwin.langserver")
        .indexOf("✅ built and passed") != -1, comment);
    assert(comment.commentRow("x86_64-linux", "serverMachines.host")
        .indexOf("❌ build failed") != -1, comment);
    assert(comment.indexOf("| host/x86_64-linux | ❌ build failed |") != -1, comment);
    assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.nimble")
        .indexOf("❌ build job failed before building it") != -1, comment);
    // Cached outputs of a failed run are still cached, not failed.
    assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.chronos")
        .indexOf("✅ cached") != -1, comment);
}

@("print-table shows the cache provenance of a cached output")
unittest
{
    auto cachedTwice = Package(name: "default", attrPath: "checks.x86_64-linux.default",
        cachedAt: [
            "https://cache.nixos.org/01111111111111111111111111111111.narinfo",
            "https://cache.metacraft-labs.com/metacraft-private-infrastructure/01111111111111111111111111111111.narinfo",
        ],
        system: NixSystem.x86_64_linux,
        output: "/nix/store/01111111111111111111111111111111-default");
    // No build job ran: everything was cached.
    const comment = renderTestComment([cachedTwice], "", false, "success");

    assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.default") ==
        "| default | `x86_64-linux` | `checks.x86_64-linux.default` | ✅ cached: "
        ~ "[cache.nixos.org](https://cache.nixos.org/01111111111111111111111111111111.narinfo), "
        ~ "[cache.metacraft-labs.com](https://cache.metacraft-labs.com/metacraft-private-infrastructure/01111111111111111111111111111111.narinfo) |",
        comment);
}

@("print-table writes no placeholder-only comment when outputs exist")
unittest
{
    foreach (buildJobResult; ["", "success", "skipped"])
    {
        const comment = renderTestComment(catalogOutputs, "", false, buildJobResult);
        assert(comment.indexOf("no deployment closures") == -1, comment);
        assert(comment.indexOf("evaluated no outputs") == -1, comment);
        assert(comment.indexOf("| output | system | attribute | result |") != -1, comment);
        foreach (pkg; catalogOutputs)
            assert(comment.commentRow(pkg.system.enumToString, pkg.attrPath) != "", comment);
        // Uncached and without a build result: pending, never failed.
        assert(comment.commentRow("x86_64-linux", "checks.x86_64-linux.langserver")
            .indexOf(buildJobResult.empty ? "⏳ to be built" : "⚠️ no build result recorded") != -1, comment);
        assert(comment.indexOf("❌") == -1, comment);
    }

    const empty = renderTestComment([], "");
    assert(empty.indexOf("evaluated no outputs") != -1, empty);
}

@("renderGHCIComment keeps the deployment closure section")
unittest
{
    auto closure = Package(name: "host/x86_64-linux", attrPath: "serverMachines.host",
        cachedAt: ["https://cache.metacraft-labs.com/infra/0e.narinfo"],
        system: NixSystem.x86_64_linux, deploymentTarget: true);
    const comment = renderTestComment(catalogOutputs ~ closure, catalogBuildResults);
    assert(comment.indexOf("## Deployment closures in Attic") != -1, comment);
    assert(comment.indexOf("| host/x86_64-linux | ✅ in Attic [<0>](https://cache.metacraft-labs.com/infra/0e.narinfo) | 🚫 not supported | 🚫 not supported |") != -1, comment);
    assert(comment.indexOf("cachix") == -1 && comment.indexOf("Cachix") == -1, comment);

    assert(renderTestComment(catalogOutputs, catalogBuildResults)
        .indexOf("Deployment closures") == -1);
}

void printTableForCacheStatus(T)(Package[] packages, auto ref T args)
    if (is(T == CiMatrixArgs) || is(T == PrintTableArgs) || is(T == CiArgs) || is(T == DeploySpecArgs))
{
    createResultDirs();

    if (args.precalcMatrix == "")
    {
        saveGHCIMatrix(packages, args);
    }
    saveCachixDeploySpec(packages);
    saveGHCIComment(renderGHCIComment(
        packages,
        loadBuildResults(args.buildResults),
        args.expectPublished,
        args.buildJobResult,
    ));

    const outputPath = args.githubOutput
        ? args.githubOutput
        : resultDir.buildPath("gh-output.env");

    appendGHCIBuildOutput(packages, outputPath);
}

void appendGHCIBuildOutput(Package[] packages, string outputPath,
    bool rebuildCachedDeploymentTargets = rebuildCachedDeploymentTargetsFromEnv)
{
    const buildMatrixLine = "build_matrix=" ~ JSONValue([
        "include": JSONValue(packages
            .filter!(pkg => pkg.shouldIncludeInBuildMatrix(rebuildCachedDeploymentTargets))
            .map!toJSON.array)
    ]).toString(JSONOptions.doNotEscapeSlashes) ~ "\n";

    const fullMatrixLine = "full_matrix=" ~ JSONValue([
        "include": JSONValue(packages.map!toJSON.array)
    ]).toString(JSONOptions.doNotEscapeSlashes) ~ "\n";

    appendGitHubOutput(outputPath, buildMatrixLine ~ fullMatrixLine);
}

void appendGitHubOutput(string outputPath, string content)
{
    const outputDir = outputPath.dirName;
    if (outputDir != "" && outputDir != "." && !outputDir.exists)
        outputDir.mkdirRecurse;
    if (!outputPath.exists)
        outputPath.write("");
    outputPath.append(content);
}

// Extract the host[:port] from a cache URL ("https://host/path" -> "host").
// Used to scope cache-status auth headers to the matching host only.
string cacheUrlHost(string url)
{
    string s = url;
    foreach (scheme; ["https://", "http://"])
    {
        if (s.startsWith(scheme))
        {
            s = s[scheme.length .. $];
            break;
        }
    }
    const slash = s.indexOf('/');
    return slash >= 0 ? s[0 .. slash] : s;
}

@("ci_matrix.cacheUrlHost")
unittest
{
    assert(cacheUrlHost("https://cache.metacraft-labs.com/metacraft-private-infrastructure") == "cache.metacraft-labs.com");
    assert(cacheUrlHost("https://cache.nixos.org") == "cache.nixos.org");
    assert(cacheUrlHost("http://127.0.0.1:8080/x") == "127.0.0.1:8080");
}

bool isCached(in Package pkg, string binaryCacheHttpEndpoint, in string[string] httpHeaders = null)
{
    import std.algorithm : canFind;
    import std.string : lineSplitter;
    import std.net.curl : CurlException, HTTP, httpGet = get, HTTPStatusException;
    import core.time : dur;

    auto http = HTTP();
    // Without these timeouts a single slow / unresponsive cache server
    // blocks the entire `ci-matrix` cache-status sweep indefinitely.
    // ``checkCacheStatus`` iterates packages in parallel and calls
    // ``isCached`` per (package, cache URL), so one stuck narinfo GET
    // can hang the whole shard-matrix step until GitHub Actions kills
    // the job at its 6 h hard ceiling (observed on PRs against
    // ``nix-blockchain-development`` and on the same repo's main
    // branch CI -- ``Generate Shard Matrix`` consistently times out
    // at 6 h with orphan ``nix-eval-jobs`` and ``.mcl-devops-wrapped``
    // processes still running).  Cap each request at 10 s to connect
    // and 30 s of total transfer time so a single misbehaving
    // narinfo lookup degrades gracefully instead of taking down the
    // whole pipeline.
    http.connectTimeout = dur!"seconds"(10);
    http.dataTimeout = dur!"seconds"(30);
    foreach (name, value; httpHeaders)
        http.addRequestHeader(name, value);

    try
    {
        return pkg.getNarInfoUrl(binaryCacheHttpEndpoint)
            .httpGet(http)
            .lineSplitter
            .canFind("StorePath: " ~ pkg.output);
    }
    catch (HTTPStatusException e)
    {
        if (cacheProbeHttpStatusIsMiss(e.status))
            return false;
        else
            throw e;
    }
    catch (CurlException)
    {
        return false;
    }
}

bool cacheProbeHttpStatusIsMiss(long status) pure nothrow @safe
{
    // Cache lookup is an optimisation: if a cache rejects, rate-limits, or
    // otherwise cannot answer a narinfo request, the safe result is "not
    // proven cached" so CI builds the output.  An HTTP cache failure must not
    // abort matrix generation and skip the build entirely.
    return status >= 400 && status < 600;
}

@("cache probe HTTP failures are cache misses")
unittest
{
    foreach (status; [401L, 403L, 404L, 429L, 500L, 503L])
        assert(cacheProbeHttpStatusIsMiss(status));

    assert(!cacheProbeHttpStatusIsMiss(200));
    assert(!cacheProbeHttpStatusIsMiss(302));
}

@("isCached")
unittest
{
    const nixosCacheEndpoint = "https://cache.nixos.org/";
    const storePathHash = "mdb034kf7sq6g03ric56jxr4a7043l41";
    const storePath = "/nix/store/" ~ storePathHash ~ "-hello-2.12.1";

    auto testPackage = Package(
        output: storePath,
    );

    assert(testPackage.isCached(
        binaryCacheHttpEndpoint: nixosCacheEndpoint,
        httpHeaders: string[string].init,
    ));

    testPackage.output ~= "non-existant";
    assert(!testPackage.isCached(
        binaryCacheHttpEndpoint: nixosCacheEndpoint,
        httpHeaders: string[string].init,
    ));

    assert(!testPackage.isCached(
        binaryCacheHttpEndpoint: "http://127.0.0.1:1",
        httpHeaders: string[string].init,
    ));
}

/// `@<path>` reads the matrix from a file. A whole CI matrix outgrew the
/// 128 KiB Linux limit on one argv/env string (MAX_ARG_STRLEN), so passing it
/// inline as PRECALC_MATRIX failed the runner's exec of the step's shell with
/// "Argument list too long" (devops-modules, 2026-10-09).
string resolvePrecalcMatrix(string value)
{
    import std.file : readText;

    if (value == "")
        return `{"include": []}`;
    if (value.length > 1 && value[0] == '@')
        return readText(value[1 .. $]);
    return value;
}

Package[] getPrecalcMatrix(T)(auto ref T args)
    if (is(T == PrintTableArgs) || is(T == DeploySpecArgs))
{
    return parseJSON(resolvePrecalcMatrix(args.precalcMatrix))["include"].array
        .map!(fromJSON!Package).array;
}

@("resolvePrecalcMatrix reads @file, passes inline JSON through, defaults empty")
unittest
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.process : thisProcessID;
    import std.conv : to;

    auto path = buildPath(tempDir, "mcl-precalc-matrix-" ~ thisProcessID.to!string ~ ".json");
    scope (exit) remove(path);
    // Larger than MAX_ARG_STRLEN (128 KiB): exactly what failed inline.
    string big = `{"include": [`;
    foreach (i; 0 .. 4000)
        big ~= (i ? "," : "") ~ `{"name": "pkg-` ~ i.to!string ~ `-padding-padding"}`;
    big ~= `]}`;
    assert(big.length > 128 * 1024);
    path.write(big);
    assert(resolvePrecalcMatrix("@" ~ path) == big);
    assert(resolvePrecalcMatrix(`{"include":[]}`) == `{"include":[]}`);
    assert(resolvePrecalcMatrix("") == `{"include": []}`);
}

@(Command("merge-ci-matrices", "merge_ci_matrices")
    .Description("Merge downloaded matrix-pre.json artifacts and emit GitHub outputs"))
struct MergeMatricesArgs
{
    @(NamedArgument(["github-output"])
        .Placeholder("output")
        .Description("Output to GitHub Actions")
        .EnvFallback("GITHUB_OUTPUT")
    )
    string githubOutput;
}

export int merge_ci_matrices(MergeMatricesArgs args)
{
    return mergeCiMatrices(args);
}

int mergeCiMatrices(MergeMatricesArgs args, string searchRoot = ".",
    bool rebuildCachedDeploymentTargets = rebuildCachedDeploymentTargetsFromEnv)
{
    import std.algorithm : sort;
    import std.file : isFile;

    auto matrixFiles = dirEntries(searchRoot, "matrix-pre.json", SpanMode.depth)
        .filter!(entry => entry.isFile)
        .array
        .sort!((a, b) => a.name < b.name);

    if (matrixFiles.length == 0)
    {
        stderr.writeln("No matrix-pre.json artifacts found");
        return 1;
    }

    JSONValue[] filteredInclude;
    JSONValue[] fullInclude;
    infof("%s=%s", rebuildCachedDeploymentTargetsEnv, rebuildCachedDeploymentTargets);

    foreach (entry; matrixFiles)
    {
        infof("Found matrix file: %s", entry.name);
        auto json = entry.name.readText.parseJSON;

        if (json.type != JSONType.object || !("include" in json) || json["include"].type != JSONType.array)
        {
            warningf("Skipping file with unexpected shape: %s", entry.name);
            continue;
        }

        foreach (pkg; json["include"].array)
        {
            fullInclude ~= pkg;
            if (pkg.type == JSONType.object
                && pkg.shouldIncludeInBuildMatrix(rebuildCachedDeploymentTargets))
                filteredInclude ~= pkg;
        }
    }

    auto matrix = JSONValue([
        "include": JSONValue(filteredInclude)
    ]);

    auto fullMatrix = JSONValue([
        "include": JSONValue(fullInclude)
    ]);

    const matrixStr = matrix.toString(JSONOptions.doNotEscapeSlashes);
    const fullMatrixStr = fullMatrix.toString(JSONOptions.doNotEscapeSlashes);

    auto outputPath = args.githubOutput;
    if (outputPath == "")
    {
        createResultDirs();
        outputPath = resultDir.buildPath("gh-output.env");
    }

    outputPath.append("build_matrix=" ~ matrixStr ~ "\n");
    outputPath.append("full_matrix=" ~ fullMatrixStr ~ "\n");

    writeln("---");
    writeln("Matrix:");
    writeln(matrixStr);
    writeln("---\n");

    writeln("---");
    writeln("Full Matrix:");
    writeln(fullMatrixStr);
    writeln("---");

    return 0;
}
