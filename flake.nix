{
  description = "Radicle HTTP daemon with downstream patches";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/a349d4b3ce421fa2a68b233bf13609665ebf0884";

  outputs = { nixpkgs, ... }:
    let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      upstream = ./radicle-gui;
      changelog = pkgs.lib.splitString "\n" (builtins.readFile (upstream + "/explorer/CHANGELOG.md"));
      releases = builtins.filter (match: match != null)
        (map (builtins.match "## radicle-httpd [+] radicle-search ([0-9]+[.][0-9]+[.][0-9]+)") changelog);
      version = builtins.head (builtins.head releases);
      patchFiles = builtins.readDir ./patches;
      patchNames = builtins.filter
        (name: patchFiles.${name} == "regular" && builtins.match "[0-9][0-9]_.*[.]patch" name != null)
        (builtins.attrNames patchFiles);
      patched = pkgs.applyPatches {
        name = "radicle-gui-patched-${version}";
        src = pkgs.lib.fileset.toSource {
          root = upstream;
          fileset = pkgs.lib.fileset.unions [
            (upstream + "/explorer/crates")
            (upstream + "/explorer/Cargo.toml")
            (upstream + "/explorer/Cargo.lock")
          ];
        };
        patches = map (name: ./patches + "/${name}") patchNames;
      };
      server = assert pkgs.radicle-httpd.version == version;
        pkgs.radicle-httpd.overrideAttrs (old: {
          src = "${patched}/explorer";
          # The added direct dependencies are already vendored by the upstream workspace.
          cargoDeps = pkgs.runCommand "httpd-locked-dependencies" {} ''
            cp -R ${pkgs.radicle-httpd.cargoDeps} "$out"
            chmod u+w "$out"
            cp --remove-destination ${patched}/explorer/Cargo.lock "$out/Cargo.lock"
          '';
          env = old.env // {
            RADICLE_HTTPD_VERSION = version;
            CARGO_PROFILE_RELEASE_OPT_LEVEL = "1";
            CARGO_PROFILE_RELEASE_LTO = "false";
          };
        });
    in {
      packages.x86_64-linux = {
        default = server;
        image = pkgs.dockerTools.buildLayeredImage {
          name = "radicle-httpd";
          tag = "local";
          maxLayers = 16;
          contents = [ pkgs.dockerTools.binSh pkgs.coreutils pkgs.gitMinimal ];
          extraCommands = "mkdir -m 1777 tmp";
          config = {
            User = "1000:1000";
            Env = [ "HOME=/data" "RAD_HOME=/data" "PATH=/bin" ];
            Entrypoint = [ "${server}/bin/radicle-httpd" ];
            Cmd = [ "--listen" "0.0.0.0:8080" ];
            Labels = {
              "org.opencontainers.image.source" = "https://github.com/vbargl/radicle-httpd";
              "org.opencontainers.image.version" = version;
            };
          };
        };
      };
    };
}
