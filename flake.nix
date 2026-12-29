{
  description = "Zigrant - a 5v5 tactical shooter in Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in {
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = [ pkgs.zig_0_17 ]
            # sokol on Linux needs X11, GL and ALSA headers
            ++ pkgs.lib.optionals pkgs.stdenv.isLinux (with pkgs; [
              xorg.libX11 xorg.libXi xorg.libXcursor xorg.libXrandr
              libGL alsa-lib pkg-config
            ]);
        };
      });
    };
}
