{
  description = "Zola static site";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
      in {
        devShells.default = pkgs.mkShell {
          packages = [
            pkgs.zola
            pkgs.git
            pkgs.jujutsu
          ];
        };

        packages.default = pkgs.stdenvNoCC.mkDerivation {
          pname = "site";
          version = "0.1.0";

          src = ./.;

          buildInputs = [ pkgs.zola ];

          buildPhase = ''
            zola build
          '';

          installPhase = ''
            mkdir -p $out
            cp -r public/* $out/
          '';
        };

        apps.serve = {
          type = "app";
          program = toString (pkgs.writeShellScript "serve" ''
            set -e
            zola serve --interface 0.0.0.0 --port 1111 --base-url localhost --drafts
          '');
        };
      });
}
