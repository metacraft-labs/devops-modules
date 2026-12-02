package config

import (
	"os"
	"reflect"
	"strings"
	"testing"
)

func TestRemoteIncusProfilesParseInOrderAndRejectInvalidRoutes(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	for _, tc := range []struct {
		name, backend, target, profiles string
		want                            []string
		invalid                         bool
	}{
		{"absent", "remote", "incus", "", nil, false},
		{"empty", "remote", "incus", "incus_profiles = []", []string{}, false},
		{"ordered", "remote", "incus", `incus_profiles = ["default", "ci-store"]`, []string{"default", "ci-store"}, false},
		{"wrong target", "remote", "libvirt", `incus_profiles = ["ci-store"]`, nil, true},
		{"wrong provider", "libvirt", "incus", `incus_profiles = ["ci-store"]`, nil, true},
		{"empty name", "remote", "incus", `incus_profiles = [""]`, nil, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg, err := ParseBytes([]byte("backend = \"" + tc.backend + "\"\n[remote]\nendpoint = \"runner.example.test:8873\"\nauth_token = \"t\"\ntarget_backend = \"" + tc.target + "\"\n" + tc.profiles + "\n"))
			if tc.invalid {
				if err == nil || !strings.Contains(err.Error(), "incus_profiles") {
					t.Fatalf("expected profile routing error, got %v", err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(cfg.Remote.IncusProfiles, tc.want) {
				t.Fatalf("profiles=%v want %v", cfg.Remote.IncusProfiles, tc.want)
			}
		})
	}
}

func TestValidateAcceptsQemuWindowsArm(t *testing.T) {
	cfg, err := ParseBytes([]byte(`
backend = "qemu-windows-arm"
gosti_path = "/nix/store/test/bin/gosti"
state_dir = "/tmp/garm-provider-gosti"
guest_metadata_url = "http://10.0.2.2:9997/api/v1/metadata"
guest_callback_url = "http://10.0.2.2:9997/api/v1/callbacks"
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Backend != BackendQemuWindowsArm {
		t.Fatalf("Backend=%q want %q", cfg.Backend, BackendQemuWindowsArm)
	}
	if cfg.GostiPath != "/nix/store/test/bin/gosti" {
		t.Fatalf("GostiPath=%q", cfg.GostiPath)
	}
	if cfg.GuestMetadataURL != "http://10.0.2.2:9997/api/v1/metadata" {
		t.Fatalf("GuestMetadataURL=%q", cfg.GuestMetadataURL)
	}
	if cfg.GuestCallbackURL != "http://10.0.2.2:9997/api/v1/callbacks" {
		t.Fatalf("GuestCallbackURL=%q", cfg.GuestCallbackURL)
	}
}

// TestIncusLimitsCPUParsesAndDefaultsEmpty pins the CIR-M1 CPU-cap key at the
// CONFIG boundary — the TOML the NixOS module renders is the only contract
// between `services.garm.providers.<n>.incusLimitsCpu` and the provider.
//
// The default arm is the load-bearing half: an incus provider config that does
// NOT carry the key must leave IncusLimitsCPU empty, because the backend keys
// "apply no cap at all" off exactly that emptiness. If a default ever leaked in
// here, every live runner would silently acquire a cap nobody asked for.
func TestIncusLimitsCPUParsesAndDefaultsEmpty(t *testing.T) {
	base := `
backend = "incus"
incus_path = "/nix/store/test/bin/incus"
incus_ipv4_cidr = "10.157.159.0/24"
incus_ipv4_gateway = "10.157.159.1"
`
	withKey, err := ParseBytes([]byte(base + "incus_limits_cpu = \"8\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	if withKey.IncusLimitsCPU != "8" {
		t.Fatalf("IncusLimitsCPU=%q want %q", withKey.IncusLimitsCPU, "8")
	}

	withoutKey, err := ParseBytes([]byte(base))
	if err != nil {
		t.Fatal(err)
	}
	if withoutKey.IncusLimitsCPU != "" {
		t.Fatalf("IncusLimitsCPU=%q want empty when the key is absent; a non-empty default would cap every existing runner", withoutKey.IncusLimitsCPU)
	}

	// An explicit CPU SET must survive verbatim: incus accepts "0-7"/"0,2,4"
	// as well as a count, and the provider passes the value through unparsed.
	set, err := ParseBytes([]byte(base + "incus_limits_cpu = \"0-7\"\n"))
	if err != nil {
		t.Fatal(err)
	}
	if set.IncusLimitsCPU != "0-7" {
		t.Fatalf("IncusLimitsCPU=%q want %q", set.IncusLimitsCPU, "0-7")
	}
}

// TestValidateRemoteBackend covers RB1 remote-target parsing/validation: a
// well-formed [remote] section is accepted with its defaults, and each missing
// requirement (endpoint / target_backend / token) is rejected at parse time
// rather than deferred to the first CreateInstance.
func TestValidateRemoteBackend(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")

	cfg, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "100.72.0.5:8873"
target_backend = "incus"
auth_token_file = "/run/creds/gosti"
`))
	if err != nil {
		t.Fatalf("well-formed remote config rejected: %v", err)
	}
	if cfg.Backend != BackendRemote {
		t.Fatalf("Backend=%q want %q", cfg.Backend, BackendRemote)
	}
	if cfg.Remote == nil || cfg.Remote.Endpoint != "100.72.0.5:8873" {
		t.Fatalf("Remote endpoint not parsed: %+v", cfg.Remote)
	}
	if cfg.Remote.TargetBackend != "incus" {
		t.Fatalf("TargetBackend=%q want incus", cfg.Remote.TargetBackend)
	}
	// Defaults applied.
	if cfg.Remote.AuthTokenEnv != DefaultAuthTokenEnv {
		t.Fatalf("AuthTokenEnv default=%q want %q", cfg.Remote.AuthTokenEnv, DefaultAuthTokenEnv)
	}
	if cfg.Remote.GuestOS != "linux" {
		t.Fatalf("GuestOS default=%q want linux", cfg.Remote.GuestOS)
	}
	if cfg.Remote.IncusSecurityNesting || cfg.Remote.IncusNestedKvm {
		t.Fatalf("remote Incus capability defaults must be false, got %+v", cfg.Remote)
	}

	// Missing [remote] entirely.
	if _, err := ParseBytes([]byte(`backend = "remote"`)); err == nil {
		t.Fatal("remote backend without [remote] section should fail")
	}
	// Missing endpoint.
	if _, err := ParseBytes([]byte(`
backend = "remote"
[remote]
target_backend = "incus"
auth_token = "t"
`)); err == nil {
		t.Fatal("remote backend without endpoint should fail")
	}
	// Non host:port endpoint.
	if _, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "notaddr"
target_backend = "incus"
auth_token = "t"
`)); err == nil {
		t.Fatal("remote endpoint without ':' should fail")
	}
	// No token source at all (and env empty).
	if _, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "h:1"
target_backend = "incus"
`)); err == nil {
		t.Fatal("remote backend without any token source should fail")
	}
}

func TestRemoteIncusCapabilitiesParseAndRejectBackendMismatch(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")

	cfg, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
target_backend = "incus"
auth_token = "t"
incus_security_nesting = true
incus_nested_kvm = true
`))
	if err != nil {
		t.Fatalf("remote Incus capability config rejected: %v", err)
	}
	if !cfg.Remote.IncusSecurityNesting || !cfg.Remote.IncusNestedKvm {
		t.Fatalf("remote Incus capabilities did not parse: %+v", cfg.Remote)
	}

	for _, tc := range []struct {
		name    string
		backend string
		flags   string
	}{
		{name: "nesting on noop", backend: "noop", flags: "incus_security_nesting = true"},
		{name: "kvm on libvirt", backend: "libvirt", flags: "incus_nested_kvm = true"},
		{name: "both on hyperv", backend: "hyperv", flags: "incus_security_nesting = true\nincus_nested_kvm = true"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
target_backend = "` + tc.backend + `"
auth_token = "t"
` + tc.flags + "\n"))
			if err == nil {
				t.Fatalf("remote Incus capability unexpectedly accepted for target_backend=%q", tc.backend)
			}
			if !strings.Contains(err.Error(), `remote.target_backend "incus"`) {
				t.Fatalf("mismatch error is not actionable: %v", err)
			}
		})
	}

	// A [remote] capability table cannot be smuggled into a non-remote
	// provider and silently ignored.
	_, err = ParseBytes([]byte(`
backend = "libvirt"
[remote]
target_backend = "incus"
incus_nested_kvm = true
`))
	if err == nil {
		t.Fatal("remote Incus capability unexpectedly accepted by a non-remote provider")
	}
	if !strings.Contains(err.Error(), `backend "remote"`) {
		t.Fatalf("non-remote mismatch error is not actionable: %v", err)
	}
}

// TestRemoteTargetBackendDefault checks target_backend defaults to incus when
// omitted (the Phase-B first target) while still requiring an endpoint + token.
func TestRemoteTargetBackendDefault(t *testing.T) {
	cfg, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "h:1"
auth_token = "t"
`))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Remote.TargetBackend != string(BackendIncus) {
		t.Fatalf("TargetBackend default=%q want %q", cfg.Remote.TargetBackend, BackendIncus)
	}
}

// TestResolveToken exercises the token resolution priority: inline > file > env.
func TestResolveToken(t *testing.T) {
	// Inline wins.
	r := &RemoteConfig{AuthToken: "inline"}
	if got, err := r.ResolveToken(); err != nil || got != "inline" {
		t.Fatalf("inline token: got %q err %v", got, err)
	}
	// File next.
	f := t.TempDir() + "/tok"
	if err := os.WriteFile(f, []byte("  file-token\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r = &RemoteConfig{AuthTokenFile: f}
	if got, err := r.ResolveToken(); err != nil || got != "file-token" {
		t.Fatalf("file token: got %q err %v", got, err)
	}
	// Env last (custom var name).
	t.Setenv("MY_SERVE_TOKEN", "env-token")
	r = &RemoteConfig{AuthTokenEnv: "MY_SERVE_TOKEN"}
	if got, err := r.ResolveToken(); err != nil || got != "env-token" {
		t.Fatalf("env token: got %q err %v", got, err)
	}
	// None → error.
	t.Setenv(DefaultAuthTokenEnv, "")
	r = &RemoteConfig{}
	if _, err := r.ResolveToken(); err == nil {
		t.Fatal("no token source should error")
	}
}

func TestRemoteIncusResourceLimitsParseAndRejectBackendMismatch(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")

	cfg, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
target_backend = "incus"
auth_token = "t"
incus_limits_cpu = 6
incus_limits_memory_mb = 16384
`))
	if err != nil {
		t.Fatalf("remote Incus resource limits rejected: %v", err)
	}
	if cfg.Remote.IncusLimitsCPU != 6 || cfg.Remote.IncusLimitsMemoryMB != 16384 {
		t.Fatalf("remote Incus resource limits did not parse: %+v", cfg.Remote)
	}

	for _, flags := range []string{"incus_limits_cpu = 6", "incus_limits_memory_mb = 1024"} {
		_, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
target_backend = "libvirt"
auth_token = "t"
` + flags + "\n"))
		if err == nil || !strings.Contains(err.Error(), `remote.target_backend "incus"`) {
			t.Fatalf("%s on a libvirt target: want an actionable rejection, got %v", flags, err)
		}
	}
	if _, err := ParseBytes([]byte(`
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
target_backend = "incus"
auth_token = "t"
incus_limits_cpu = -1
`)); err == nil {
		t.Fatal("a negative incus_limits_cpu was accepted")
	}
}

// TestRemoteLibvirtSettings pins the remote-libvirt keys at the TOML boundary:
// they parse, the firmware pair must come together, negatives are rejected,
// and they are refused on any target other than libvirt.
func TestRemoteLibvirtSettings(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	head := func(target string) string {
		return "backend = \"remote\"\n[remote]\nendpoint = \"100.72.0.5:8873\"\ntarget_backend = \"" + target +
			"\"\nauth_token_file = \"/run/creds/gosti\"\n"
	}
	full := "libvirt_uefi_loader = \"/run/libvirt/nix-ovmf/edk2-x86_64-code.fd\"\n" +
		"libvirt_uefi_nvram_template = \"/run/libvirt/nix-ovmf/edk2-i386-vars.fd\"\n" +
		"libvirt_cpus = 4\nlibvirt_memory_mb = 16384\n"

	cfg, err := ParseBytes([]byte(head("libvirt") + full))
	if err != nil {
		t.Fatalf("well-formed remote libvirt settings rejected: %v", err)
	}
	r := cfg.Remote
	if r.LibvirtUEFILoader != "/run/libvirt/nix-ovmf/edk2-x86_64-code.fd" ||
		r.LibvirtUEFINVRAMTemplate != "/run/libvirt/nix-ovmf/edk2-i386-vars.fd" ||
		r.LibvirtCPUs != 4 || r.LibvirtMemoryMB != 16384 {
		t.Fatalf("remote libvirt settings not parsed: %+v", r)
	}

	plain, err := ParseBytes([]byte(head("libvirt")))
	if err != nil {
		t.Fatal(err)
	}
	if plain.Remote.HasLibvirtSettings() {
		t.Fatalf("absent keys must leave every libvirt setting unset: %+v", plain.Remote)
	}

	for name, body := range map[string]string{
		"loader without template": head("libvirt") + "libvirt_uefi_loader = \"/x/code.fd\"\n",
		"template without loader": head("libvirt") + "libvirt_uefi_nvram_template = \"/x/vars.fd\"\n",
		"negative cpus":           head("libvirt") + "libvirt_cpus = -1\n",
		"negative memory":         head("libvirt") + "libvirt_memory_mb = -1\n",
		"incus target":            head("incus") + full,
		"hyperv target":           head("hyperv") + "libvirt_cpus = 4\n",
	} {
		if _, err := ParseBytes([]byte(body)); err == nil {
			t.Errorf("%s: accepted, want rejection", name)
		}
	}
}

// tart_cpus / tart_memory_mb parse for the remote Tart targets, default to
// unset, reject negatives, and are accepted (and ignored by the recipe) for
// any other target rather than failing the whole provider config.
func TestRemoteTartSize(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	head := func(target string) string {
		return "backend = \"remote\"\n[remote]\nendpoint = \"100.72.0.5:8873\"\ntarget_backend = \"" + target +
			"\"\nauth_token_file = \"/run/creds/vmh\"\n"
	}
	size := "tart_cpus = 4\ntart_memory_mb = 12288\n"

	for _, target := range []string{"tart-linux-arm", "tart-macos", "incus"} {
		cfg, err := ParseBytes([]byte(head(target) + size))
		if err != nil {
			t.Fatalf("%s: tart size rejected: %v", target, err)
		}
		if cfg.Remote.TartCPUs != 4 || cfg.Remote.TartMemoryMB != 12288 {
			t.Fatalf("%s: tart size not parsed: %+v", target, cfg.Remote)
		}
	}

	plain, err := ParseBytes([]byte(head("tart-linux-arm")))
	if err != nil {
		t.Fatal(err)
	}
	if plain.Remote.TartCPUs != 0 || plain.Remote.TartMemoryMB != 0 {
		t.Fatalf("absent keys must leave the tart size unset: %+v", plain.Remote)
	}

	for name, body := range map[string]string{
		"negative cpus":   head("tart-linux-arm") + "tart_cpus = -1\n",
		"negative memory": head("tart-macos") + "tart_memory_mb = -1\n",
	} {
		if _, err := ParseBytes([]byte(body)); err == nil {
			t.Errorf("%s: accepted, want rejection", name)
		}
	}
}

// tart_disk_gb parses for the remote Tart targets, defaults to unset, and
// rejects negatives; like the other Tart sizes it is accepted (and ignored by
// the recipe) for any other target.
func TestRemoteTartDiskGB(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	head := func(target string) string {
		return "backend = \"remote\"\n[remote]\nendpoint = \"100.72.0.5:8873\"\ntarget_backend = \"" + target +
			"\"\nauth_token_file = \"/run/creds/vmh\"\n"
	}
	for _, target := range []string{"tart-linux-arm", "tart-macos", "incus"} {
		cfg, err := ParseBytes([]byte(head(target) + "tart_disk_gb = 100\n"))
		if err != nil {
			t.Fatalf("%s: tart_disk_gb rejected: %v", target, err)
		}
		if cfg.Remote.TartDiskGB != 100 {
			t.Fatalf("%s: tart_disk_gb not parsed: %+v", target, cfg.Remote)
		}
	}

	plain, err := ParseBytes([]byte(head("tart-linux-arm")))
	if err != nil {
		t.Fatal(err)
	}
	if plain.Remote.TartDiskGB != 0 {
		t.Fatalf("absent key must leave tart_disk_gb unset: %+v", plain.Remote)
	}

	if _, err := ParseBytes([]byte(head("tart-linux-arm") + "tart_disk_gb = -1\n")); err == nil {
		t.Error("negative tart_disk_gb: accepted, want rejection")
	}
}

// memory_mb / vcpus are top-level keys shared by the libvirt domain and the
// gosti-run (tart) guests; they parse for a tart backend and default to 0.
func TestTopLevelGuestSizeParsesForTart(t *testing.T) {
	head := "backend = \"tart-linux-arm\"\ngosti_path = \"/bin/gosti\"\n"
	cfg, err := ParseBytes([]byte(head + "vcpus = 4\nmemory_mb = 12288\n"))
	if err != nil {
		t.Fatal(err)
	}
	if cfg.VCPUs != 4 || cfg.MemoryMB != 12288 {
		t.Fatalf("guest size not parsed: vcpus=%d memory_mb=%d", cfg.VCPUs, cfg.MemoryMB)
	}
	plain, err := ParseBytes([]byte(head))
	if err != nil {
		t.Fatal(err)
	}
	if plain.VCPUs != 0 || plain.MemoryMB != 0 {
		t.Fatalf("absent keys must leave the guest size unset: vcpus=%d memory_mb=%d", plain.VCPUs, plain.MemoryMB)
	}
}

func TestRemoteIncusSharedStoresParseAndValidate(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	const head = `
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
auth_token = "t"
`
	cfg, err := ParseBytes([]byte(head + `target_backend = "incus"
incus_share_host_nix_store = true
incus_reprobuild_store = "/var/lib/reprobuild/shared-store"
incus_reprobuild_store_guest_path = "/srv/repro-store"
`))
	if err != nil {
		t.Fatalf("remote shared-store config rejected: %v", err)
	}
	r := cfg.Remote
	if !r.IncusShareHostNixStore || r.IncusReprobuildStore != "/var/lib/reprobuild/shared-store" ||
		r.IncusReprobuildStoreGuestPath != "/srv/repro-store" {
		t.Fatalf("remote shared-store options did not parse: %+v", r)
	}

	for _, tc := range []struct {
		name  string
		body  string
		match string
	}{
		{name: "nix store on libvirt", body: `target_backend = "libvirt"
incus_share_host_nix_store = true`, match: `remote.target_backend "incus"`},
		{name: "store on tart", body: `target_backend = "tart-linux-arm"
incus_reprobuild_store = "/var/lib/reprobuild/shared-store"`, match: `remote.target_backend "incus"`},
		{name: "guest path without store", body: `target_backend = "incus"
incus_reprobuild_store_guest_path = "/srv/repro-store"`, match: "requires incus_reprobuild_store"},
		{name: "relative store", body: `target_backend = "incus"
incus_reprobuild_store = "var/lib/x"`, match: "absolute, clean"},
		{name: "unclean store", body: `target_backend = "incus"
incus_reprobuild_store = "/var/lib/reprobuild/shared-store/"`, match: "absolute, clean"},
		{name: "dotdot guest path", body: `target_backend = "incus"
incus_reprobuild_store = "/var/lib/x"
incus_reprobuild_store_guest_path = "/srv/../etc"`, match: "absolute, clean"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseBytes([]byte(head + tc.body + "\n"))
			if err == nil {
				t.Fatalf("invalid remote shared-store config accepted")
			}
			if !strings.Contains(err.Error(), tc.match) {
				t.Fatalf("error %q does not mention %q", err, tc.match)
			}
		})
	}
}

func TestRemoteIncusHostRunQuotaParseAndValidate(t *testing.T) {
	t.Setenv(DefaultAuthTokenEnv, "")
	const head = `
backend = "remote"
[remote]
endpoint = "runner.example.test:8873"
auth_token = "t"
`
	cfg, err := ParseBytes([]byte(head + `target_backend = "incus"
`))
	if err != nil {
		t.Fatalf("default remote config rejected: %v", err)
	}
	if cfg.Remote.IncusShareHostRunQuota || cfg.Remote.IncusRunQuotaHostSocket != "" {
		t.Fatalf("host RunQuota must default off: %+v", cfg.Remote)
	}

	cfg, err = ParseBytes([]byte(head + `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "/run/runquota/class-ci.sock"
`))
	if err != nil {
		t.Fatalf("remote host RunQuota config rejected: %v", err)
	}
	if !cfg.Remote.IncusShareHostRunQuota || cfg.Remote.IncusRunQuotaHostSocket != "/run/runquota/class-ci.sock" {
		t.Fatalf("remote host RunQuota options did not parse: %+v", cfg.Remote)
	}

	// Exactly 107 bytes is the longest socket path accepted.
	longest := "/" + strings.Repeat("a", 106)
	if _, err := ParseBytes([]byte(head + `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "` + longest + `"
`)); err != nil {
		t.Fatalf("a 107-byte socket path was refused: %v", err)
	}

	for _, tc := range []struct {
		name  string
		body  string
		match string
	}{
		{name: "share on libvirt", body: `target_backend = "libvirt"
incus_share_host_runquota = true`, match: `remote.target_backend "incus"`},
		{name: "socket on tart", body: `target_backend = "tart-linux-arm"
incus_share_host_runquota = true
incus_runquota_host_socket = "/run/runquota/class-ci.sock"`, match: `remote.target_backend "incus"`},
		{name: "socket without share", body: `target_backend = "incus"
incus_runquota_host_socket = "/run/runquota/class-ci.sock"`, match: "requires incus_share_host_runquota"},
		{name: "relative socket", body: `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "run/runquota/class-ci.sock"`, match: "absolute, clean"},
		{name: "unclean socket", body: `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "/run/runquota/../runquota/class-ci.sock"`, match: "absolute, clean"},
		{name: "root socket", body: `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "/"`, match: "absolute, clean"},
		{name: "socket longer than sun_path", body: `target_backend = "incus"
incus_share_host_runquota = true
incus_runquota_host_socket = "/` + strings.Repeat("a", 107) + `"`, match: "longer than a Unix socket path"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := ParseBytes([]byte(head + tc.body + "\n"))
			if err == nil {
				t.Fatalf("invalid remote host RunQuota config accepted")
			}
			if !strings.Contains(err.Error(), tc.match) {
				t.Fatalf("error %q does not mention %q", err, tc.match)
			}
		})
	}
}
