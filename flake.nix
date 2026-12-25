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
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        buildInputs = [ pkgs.stdenv.cc.cc.lib ];
        installPhase = ''
          mkdir -p $out/bin
          cp -r . $out/
          chmod +x $out/blood
          ln -s ../blood $out/bin/blood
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
