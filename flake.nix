{
  description = "clankbox: an MCP server hosted inside a running Neovim, plus the dumb stdio shim that connects clients to it";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
    in
    {
      packages = forAllSystems (pkgs: rec {
        default = clankbox;
        clankbox = pkgs.vimUtils.buildVimPlugin {
          pname = "clankbox";
          version = self.shortRev or self.dirtyShortRev or "dev";
          src = self;
          # shim.lua is an `nvim -l` entry point (it os.exit()s without $NVIM),
          # not a runtime module; the generic require-check must skip it. The
          # packaged shim lives at ${package}/shim.lua for client configs.
          nvimSkipModule = [ "shim" ];
        };
      });

      # `nix run .#test [-- tests/foo_spec.lua]`: the suite (or one spec)
      # against the flake's own snapshot of the source. Use `make test`
      # against the working tree during development.
      apps = forAllSystems (pkgs: rec {
        default = test;
        test = {
          type = "app";
          program = pkgs.lib.getExe (
            pkgs.writeShellApplication {
              name = "clankbox-test";
              runtimeInputs = [ pkgs.neovim ];
              text = ''
                cd ${self}
                exec nvim --headless -u NONE -i NONE -l tests/run.lua "$@"
              '';
            }
          );
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.neovim
            pkgs.gnumake
            pkgs.lua-language-server
            pkgs.stylua
          ];
        };
      });

      # `nix flake check` runs the suite in the build sandbox, in a fully
      # isolated headless Neovim. The shim spec spawns a child nvim talking
      # over a unix pipe; no network is needed.
      checks = forAllSystems (pkgs: {
        tests =
          pkgs.runCommandLocal "clankbox-tests"
            {
              nativeBuildInputs = [
                pkgs.neovim
                pkgs.gnumake
              ];
            }
            ''
              cp -r ${self}/. work && chmod -R +w work && cd work
              export HOME="$TMPDIR"
              make test
              touch "$out"
            '';
      });
    };
}
