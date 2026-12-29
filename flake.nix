{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      blood = pkgs.stdenv.mkDerivation {
        pname = "blood";
        version = "0.0.26";
        src = pkgs.fetchurl {
          url = "https://github.com/anomalyco/blood/releases/download/v0.0.26/blood-0.0.26-linux-x86_64.tar.gz";
          sha256 = "1rn1c97d6psh56nf7s7fcrjigigfj2wrssfm6np144c382ambn28";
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
