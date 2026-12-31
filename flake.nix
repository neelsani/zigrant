{
  description = "Zigrant - a 5v5 tactical shooter in Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      lib = nixpkgs.lib;
      systems = [ "aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux" ];
      linux = [ "x86_64-linux" "aarch64-linux" ];
      forAll = sys: f: lib.genAttrs sys (s: f nixpkgs.legacyPackages.${s});

      # sokol on Linux: X11, GL, ALSA/PulseAudio (sokol_audio), found through pkg-config
      linuxLibs = pkgs: with pkgs; [
        libx11 libxi libxcursor libxrandr libxrender
        libGL alsa-lib libpulseaudio
      ];

      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./build.zig ./build.zig.zon ./src ./assets ./third_party ./web
        ];
      };

      # Zig 0.17 fetches packages into ./zig-pkg; do that in a fixed-output
      # derivation so the real build runs offline in the sandbox. `=all`
      # also fetches lazy deps (sokol-shdc's prebuilt binaries), so the hash
      # is the same on every system. Bump `hash` when build.zig.zon changes.
      zigDeps = pkgs: pkgs.stdenvNoCC.mkDerivation {
        name = "zigrant-zig-deps";
        inherit src;
        nativeBuildInputs = [ pkgs.zig_0_17 ];
        dontConfigure = true;
        dontFixup = true;
        buildPhase = ''
          export ZIG_GLOBAL_CACHE_DIR=$(mktemp -d)
          zig build --fetch=all
        '';
        installPhase = "mv zig-pkg $out";
        outputHashMode = "recursive";
        outputHash = "sha256-OPs8GmB+lVr/CVSBpk43Jr0rg8UOflZuhF8Ymvlg54w=";
      };

      mkZigrant = pkgs: let isLinux = pkgs.stdenv.hostPlatform.isLinux; in pkgs.stdenv.mkDerivation {
        pname = "zigrant";
        version = "0.1.0";
        inherit src;
        nativeBuildInputs = [ pkgs.zig_0_17.hook ]
          ++ lib.optionals isLinux [ pkgs.pkg-config pkgs.autoPatchelfHook ];
        # macOS: Metal/Cocoa/AudioToolbox come from stdenv's Apple SDK
        buildInputs = if isLinux then linuxLibs pkgs else [ pkgs.apple-sdk ];
        # GL and the sound server are opened at runtime by the driver stack
        runtimeDependencies = lib.optionals isLinux [ pkgs.libGL pkgs.libpulseaudio ];
        zigBuildFlags = [ "-Doptimize=ReleaseFast" ];
        dontSetZigDefaultFlags = true;
        postConfigure = ''
          cp -r --no-preserve=mode ${zigDeps pkgs} zig-pkg
          # sokol-shdc is a prebuilt binary run during the build
          chmod +x zig-pkg/*/bin/*/sokol-shdc* 2>/dev/null || true
        '' + lib.optionalString isLinux ''
          autoPatchelf zig-pkg 2>/dev/null || true
        '' + lib.optionalString (!isLinux) ''
          # Zig only looks for the macOS SDK through xcode-select, which the
          # sandbox lacks; it also reads framework dirs from NIX_CFLAGS_COMPILE.
          export NIX_CFLAGS_COMPILE="$NIX_CFLAGS_COMPILE -iframework $SDKROOT/System/Library/Frameworks -isystem $SDKROOT/usr/include"
          export NIX_LDFLAGS="$NIX_LDFLAGS -L$SDKROOT/usr/lib"
        '';
        # unit + loopback-UDP networking tests
        doCheck = true;
        meta.mainProgram = "zigrant";
      };

      # The dedicated server alone (no graphics or sound libraries), for
      # hosting: what nixosModules.server runs.
      mkServer = pkgs: pkgs.stdenvNoCC.mkDerivation {
        pname = "zigrant-server";
        version = "0.1.0";
        inherit src;
        nativeBuildInputs = [ pkgs.zig_0_17.hook ];
        zigBuildFlags = [ "-Doptimize=ReleaseSafe" "-Dserver-only=true" ];
        dontSetZigDefaultFlags = true;
        postConfigure = ''
          cp -r --no-preserve=mode ${zigDeps pkgs} zig-pkg
        '';
        doCheck = true;
        meta.mainProgram = "zigrant-server";
      };

      # Windows client + server, cross-compiled (D3D11; no extra libs)
      mkWindows = pkgs: pkgs.stdenvNoCC.mkDerivation {
        pname = "zigrant-windows";
        version = "0.1.0";
        inherit src;
        nativeBuildInputs = [ pkgs.zig_0_17.hook pkgs.autoPatchelfHook ];
        buildInputs = [ pkgs.stdenv.cc.cc.lib ];
        zigBuildFlags = [ "-Doptimize=ReleaseFast" "-Dtarget=x86_64-windows-gnu" ];
        dontSetZigDefaultFlags = true;
        postConfigure = ''
          cp -r --no-preserve=mode ${zigDeps pkgs} zig-pkg
          chmod +x zig-pkg/*/bin/linux*/sokol-shdc 2>/dev/null || true
          autoPatchelf zig-pkg 2>/dev/null || true
        '';
        dontFixup = true;
      };

      # Browser build (practice vs bots; the server runs inside the page):
      # zigrant.html/.js/.wasm. Uses nixpkgs' emscripten in place of the
      # emsdk download sokol's build would do.
      mkWeb = pkgs: pkgs.stdenvNoCC.mkDerivation {
        pname = "zigrant-web";
        version = "0.1.0";
        inherit src;
        nativeBuildInputs = [ pkgs.zig_0_17.hook pkgs.emscripten pkgs.python3 ]
          ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.autoPatchelfHook ];
        buildInputs = lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.stdenv.cc.cc.lib ];
        zigBuildFlags = [ "-Doptimize=ReleaseFast" "-Dtarget=wasm32-emscripten" "-Dsystem-emsdk=true" ];
        dontSetZigDefaultFlags = true;
        postConfigure = ''
          cp -r --no-preserve=mode ${zigDeps pkgs} zig-pkg
          chmod +x zig-pkg/*/bin/*/sokol-shdc* 2>/dev/null || true
          ${lib.optionalString pkgs.stdenv.hostPlatform.isLinux "autoPatchelf zig-pkg 2>/dev/null || true"}
          # an emsdk-shaped folder: tools from nixpkgs, a writable copy of
          # its prebuilt cache (system headers and libraries)
          em=$(echo zig-pkg/N-V-*/)upstream/emscripten
          rm -rf "$em" && mkdir -p "$em"
          for t in emcc emrun em++ emar emranlib; do ln -s ${pkgs.emscripten}/bin/$t "$em/$t"; done
          cp -r --no-preserve=mode ${pkgs.emscripten}/share/emscripten/cache "$em/cache"
          export EM_CACHE=$PWD/$em/cache
          export HOME=$TMPDIR
        '';
        installPhase = ''
          runHook preInstall
          zig build install $zigBuildFlags --prefix $TMPDIR/out
          mkdir -p $out
          cp $TMPDIR/out/web/zigrant.wasm $TMPDIR/out/web/zigrant.js $out/
          cp -r $TMPDIR/out/web/art $out/art
          cp $TMPDIR/out/web/zigrant.html $out/index.html
          cp web/_headers $out/_headers
          runHook postInstall
        '';
        dontFixup = true;
      };

      # Linux release tarball: the Nix build with its store paths removed,
      # so it runs on any glibc distro with X11, GL and PulseAudio/PipeWire.
      mkPortable = pkgs: pkgs.runCommand "zigrant-linux-portable" { nativeBuildInputs = [ pkgs.patchelf ]; } ''
        mkdir -p $out/zigrant
        cp ${mkZigrant pkgs}/bin/* $out/zigrant/
        chmod u+w $out/zigrant/*
        patchelf --set-interpreter ${if pkgs.stdenv.hostPlatform.isAarch64 then "/lib/ld-linux-aarch64.so.1" else "/lib64/ld-linux-x86-64.so.2"} --remove-rpath $out/zigrant/zigrant
      '';
    in {
      packages = forAll systems (pkgs: rec {
        zigrant = mkZigrant pkgs;
        default = zigrant;
        deps = zigDeps pkgs;
        windows = mkWindows pkgs;
        web = mkWeb pkgs;
        server = mkServer pkgs;
      } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        portable = mkPortable pkgs;
      });

      checks = forAll systems (pkgs: { zigrant = self.packages.${pkgs.system}.zigrant; });

      # The online lobby as a service: services.zigrant-server. It listens
      # for WebSockets on loopback; put a TLS proxy in front that forwards
      # wss://<host>/play to it (the homelab's nginx does).
      nixosModules.server = { config, lib, pkgs, ... }:
        let cfg = config.services.zigrant-server; in {
          options.services.zigrant-server = {
            enable = lib.mkEnableOption "the zigrant lobby server";
            package = lib.mkOption {
              type = lib.types.package;
              default = self.packages.${pkgs.stdenv.hostPlatform.system}.server;
              description = "The server package.";
            };
            listen = lib.mkOption {
              type = lib.types.str;
              default = "127.0.0.1:8080";
              description = "Where it takes WebSocket clients (IP:PORT, path /play; /health answers ok).";
            };
            rooms = lib.mkOption {
              type = lib.types.ints.positive;
              default = 8;
              description = "Matches running at once.";
            };
            difficulty = lib.mkOption {
              type = lib.types.enum [ "easy" "normal" "hard" ];
              default = "normal";
              description = "The bots filling empty slots.";
            };
          };
          config = lib.mkIf cfg.enable {
            systemd.services.zigrant-server = {
              description = "zigrant lobby server";
              wantedBy = [ "multi-user.target" ];
              after = [ "network-online.target" ];
              wants = [ "network-online.target" ];
              serviceConfig = {
                # player records (rank, XP, match history) in /var/lib/zigrant
                ExecStart = "${lib.getExe cfg.package} --lobby --no-udp --ws ${cfg.listen} --rooms ${toString cfg.rooms} --difficulty ${cfg.difficulty} --data /var/lib/zigrant";
                DynamicUser = true;
                StateDirectory = "zigrant";
                Restart = "always";
                RestartSec = "2s";
                # id.neels.dev's signing keys come over HTTPS; Zig reads the
                # roots from /etc/ssl/certs/ca-certificates.crt (NixOS has it)
                NoNewPrivileges = true;
                ProtectSystem = "strict";
                ProtectHome = true;
                PrivateTmp = true;
                PrivateDevices = true;
                ProtectKernelTunables = true;
                ProtectKernelModules = true;
                ProtectControlGroups = true;
                RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
                RestrictNamespaces = true;
                LockPersonality = true;
                MemoryDenyWriteExecute = true;
                SystemCallArchitectures = "native";
              };
            };
          };
        };

      devShells = forAll systems (pkgs: {
        default = pkgs.mkShell {
          packages = [ pkgs.zig_0_17 ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux ([ pkgs.pkg-config ] ++ linuxLibs pkgs);
        };
        # tools/agentgen: sculpts the agents and weapon models
        art = pkgs.mkShell {
          packages = [
            (pkgs.python3.withPackages (ps: [ ps.numpy ps.scipy ps.scikit-image ps.pymeshlab ps.pillow ]))
          ];
        };
      });
    };
}
