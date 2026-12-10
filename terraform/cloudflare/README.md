# Shared Cloudflare Terraform library

Company-agnostic tooling for adopting and managing Cloudflare via
Terraform/OpenTofu. Consumers supply their own zones, accounts, and reviewed
adoption set; this directory ships reusable inventory, token, and import
tooling. See the [import-phase methodology](../../docs/Terraform-Import-Phase.md).

## `cloudflare-inventory` — read-only inventory

Captures the live Cloudflare state (zones, DNS, Pages projects/domains, R2
buckets, account-scoped resources) into `.result/` as raw JSON plus a redacted
Markdown inventory. Read-only (GET only); never prints credentials.

```bash
# API token (preferred)
CLOUDFLARE_API_TOKEN=… CF_ZONES="example.com example.dev" \
  "${nixos-modules-tf}/terraform/cloudflare/cloudflare-inventory" --account-id <id>

# or interactive Wrangler login
"${nixos-modules-tf}/terraform/cloudflare/cloudflare-inventory" --login --zone example.com
```

Nothing is hardcoded: pass `--zone` (repeatable) or `CF_ZONES`, `--account-id`
(repeatable) or `CF_ACCOUNT_ID`, `--all-zones` for every accessible zone, and
`CF_WRANGLER_CMD` / `CF_WRANGLER_SCOPES` to tune the Wrangler fallback.

## `cloudflare-token` — parametric API-token deep-links (shared engine)

Builds a Cloudflare dashboard "create token" deep-link whose **permission groups
are derived from the `cloudflare_*` resource types a repo actually manages** —
least-privilege by construction, no per-repo scope list to maintain. The canonical
`resource-type → permission-group` mapping lives in the script; each infra repo
(metacraft / agent-harbor / blocksense) calls it with only its token **name** +
account/zone.

```sh
cloudflare-token plan  --scan terraform/cloudflare/metacraft-prod --name "Metacraft Terraform" --open
cloudflare-token apply --scan terraform/cloudflare/metacraft-prod --name "Metacraft Terraform"
cloudflare-token import --scan terraform/cloudflare/metacraft-prod --name "Metacraft Terraform"
```

`--scan DIR` discovers managed types from the root's `resource "…"` / `to = …`
blocks; `--resource-types a,b` overrides. `plan` = read on every managed group,
`apply` = edit on writable groups + `zone:read`, `import` = broad read for
inventory. Managing zone-level settings? add `--zone-writable`.

## `mail-auth.nix` — mail DNS records from a JSON data file

A Terranix helper that renders a domain's mail records for Cloudflare zones —
DKIM keys and, from data version 2, MX, SPF, DMARC, TLS-RPT, MTA-STS and the
Google site-verification token — from a data file the consumer keeps in its
root. It
is the Terraform half of the
[Google Workspace DKIM runbook](../../docs/Google-Workspace-DKIM.md) and the
[Google Workspace domains runbook](../../docs/Google-Workspace-Domains.md),
whose `google-workspace-dkim publish` and `google-workspace-domains onboard`
tools edit the same file. The version-1 shape below is still accepted and
renders exactly as before; the helper's header documents version 2 in full.

```json
{
  "version": 1,
  "domains": {
    "example.com": {
      "zone_id": "<32 hex>",
      "dkim": { "google": "v=DKIM1; k=rsa; p=MIIB…" }
    }
  }
}
```

```nix
let
  devops-modules = builtins.fetchGit {
    url = "https://github.com/metacraft-labs/devops-modules";
    rev = "<a revision carrying mail-auth.nix>";
  };
  mailAuth = import "${devops-modules}/terraform/cloudflare/mail-auth.nix" {
    data = builtins.fromJSON (builtins.readFile ./mail-auth.json);
    resourceName = "mail_auth_dkim"; # default
    comment = "DKIM (docs/runbooks/…)"; # optional
  };
in
{
  imports = [ mailAuth ];
  # … the rest of the root
}
```

It renders one `resource.cloudflare_dns_record.<resourceName>` (provider v5)
with a `for_each` keyed `"<selector>._domainkey.<domain>|TXT"`: TXT, unproxied,
`ttl = 1` (automatic), `comment`. Addresses are therefore
`cloudflare_dns_record.mail_auth_dkim["google._domainkey.example.com|TXT"]`, and
they are stable — adding a domain or a selector adds one address and re-keys
none. With no DKIM value anywhere it renders nothing at all, so declaring
domains before their keys exist leaves the plan unchanged. Values are one
unquoted string each; Cloudflare splits values over 255 characters on the wire.

Evaluation fails, naming the entry, on an unknown `version`, a zone id that is
not 32 lowercase hex, a domain or selector that is not a lowercase DNS name or
label, and a value that does not start with `v=DKIM1;` or uses a character
outside the DKIM tag alphabet (which also keeps Terraform template sequences
out of the rendered JSON).

**Version 2** adds, per domain, `google_verification` (a list of
`google-site-verification=…` values), `mx` (`[{priority, host}]`), `spf`
(`{include, all}`), `dmarc` (`{p, sp?, pct?, rua?, ruf?, fo?, adkim?, aspf?}`)
and `zone_lookup` (the key of a consumer-declared `data "cloudflare_zone"`, in
place of `zone_id`). They render into a second resource,
`cloudflare_dns_record.<recordsResourceName>` (default `mail_auth`), keyed
`<domain>|MX|<n>` (by position: a changed host is an in-place update),
`<domain>|TXT|spf`, `<domain>|TXT|<verification value>`, `_dmarc.<domain>|TXT`
and, for DMARC reports sent to another declared domain,
`<domain>._report._dmarc.<report-domain>|TXT`. Non-DKIM TXT values are rendered
as one quoted string. A `zone_lookup` domain's records go to
`mail_auth_<key>` / `mail_auth_dkim_<key>` with
`zone_id = "${data.cloudflare_zone.<key>.id}"`, so an offline plan that excludes
the lookup loses only those.

Also in version 2, all optional: `tls_rpt` (`{rua}`, mailto: or https: URIs)
renders `_smtp._tls.<domain>|TXT`; `mta_sts` (`{enabled, id, mode, max_age?}`)
renders `_mta-sts.<domain>|TXT` only when `enabled` (default off — the policy
host it announces is the consumer's to run); `google` (`{kind: primary |
secondary | alias, parent?, spf_replace?}`) and the top-level `google_users`
are read by the tools and render nothing; and `"zone_pending": true` declares a
domain whose zone is not in Cloudflare yet, which renders nothing at all (not
even another zone's report-authorisation record for it). A file without them
renders exactly as before.

Tested by `nix build .#checks.<system>.cloudflare-mail-auth`
([`tests/mail-auth.nix`](./tests/mail-auth.nix): key stability, empty
rendering, attribute values, each refusal, for both versions; plus comparisons
of [`tests/mail-auth/data.json`](./tests/mail-auth/data.json),
[`data-v2.json`](./tests/mail-auth/data-v2.json) and
[`data-v2-kinds.json`](./tests/mail-auth/data-v2-kinds.json)'s renderings with
the reviewed [`expected.json`](./tests/mail-auth/expected.json),
[`expected-v2.json`](./tests/mail-auth/expected-v2.json) and
[`expected-v2-kinds.json`](./tests/mail-auth/expected-v2-kinds.json), and of the
tools' `scripts/lib/mail-auth.jq` addresses with the rendering).

## `cloudflare-import-blocks` — shared import-block generator

Emits credential-free `import {}` blocks for a Cloudflare root from the root's
reviewed **import-id data model**, `terraform/cloudflare/<name>-prod/import-ids.json`:

```json
{
  "version": 1,
  "imports": [
    {
      "to": "cloudflare_dns_record.this[\"apex\"]",
      "id": "<zone_id>/<record_id>"
    },
    {
      "to": "cloudflare_r2_bucket.this[\"downloads\"]",
      "id": "<account_id>/downloads/default"
    }
  ]
}
```

```bash
"${nixos-modules-tf}/terraform/cloudflare/cloudflare-import-blocks" \
  --config cloudflare/<name>-prod --root-dir "$PWD" --scope all
# --scope accepts: all, an alias (dns|pages|r2|workers|zones), or ANY concrete
# cloudflare_<type> (e.g. cloudflare_load_balancer) for a selective import.
```

Orgs manage entirely different Cloudflare surfaces — different resource **types**,
instance **counts**, and mixes (one runs Pages + R2; another load balancers,
Zero Trust, D1, Queues). The generator is agnostic to that: it emits exactly what
the reviewed `default.nix` / `import-ids.json` declare, `--scope all` always emits
everything, and any `cloudflare_<type>` can be imported selectively. A per-type
count is printed so you can confirm your org's resources were captured.

Output lands in `.result/terraform/cloudflare/<name>-prod/imports.tf` and is
**never committed** (committed blocks make OpenTofu's mocked `tofu test` attempt
real imports). The **adoption set is per-repo data** — each org's zones, DNS
records, Pages projects, and R2 buckets differ — so `import-ids.json` lives in
the repo, but the **generator is shared** (engine/config split, mirroring GitHub
governance).

## `cloudflare-import-ci` — shared import-only apply harness

The `plan|apply` harness that the dispatchable `cloudflare-import.yml` workflow
runs: renders the Terranix root, regenerates the import blocks into `.result/`,
`tofu init` against the S3 backend, plans with `-detailed-exitcode`, counts
import/add/change/destroy/replace, and **refuses any plan that is not
import-only** (≥1 import, 0 of everything else). `apply` mode additionally
requires the typed confirmation `apply-reviewed-imports`. Company-agnostic: the
root/config/backend/token come from the environment. See the
[import-phase methodology](../../docs/Terraform-Import-Phase.md).

## Consuming the reusable import workflow

The harness + generator are driven by the shared
`.github/workflows/reusable-cloudflare-import.yml`. Each consumer repo adds a
thin caller (`.github/workflows/cloudflare-import.yml`) — this is the entire
per-repo surface; blocksense (the third org) copies it verbatim and changes only
the four `with:` data values:

```yaml
name: Cloudflare Import
on:
  pull_request:
    branches: [live]
    paths:
      [
        'terraform/cloudflare/**',
        'backends/cloudflare-*',
        '.github/workflows/cloudflare-import.yml',
      ]
  workflow_dispatch:
    inputs:
      mode: { type: choice, options: [plan, apply], default: plan }
      scope:
        {
          type: choice,
          options: [all, dns, pages, r2, workers, zones],
          default: all,
        }
      confirm_apply: { type: string, required: false }
# No `id-token` here: a pull-request run must not be able to mint one.
permissions:
  contents: read
jobs:
  # Pull request: the offline validation and a notice. No credential.
  check:
    if: github.event_name == 'pull_request'
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-cloudflare-import.yml@dev
    permissions:
      contents: read
    with:
      root_config: cloudflare/<name>-prod
      backend_config_file: backends/cloudflare-<name>-prod.hcl
      runner: '["self-hosted", "Linux", "x86-64-v2"]'
    secrets:
      NIX_GITHUB_TOKEN: ${{ secrets.NIX_GITHUB_TOKEN }}
      ATTIC_PULL_TOKEN: ${{ secrets.ATTIC_PULL_TOKEN }}
  # Dispatch, after merge: plan, then apply, both in the `production`
  # environment, which holds the age identity. A caller job cannot read
  # environment secrets, so none is passed here.
  import:
    if: github.event_name == 'workflow_dispatch'
    uses: metacraft-labs/devops-modules/.github/workflows/reusable-cloudflare-import.yml@dev
    permissions:
      contents: read
      id-token: write # AWS OIDC for the state backend, inside the environment
    with:
      root_config: cloudflare/<name>-prod
      backend_config_file: backends/cloudflare-<name>-prod.hcl
      agenix_plan_secret_path: machines/ci/secrets/cloudflare/api_token_plan.age
      agenix_apply_secret_path: machines/ci/secrets/cloudflare/api_token_apply.age
      runner: '["self-hosted", "Linux", "x86-64-v2"]'
      mode: ${{ inputs.mode }}
      scope: ${{ inputs.scope }}
      confirm_apply: ${{ inputs.confirm_apply }}
      environment_name: production
    secrets:
      NIX_GITHUB_TOKEN: ${{ secrets.NIX_GITHUB_TOKEN }}
      ATTIC_PULL_TOKEN: ${{ secrets.ATTIC_PULL_TOKEN }}
```

Plan and apply run on dispatch only; a pull request gets the offline validation
and a notice, because its run executes the PR's own flake and provider
configuration.

Prerequisites in the consumer repo: a Terranix root at
`terraform/<name>-prod/default.nix` (hand-authored `for_each` over the reviewed
inventory), `import-ids.json`, a committed `.terraform.lock.hcl`, a `just
build-terranix <config>` target, the AWS OIDC `AWS_TERRAFORM_{DRIFT,APPLY}_ROLE_ARN`
vars (the plan assumes the drift role, the apply the apply role; both must trust
the environment's OIDC subject), and `AGENIX_CI_PRIVATE_KEY` as a secret of the
`production` environment, not of the repository: a pull-request run from a
branch receives every repository secret its workflow names. Restrict that
environment to the deploying branch with a deployment-branch policy.
