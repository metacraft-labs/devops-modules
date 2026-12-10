module mcl.utils.deploy_manifest;

import std.algorithm : canFind, map, sort;
import std.array : array, join, split;
import std.conv : to;
import std.file : deleteme, exists, mkdir, readText, remove, rmdirRecurse, tempDir,
    write;
import std.json : JSONOptions, JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath;
import std.string : strip;
import std.typecons : Nullable;
import std.uuid : randomUUID;

import mcl.utils.deployment_events : ClosureSummary, storePathHash, utcTimestamp;
import mcl.utils.process : ProcessInputRunner, ProcessResult, ProcessRunner,
    runProcessCapture, runProcessWithInputCapture;

enum manifestSignatureAlgorithm = "openssh-signature-v1";
enum manifestSignatureNamespace = "mcl-deployment-manifest";

// The allowed-signers principal manifests are signed as, unless the verifier
// is configured with another one (--manifest-principal).
enum defaultManifestPrincipal = "mcl-deployment";

// Whether `principal` is one literal allowed-signers name. The verifier
// writes it into an allowed_signers file and passes it to `ssh-keygen -I`,
// where whitespace ends a field, `,` separates a list, `*` and `?` are
// wildcards and `!` negates: a principal has none of them.
bool isLiteralManifestPrincipal(string principal)
{
    import std.algorithm : all;

    return principal != "" && principal.all!(ch => (ch >= 'a' && ch <= 'z')
        || (ch >= 'A' && ch <= 'Z')
        || (ch >= '0' && ch <= '9')
        || ch == '.' || ch == '_' || ch == '-' || ch == '@' || ch == '+');
}

struct ManifestHealthCheck
{
    string name;
    string kind = "command";
    string target;
    ulong timeoutSeconds = 30;
}

struct ManifestSubstituter
{
    string url;
    string trustedPublicKey;
}

struct ManifestBuildRequest
{
    string deploymentId;
    string target;
    string system = "x86_64-linux";
    string gitRevision;
    ulong sequence;
    string desiredSystemPath;
    Nullable!ClosureSummary closure;
    ManifestSubstituter[] substituters;
    string availabilityMode = "none";
    bool requiredBeforeActivation;
    ManifestHealthCheck[] healthChecks;
    string rollbackMode = "manual";
    ulong rollbackMaxAttempts;
    string onHealthCheckFailure = "mark-failed";
    JSONValue supersededState = JSONValue(null);
    string currentState = "accepted";
}

struct ManifestSigningRequest
{
    string keyPath;
    string keyId;
}

string canonicalJson(JSONValue value)
{
    final switch (value.type)
    {
        case JSONType.object:
            auto keys = value.object.keys.array.sort.array;
            return "{" ~ keys
                .map!(key => JSONValue(key).toString(JSONOptions.doNotEscapeSlashes)
                    ~ ":" ~ canonicalJson(value.object[key]))
                .join(",") ~ "}";
        case JSONType.array:
            return "[" ~ value.array.map!(item => canonicalJson(item)).array.join(",") ~ "]";
        case JSONType.string:
        case JSONType.integer:
        case JSONType.uinteger:
        case JSONType.float_:
        case JSONType.true_:
        case JSONType.false_:
        case JSONType.null_:
            return value.toString(JSONOptions.doNotEscapeSlashes);
    }
}

JSONValue manifestWithClearedSignature(JSONValue manifest)
{
    auto unsigned = manifest.toString(JSONOptions.doNotEscapeSlashes).parseJSON;
    JSONValue[string] signature = [
        "algorithm": JSONValue(signatureAlgorithm(manifest)),
        "keyId": JSONValue(signatureKeyId(manifest)),
        "signature": JSONValue(""),
    ];
    unsigned.object["manifestSignature"] = JSONValue(signature);
    return unsigned;
}

string canonicalManifestPayload(JSONValue manifest)
{
    return canonicalJson(manifestWithClearedSignature(manifest));
}

string signatureAlgorithm(JSONValue manifest)
{
    if (manifest.type == JSONType.object)
        if (auto sig = "manifestSignature" in manifest.object)
            if (sig.type == JSONType.object)
                if (auto algorithm = "algorithm" in sig.object)
                    return algorithm.str;
    return manifestSignatureAlgorithm;
}

string signatureKeyId(JSONValue manifest)
{
    if (manifest.type == JSONType.object)
        if (auto sig = "manifestSignature" in manifest.object)
            if (sig.type == JSONType.object)
                if (auto keyId = "keyId" in sig.object)
                    return keyId.str;
    return "";
}

string manifestSignature(JSONValue manifest)
{
    if (manifest.type == JSONType.object)
        if (auto sig = "manifestSignature" in manifest.object)
            if (sig.type == JSONType.object)
                if (auto signature = "signature" in sig.object)
                    return signature.str;
    return "";
}

string manifestTarget(JSONValue manifest) => manifest["target"]["name"].str;
string manifestSystem(JSONValue manifest) => manifest["target"]["system"].str;
string manifestDeploymentId(JSONValue manifest) => manifest["deploymentId"].str;
string manifestDesiredSystemPath(JSONValue manifest) => manifest["desiredSystemPath"].str;
ulong manifestSequence(JSONValue manifest) => manifest["sequence"].integer.to!ulong;

JSONValue buildManifest(ManifestBuildRequest request)
{
    auto closure = request.closure.isNull
        ? ClosureSummary(
            count: 1,
            totalBytes: Nullable!ulong(0),
            rootHashes: [storePathHash(request.desiredSystemPath)],
        )
        : request.closure.get;

    JSONValue[string] closureJson = [
        "count": JSONValue(cast(long) closure.count),
        "totalBytes": closure.totalBytes.isNull
            ? JSONValue(0)
            : JSONValue(cast(long) closure.totalBytes.get),
        "rootHashes": JSONValue(closure.rootHashes.map!(hash => JSONValue(hash)).array),
    ];

    JSONValue[] substituters = request.substituters
        .map!(substituter => JSONValue([
            "url": JSONValue(substituter.url),
            "trustedPublicKey": JSONValue(substituter.trustedPublicKey),
        ]))
        .array;

    JSONValue[] healthChecks = request.healthChecks
        .map!(check => JSONValue([
            "name": JSONValue(check.name),
            "kind": JSONValue(check.kind),
            "target": JSONValue(check.target),
            "timeoutSeconds": JSONValue(cast(long) check.timeoutSeconds),
        ]))
        .array;

    JSONValue[string] manifest = [
        "schemaVersion": JSONValue(1),
        "deploymentId": JSONValue(request.deploymentId),
        "target": JSONValue([
            "name": JSONValue(request.target),
            "system": JSONValue(request.system),
        ]),
        "gitRevision": JSONValue(request.gitRevision),
        "sequence": JSONValue(cast(long) request.sequence),
        "manifestSignature": JSONValue([
            "algorithm": JSONValue(manifestSignatureAlgorithm),
            "keyId": JSONValue(""),
            "signature": JSONValue(""),
        ]),
        "desiredSystemPath": JSONValue(request.desiredSystemPath),
        "cacheRequirements": JSONValue([
            "closure": JSONValue(closureJson),
            "substituters": JSONValue(substituters),
            "availability": JSONValue([
                "mode": JSONValue(request.availabilityMode),
                "requiredBeforeActivation": JSONValue(request.requiredBeforeActivation),
            ]),
        ]),
        "healthChecks": JSONValue(healthChecks),
        "rollbackPolicy": JSONValue([
            "mode": JSONValue(request.rollbackMode),
            "maxAttempts": JSONValue(cast(long) request.rollbackMaxAttempts),
            "onHealthCheckFailure": JSONValue(request.onHealthCheckFailure),
        ]),
        "currentState": JSONValue(request.currentState),
        "supersededState": request.supersededState,
        "retryTimestamps": JSONValue(JSONValue[].init),
    ];

    return JSONValue(manifest);
}

JSONValue signManifest(
    JSONValue manifest,
    ManifestSigningRequest request,
    ProcessRunner runProcess = null,
)
{
    import std.exception : enforce;

    ProcessResult defaultRunner(string[] args) { return runProcessCapture(args); }
    auto runner = runProcess is null ? &defaultRunner : runProcess;
    enforce(request.keyPath != "", "A manifest signing key is required.");
    enforce(request.keyPath.exists, "Manifest signing key does not exist: " ~ request.keyPath);

    auto keyId = request.keyId == "" ? request.keyPath.baseName : request.keyId;
    auto unsigned = manifestWithClearedSignature(manifest);
    unsigned.object["manifestSignature"] = JSONValue([
        "algorithm": JSONValue(manifestSignatureAlgorithm),
        "keyId": JSONValue(keyId),
        "signature": JSONValue(""),
    ]);

    auto payload = canonicalJson(unsigned);
    auto temp = tempDir.buildPath("mcl-manifest-sign-" ~ randomUUID.toString);
    temp.mkdir;
    auto payloadPath = temp.buildPath("payload.json");
    auto sigPath = payloadPath ~ ".sig";
    scope(exit) if (temp.exists) temp.rmdirRecurse;

    payloadPath.write(payload);
    auto result = runner([
        "ssh-keygen", "-Y", "sign",
        "-f", request.keyPath,
        "-n", manifestSignatureNamespace,
        payloadPath,
    ]);
    enforce(result.succeeded, "Manifest signing failed: " ~ result.stderr.strip);

    auto signed = manifest.toString(JSONOptions.doNotEscapeSlashes).parseJSON;
    signed.object["manifestSignature"] = JSONValue([
        "algorithm": JSONValue(manifestSignatureAlgorithm),
        "keyId": JSONValue(keyId),
        "signature": JSONValue(sigPath.readText),
    ]);
    return signed;
}

// Verifies `manifest` against configured trust only: the trusted public key
// or the allowed signers file, and the `principal` the signature must be made
// as. The manifest's keyId is signed data, not configuration: it has to name
// exactly that principal, and it reaches neither the allowed signers file nor
// ssh-keygen.
bool verifyManifestSignature(
    JSONValue manifest,
    string trustedPublicKey,
    string allowedSignersPath,
    string principal = defaultManifestPrincipal,
    ProcessInputRunner runProcessWithInput = null,
)
{
    import std.exception : enforce;

    ProcessResult defaultRunner(string[] args, string input)
    {
        return runProcessWithInputCapture(args, input);
    }
    auto runner = runProcessWithInput is null
        ? &defaultRunner
        : runProcessWithInput;

    enforce(isLiteralManifestPrincipal(principal),
        "The manifest principal must be one literal allowed-signers name "
        ~ "(letters, digits, '.', '_', '-', '@', '+').");
    enforce(signatureAlgorithm(manifest) == manifestSignatureAlgorithm,
        "Unsupported manifest signature algorithm: " ~ signatureAlgorithm(manifest));
    enforce(signatureKeyId(manifest) != "", "Manifest signature keyId is missing.");
    enforce(manifestSignature(manifest) != "", "Manifest signature is missing.");
    enforce(trustedPublicKey != "" || allowedSignersPath != "",
        "A trusted manifest public key or allowed signers file is required.");

    // A manifest that claims any other signer is not signed by the
    // configured principal, whatever its signature proves.
    if (signatureKeyId(manifest) != principal)
        return false;

    auto temp = tempDir.buildPath("mcl-manifest-verify-" ~ randomUUID.toString);
    temp.mkdir;
    auto sigPath = temp.buildPath("signature.sig");
    auto allowedPath = allowedSignersPath == "" ? temp.buildPath("allowed-signers") : allowedSignersPath;
    scope(exit)
    {
        if (temp.exists) temp.rmdirRecurse;
    }

    sigPath.write(manifestSignature(manifest));
    if (allowedSignersPath == "")
        allowedPath.write(principal ~ " " ~ trustedPublicKey.strip ~ "\n");

    auto result = runner([
        "ssh-keygen", "-Y", "verify",
        "-f", allowedPath,
        "-I", principal,
        "-n", manifestSignatureNamespace,
        "-s", sigPath,
    ], canonicalManifestPayload(manifest));

    return result.succeeded;
}

ManifestHealthCheck parseHealthCommand(string spec)
{
    auto parts = spec.split("|");
    if (parts.length != 3)
        throw new Exception("Health command must use NAME|TIMEOUT_SECONDS|COMMAND.");
    return ManifestHealthCheck(
        name: parts[0],
        kind: "command",
        target: parts[2],
        timeoutSeconds: parts[1].to!ulong,
    );
}

@("test_canonical_manifest_payload_clears_only_signature")
unittest
{
    auto manifest = buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-1",
        target: "target-1",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-system",
    ));
    manifest.object["manifestSignature"] = JSONValue([
        "algorithm": JSONValue(manifestSignatureAlgorithm),
        "keyId": JSONValue("key"),
        "signature": JSONValue("not-signed"),
    ]);

    auto payload = canonicalManifestPayload(manifest);
    assert(payload.canFind(`"keyId":"key"`));
    assert(payload.canFind(`"signature":""`));
    assert(!payload.canFind("not-signed"));
}

@("test_manifest_signature_verification_uses_canonical_payload")
unittest
{
    auto manifest = buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-1",
        target: "target-1",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-system",
    ));
    auto signed = manifest;
    signed.object["manifestSignature"] = JSONValue([
        "algorithm": JSONValue(manifestSignatureAlgorithm),
        "keyId": JSONValue("test-key"),
        "signature": JSONValue("signed-payload"),
    ]);

    bool verified;
    ProcessResult fakeVerify(string[] command, string input)
    {
        verified = command[0] == "ssh-keygen"
            && command.canFind("-Y")
            && command.canFind("verify")
            && input == canonicalManifestPayload(signed);
        return ProcessResult(verified ? 0 : 1, "", "");
    }

    assert(signed.verifyManifestSignature("ssh-ed25519 AAAATEST test", "",
        principal: "test-key", runProcessWithInput: &fakeVerify));
    assert(verified);
}

@("test_manifest_signature_rejects_tampered_payload")
unittest
{
    auto base = deleteme ~ ".manifest-signature-tamper";
    auto keyPath = base ~ ".ed25519";
    scope(exit)
    {
        foreach (path; [base, keyPath, keyPath ~ ".pub"])
            if (path.exists) path.remove;
    }

    auto keygen = runProcessCapture([
        "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
    ]);
    assert(keygen.succeeded, keygen.stderr);

    auto manifest = buildManifest(ManifestBuildRequest(
        deploymentId: "deploy-1",
        target: "target-1",
        gitRevision: "0123456789abcdef0123456789abcdef01234567",
        sequence: 1,
        desiredSystemPath: "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-system",
    ));
    auto signed = signManifest(manifest, ManifestSigningRequest(
        keyPath: keyPath,
        keyId: "deploy-test",
    ));
    auto publicKey = (keyPath ~ ".pub").readText.strip;
    assert(signed.verifyManifestSignature(publicKey, "", principal: "deploy-test"));

    auto tamperedPath = signed.toString(JSONOptions.doNotEscapeSlashes).parseJSON;
    tamperedPath.object["desiredSystemPath"] =
        JSONValue("/nix/store/1123456789abcdfghijklmnpqrsvwxyz-system");
    assert(!tamperedPath.verifyManifestSignature(publicKey, "", principal: "deploy-test"));

    auto tamperedTarget = signed.toString(JSONOptions.doNotEscapeSlashes).parseJSON;
    auto target = tamperedTarget.object["target"];
    target.object["name"] = JSONValue("target-2");
    tamperedTarget.object["target"] = target;
    assert(!tamperedTarget.verifyManifestSignature(publicKey, "", principal: "deploy-test"));

    auto tamperedKeyId = signed.toString(JSONOptions.doNotEscapeSlashes).parseJSON;
    auto signature = tamperedKeyId.object["manifestSignature"];
    signature.object["keyId"] = JSONValue("other-principal");
    tamperedKeyId.object["manifestSignature"] = signature;
    assert(!tamperedKeyId.verifyManifestSignature(publicKey, "", principal: "deploy-test"));
    assert(!tamperedKeyId.verifyManifestSignature(publicKey, "", principal: "other-principal"));
}

version (unittest)
{
    // A throwaway ed25519 signing key; returns its public key line.
    private string generateTestSigningKey(string keyPath)
    {
        auto keygen = runProcessCapture([
            "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", keyPath,
        ]);
        assert(keygen.succeeded, keygen.stderr);
        return (keyPath ~ ".pub").readText.strip;
    }

    private JSONValue testDeploymentManifest()
    {
        return buildManifest(ManifestBuildRequest(
            deploymentId: "deploy-1",
            target: "target-1",
            gitRevision: "0123456789abcdef0123456789abcdef01234567",
            sequence: 1,
            desiredSystemPath: "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-system",
        ));
    }
}

@("test_manifest_keyid_naming_a_key_does_not_make_that_key_trusted")
unittest
{
    auto base = deleteme ~ ".manifest-keyid-names-key-" ~ randomUUID.toString;
    auto trustedKey = base ~ ".trusted";
    auto untrustedKey = base ~ ".untrusted";
    auto allowedSigners = base ~ ".allowed-signers";
    scope(exit)
    {
        foreach (path; [trustedKey, trustedKey ~ ".pub", untrustedKey, untrustedKey ~ ".pub",
                allowedSigners])
            if (path.exists) path.remove;
    }

    auto trustedPublicKey = generateTestSigningKey(trustedKey);
    // "ssh-ed25519 AAAA...": the other key, without its comment.
    auto untrustedKeyMaterial = generateTestSigningKey(untrustedKey).split(" ")[0 .. 2].join(" ");
    allowedSigners.write("mcl-deployment " ~ trustedPublicKey ~ "\n");

    // Signed with a key nobody configured, whose keyId spells an
    // allowed-signers entry for that key under a wildcard principal.
    foreach (keyId; [
        "* " ~ untrustedKeyMaterial,
        "*\t" ~ untrustedKeyMaterial,
        "mcl-deployment,* " ~ untrustedKeyMaterial,
    ])
    {
        auto forged = signManifest(testDeploymentManifest(), ManifestSigningRequest(
            keyPath: untrustedKey,
            keyId: keyId,
        ));
        assert(!forged.verifyManifestSignature(trustedPublicKey, ""), keyId);
        assert(!forged.verifyManifestSignature("", allowedSigners), keyId);
    }
}

@("test_manifest_keyid_other_than_the_principal_is_rejected")
unittest
{
    auto base = deleteme ~ ".manifest-keyid-principal-" ~ randomUUID.toString;
    auto trustedKey = base ~ ".trusted";
    auto allowedSigners = base ~ ".allowed-signers";
    scope(exit)
    {
        foreach (path; [trustedKey, trustedKey ~ ".pub", allowedSigners])
            if (path.exists) path.remove;
    }

    auto trustedPublicKey = generateTestSigningKey(trustedKey);
    allowedSigners.write("mcl-deployment " ~ trustedPublicKey ~ "\n");

    // Signed by the trusted key, but not as the principal the verifier is
    // configured for (mcl-deployment by default): another name, a pattern,
    // a list, or the principal with whitespace in or around it.
    foreach (keyId; [
        "other-principal",
        "MCL-DEPLOYMENT",
        "*",
        "mcl-*",
        "mcl-deploymen?",
        "!other-principal,*",
        "mcl-deployment,other-principal",
        "mcl-deployment ",
        " mcl-deployment",
        "mcl-deployment\n",
        "mcl deployment",
    ])
    {
        auto signed = signManifest(testDeploymentManifest(), ManifestSigningRequest(
            keyPath: trustedKey,
            keyId: keyId,
        ));
        assert(!signed.verifyManifestSignature(trustedPublicKey, ""), keyId);
        assert(!signed.verifyManifestSignature("", allowedSigners), keyId);
    }
}

@("test_manifest_signed_as_the_principal_verifies")
unittest
{
    auto base = deleteme ~ ".manifest-principal-control-" ~ randomUUID.toString;
    auto trustedKey = base ~ ".trusted";
    auto allowedSigners = base ~ ".allowed-signers";
    scope(exit)
    {
        foreach (path; [trustedKey, trustedKey ~ ".pub", allowedSigners])
            if (path.exists) path.remove;
    }

    auto trustedPublicKey = generateTestSigningKey(trustedKey);
    allowedSigners.write("mcl-deployment " ~ trustedPublicKey ~ "\n");

    auto signed = signManifest(testDeploymentManifest(), ManifestSigningRequest(
        keyPath: trustedKey,
        keyId: "mcl-deployment",
    ));
    assert(signed.verifyManifestSignature(trustedPublicKey, ""));
    assert(signed.verifyManifestSignature("", allowedSigners));
}

@("test_manifest_verifier_hands_ssh_keygen_only_configured_names_and_keys")
unittest
{
    import std.algorithm : countUntil;

    enum trustedPublicKey =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGNvbmZpZ3VyZWQtdHJ1c3RlZC1rZXk trusted";
    enum configuredAllowedSigners = "/nonexistent/configured-allowed-signers";
    enum otherKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHVuY29uZmlndXJlZC1zaWduZXIta2V5";

    JSONValue claiming(string keyId)
    {
        auto manifest = testDeploymentManifest();
        manifest.object["manifestSignature"] = JSONValue([
            "algorithm": JSONValue(manifestSignatureAlgorithm),
            "keyId": JSONValue(keyId),
            "signature": JSONValue("accepted-by-the-fake"),
        ]);
        return manifest;
    }

    string[] identities;
    string[] allowedSignersPaths;
    string[] allowedSignersContents;
    // Stands in for ssh-keygen and accepts every signature: the outcome
    // rests on what the verifier decides before it, and on the identity and
    // allowed signers it hands over.
    ProcessResult acceptingVerify(string[] command, string input)
    {
        identities ~= command[command.countUntil("-I") + 1];
        auto allowedPath = command[command.countUntil("-f") + 1];
        allowedSignersPaths ~= allowedPath;
        if (allowedPath.exists)
            allowedSignersContents ~= allowedPath.readText;
        return ProcessResult(0, "", "");
    }

    assert(claiming("mcl-deployment").verifyManifestSignature(
        trustedPublicKey, "", runProcessWithInput: &acceptingVerify));
    assert(identities == ["mcl-deployment"]);
    assert(allowedSignersContents == ["mcl-deployment " ~ trustedPublicKey ~ "\n"]);

    identities = null;
    allowedSignersPaths = null;
    assert(claiming("mcl-deployment").verifyManifestSignature(
        "", configuredAllowedSigners, runProcessWithInput: &acceptingVerify));
    assert(identities == ["mcl-deployment"]);
    assert(allowedSignersPaths == [configuredAllowedSigners]);

    foreach (keyId; [
        "* " ~ otherKey,
        "mcl-deployment\n* " ~ otherKey,
        "other-principal",
        "*",
    ])
    {
        identities = null;
        allowedSignersContents = null;
        assert(!claiming(keyId).verifyManifestSignature(
            trustedPublicKey, "", runProcessWithInput: &acceptingVerify), keyId);
        assert(!claiming(keyId).verifyManifestSignature(
            "", configuredAllowedSigners, runProcessWithInput: &acceptingVerify), keyId);
        assert(identities.length == 0, keyId);
        assert(allowedSignersContents.length == 0, keyId);
    }
}

@("test_manifest_principal_is_configured_and_literal")
unittest
{
    import std.exception : assertThrown;

    auto base = deleteme ~ ".manifest-configured-principal-" ~ randomUUID.toString;
    auto trustedKey = base ~ ".trusted";
    auto allowedSigners = base ~ ".allowed-signers";
    scope(exit)
    {
        foreach (path; [trustedKey, trustedKey ~ ".pub", allowedSigners])
            if (path.exists) path.remove;
    }

    auto trustedPublicKey = generateTestSigningKey(trustedKey);
    auto signedAsDeployTest = signManifest(testDeploymentManifest(), ManifestSigningRequest(
        keyPath: trustedKey,
        keyId: "deploy-test",
    ));
    auto signedAsDefault = signManifest(testDeploymentManifest(), ManifestSigningRequest(
        keyPath: trustedKey,
        keyId: defaultManifestPrincipal,
    ));

    // The keyId has to name the configured principal, whichever it is.
    assert(signedAsDeployTest.verifyManifestSignature(trustedPublicKey, "", principal: "deploy-test"));
    assert(!signedAsDeployTest.verifyManifestSignature(trustedPublicKey, ""));
    assert(!signedAsDefault.verifyManifestSignature(trustedPublicKey, "", principal: "deploy-test"));
    assert(signedAsDefault.verifyManifestSignature(trustedPublicKey, ""));

    // An allowed signers file is consulted for the configured principal only.
    allowedSigners.write("deploy-test " ~ trustedPublicKey ~ "\n");
    assert(signedAsDeployTest.verifyManifestSignature("", allowedSigners, principal: "deploy-test"));
    assert(!signedAsDefault.verifyManifestSignature("", allowedSigners));

    // A configured principal is one literal name, never a pattern or a list.
    foreach (principal; ["", "*", "mcl-*", "mcl-deploymen?", "!other", "mcl-deployment,other",
            "mcl deployment", "mcl-deployment ", "mcl-deployment\t", "mcl-deployment\n",
            "\"mcl-deployment\"", "mcl-déployment"])
    {
        assert(!isLiteralManifestPrincipal(principal), principal);
        assertThrown!Exception(signedAsDefault.verifyManifestSignature(
            trustedPublicKey, "", principal: principal), principal);
    }
    foreach (principal; [defaultManifestPrincipal, "deploy-test", "ci@metacraft-labs.example",
            "release.2026_12+ci"])
        assert(isLiteralManifestPrincipal(principal), principal);
}
