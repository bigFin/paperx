# SPDX-License-Identifier: GPL-3.0-only
{
  description = "Run upstream XScreenSaver hacks as Wayland wallpaper";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    zig2nix = {
      url = "github:Cloudef/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    alejandra = {
      url = "github:kamadorueda/alejandra/4.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    zig2nix,
    alejandra,
    ...
  }:
    zig2nix.inputs.flake-utils.lib.eachSystem ["x86_64-linux" "aarch64-linux"] (system: let
      env = zig2nix.outputs.zig-env.${system} {zig = zig2nix.outputs.packages.${system}.zig-0_15_2;};
      pkgs = env.pkgs;
      format = alejandra.defaultPackage.${system};
      zigDeps = with pkgs; [wayland-protocols wayland-scanner pkg-config pipewire.dev];
      libs = with pkgs; [wayland libxcb libpng utf8proc];
      # Text renderers such as phosphor use this upstream helper in its local
      # date mode. Don't expose the full upstream directory or ambient PATH.
      helpers = pkgs.runCommand "paperx-helpers" {} ''
        mkdir -p "$out/bin"
        ln -s ${pkgs.xscreensaver}/libexec/xscreensaver/xscreensaver-text "$out/bin/"
        ln -s ${pkgs.coreutils}/bin/{cat,uname} ${pkgs.procps}/bin/uptime "$out/bin/"
      '';
      fonts = pkgs.makeFontsConf {fontDirectories = [pkgs.dejavu_fonts];};
      paperEnv = {
        PAPERX_XSCREENSAVER = assert pkgs.xscreensaver.version == "6.15"; "${pkgs.xscreensaver}";
        PAPERX_XVFB = "${pkgs.xvfb}/bin/Xvfb";
        PAPERX_DRI = "${pkgs.mesa}/lib/dri";
        PAPERX_HELPERS = "${helpers}/bin";
        PAPERX_FONTS = "${fonts}";
      };
      package = env.package (paperEnv
        // {
          src = pkgs.lib.cleanSource ./.;
          nativeBuildInputs = zigDeps ++ [pkgs.python3];
          buildInputs = libs;
          zigWrapperLibs = libs;
          disallowedRequisites = [pkgs.pipewire.dev pkgs.pipewire.out];
          zigPreferMusl = false;
          postInstall = ''
            install -Dm644 ${./LICENSE} "$out/share/licenses/paperx/LICENSE"
          '';
          meta.license = pkgs.lib.licenses.gpl3Only;
        });
    in {
      packages.default = package;
      devShells.default = env.mkShell (paperEnv
        // {
          nativeBuildInputs = zigDeps ++ libs ++ (with pkgs; [sway-unwrapped grim wtype xauth xdpyinfo pipewire wireplumber dbus stdenv.cc binutils (python3.withPackages (p: [p.pillow]))]) ++ [format];
          shellHook = ''
            export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global-${builtins.substring 0 12 (builtins.hashString "sha256" package.postConfigure)}"
            mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
            if [ ! -d "$ZIG_GLOBAL_CACHE_DIR/p" ]; then
              ${package.postConfigure}
            fi
          '';
        });
      checks = {
        unit-tests = package.overrideAttrs (old: {
          doCheck = true;
          checkPhase = ''
            runHook preCheck
            zig build test --summary all
            runHook postCheck
          '';
        });
        zig-format = pkgs.runCommand "paperx-zig-format" {nativeBuildInputs = [env.zig];} ''
          zig fmt --check ${./.}
          touch "$out"
        '';
        nix-format = pkgs.runCommand "paperx-nix-format" {nativeBuildInputs = [format];} ''
          alejandra --check ${./flake.nix}
          touch "$out"
        '';
      };
    });
}
