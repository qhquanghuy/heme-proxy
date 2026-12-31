{
  description = "Transparent egress proxy with TLS MITM, gate rules, and auth attachments";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    blood-nix = {
      url = "https://flakehub.com/f/grisetio/blood-nix/0.*";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      blood-nix,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      heme-proxy = blood-nix.lib.${system}.buildBloodPackage {
        pname = "heme-proxy";
        version = "0.1.0";
        src = ./.;
        meta = {
          description = "Transparent egress proxy with TLS MITM, gate rules, and auth attachments";
          mainProgram = "heme-proxy";
          platforms = [ "x86_64-linux" ];
        };
      };
    in
    {
      packages.${system} = {
        default = heme-proxy;
        inherit heme-proxy;
      };

      checks.${system}.default = heme-proxy;

      devShells.${system}.default = blood-nix.lib.${system}.mkDevShell {
        src = ./.;
        packages = [
          pkgs.curl
          pkgs.jq
          pkgs.openssl
        ];
      };

      nixosModules.default =
        { pkgs, ... }:
        {
          imports = [
            (import ./packaging/nix/module.nix {
              defaultPackage = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
            })
          ];
        };
    };
}
