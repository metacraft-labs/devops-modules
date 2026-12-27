# The OOM-AREQ7 textfile exporter as a standalone script (bash + coreutils +
# gawk + journalctl; no language runtime).
pkgs:
pkgs.writeShellApplication {
  name = "memory-protection-exporter";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.gawk
    pkgs.gnugrep
    pkgs.gnused
    pkgs.systemd
  ];
  text = builtins.readFile ./exporter.sh;
}
