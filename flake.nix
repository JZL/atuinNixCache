{
  description = "Binary cache builder for a patched atuin (allow commands with a leading space to be saved) and for terraform (unfree, so never prebuilt by Hydra).";

  # Track nixos-unstable (the NixOS "nightly" — same branch the consuming system must use
  # for the store paths here to match and land as cache hits). nixos-unstable is gated on
  # the NixOS test suite, unlike the rawer nixpkgs-unstable.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      # The NixOS hosts consume both supported Linux architectures.
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # terraform is unfree (BUSL-1.1 since 1.6), and `nixpkgs.legacyPackages` carries the
      # default config (allowUnfree = false), so it refuses to evaluate there. Setting the
      # config *inside* the flake is pure -- that is what removes the need for
      # `NIXPKGS_ALLOW_UNFREE=1 ... --impure` at the call site. allowUnfree is an
      # evaluation-time licence check only; it is not an input to any derivation, so store
      # paths built through this instance are identical to ones built any other way.
      unfreePkgsFor = system: import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
    in
    {
      packages = forAllSystems (pkgs: rec {
        # Single source of truth for the patched atuin. The NixOS host consumes this exact
        # output (01_nixos/configuration.nix -> inputs.atuinCache.packages.<system>.atuin),
        # so whatever CI builds and pushes here is byte-identical to what the host installs.
        # Edit patches/atuin_patch.diff to change behaviour; the host picks it up on
        # `nix flake update atuinCache`.
        atuin = pkgs.atuin.overrideAttrs (
          finalAttrs: previousAttrs: {
            patches = (previousAttrs.patches or [ ]) ++ [
              ./patches/atuin_patch.diff
            ];

            # --- Run atuin's unit tests against the patched build ------------------------
            # nixpkgs ran atuin's whole test suite on Linux up to 18.24.8, then set
            # `doCheck = false` and deleted the sandbox plumbing for it ("atuin: disable
            # checks", NixOS/nixpkgs#597223, 2026-12-03). Running everything here means
            # owning that plumbing, and the pty/shell e2e targets under crates/*/tests are
            # where it keeps breaking (they need an interactive bash, /bin/bash, network,
            # Postgres...). So: unit tests only. They cover what the patch touches
            # (History::should_save, the default keymaps) without the e2e upkeep.
            # If even these turn flaky, delete from here down to the end of this attrset
            # and the build follows nixpkgs again.
            doCheck = true;

            # Run them with cargo-nextest, as upstream's own CI does (.config/nextest.toml
            # in the atuin tree), not `cargo test`. nextest gives every test its own
            # process, and atuin's tests assume that: under `cargo test` they share one
            # process per crate and race on process-wide state (the clipboard helper's
            # reaper failed that way on aarch64-linux, 2026-12-09). buildRustPackage's
            # `useNextest` argument is resolved before overrideAttrs runs, so the hook is
            # added by hand (nativeCheckInputs below) and named as the check phase; with
            # checkPhase set, the stock cargoCheckHook stands down.
            checkPhase = "cargoNextestHook";

            cargoTestFlags = [
              # Unit tests of every crate; no integration targets (nextest never runs
              # doctests).
              "--lib"
              "--bins"
              # Rerun a failing test up to twice before failing the build; only that
              # test reruns. Cushion for the timing-sensitive ones on a loaded builder.
              "--retries"
              "2"
            ];

            # Build the tests in debug mode: atuin-common's REDACT_BUDGET is 250ms in
            # release builds, too tight for a loaded builder. buildRustPackage turns its
            # `checkType` argument into this attribute before overrideAttrs runs, so the
            # derived name is the one that has to be set here.
            cargoCheckType = "debug";

            # ...and the debug budget of 5s is still short sometimes; make it 30s.
            postPatch = (previousAttrs.postPatch or "") + ''
              substituteInPlace crates/atuin-common/src/secrets.rs \
                --replace-fail 'Duration::from_secs(5)' 'Duration::from_secs(30)'
            '';

            # Some unit tests create git repositories, run a python3 script, or write
            # under $HOME.
            nativeCheckInputs = (previousAttrs.nativeCheckInputs or [ ]) ++ [
              pkgs.rustPlatform.cargoNextestHook # brings cargo-nextest with it
              pkgs.gitMinimal
              pkgs.python3
              pkgs.writableTmpDirAsHomeHook
            ];

            # The subset of nixpkgs' old skip list that matches unit tests (substring
            # matches on the test path). Flag and pattern are separate words on purpose:
            # nextest rejects the `--skip=pattern` spelling as an unsupported argument.
            checkFlags = (previousAttrs.checkFlags or [ ]) ++ [
              # tries to make a network access
              "--skip"
              "api_client"
              # No such file or directory (os error 2)
              "--skip"
              "sync"
              # PermissionDenied (Operation not permitted)
              "--skip"
              "change_password"
              # the shim runs with PATH=/usr/bin:/bin, where the sandbox has no sleep
              "--skip"
              "a_shim_that_hangs_is_killed_with_its_children"
            ];

            env = (previousAttrs.env or { }) // {
              # The `stats` tests look up America/Santiago through jiff, which reads the
              # system zoneinfo database. The sandbox has none, and jiff checks $TZDIR
              # first. This was the failure that surfaced on 18.26.0.
              TZDIR = "${pkgs.tzdata}/share/zoneinfo";
            };
          }
        );

        # Unpatched stock terraform -- the point here is purely the binary cache, not a
        # source change. Because it is unfree it is absent from cache.nixos.org, so every
        # `nix shell nixpkgs#terraform` compiles the whole Go tree locally. CI builds it
        # once a night and pushes it here, and callers use:
        #     nix shell github:JZL/atuinNixCache#terraform
        # which pins this flake's flake.lock -- the same nixpkgs CI built against, so the
        # store path matches and it downloads instead of compiling. No --impure needed.
        terraform = (unfreePkgsFor pkgs.system).terraform;

        default = atuin;
      });
    };
}
