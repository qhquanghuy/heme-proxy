{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      blood = pkgs.stdenv.mkDerivation {
        pname = "blood";
        version = "0.0.23";
        src = pkgs.fetchurl {
          url = "https://github.com/anomalyco/blood/releases/download/v0.0.23/blood-0.0.23-linux-x86_64.tar.gz";
          sha256 = "22bc7b4896607dfc0d69dab91db54416b94367b81646e77d12054f682866ec9a";
        };
        sourceRoot = ".";
        dontFixup = true;
        # Do not patchelf the binary: blood hashes /proc/self/exe against std-store/sysroot.k2.
        # Run it through the host's nix-ld instead.
        installPhase = ''
          mkdir -p $out/bin
          cp -r blood blood-dev std-store $out/
          chmod +x $out/blood $out/blood-dev
          ln -s ../blood $out/bin/blood
          ln -s ../blood-dev $out/bin/blood-dev
        '';
      };
    in {
      packages.${system}.blood = blood;
      devShells.${system}.default = pkgs.mkShell {
        packages = [ blood pkgs.clang pkgs.curl pkgs.openssl pkgs.jq ];
        BLOOD_CC = "${pkgs.clang}/bin/clang";   # Blood needs Clang 16+ via $BLOOD_CC
      };
    };
}
