## Installation

This project uses [opam](https://opam.ocaml.org/) and [dune](https://dune.build/). If these
instructions go stale, [docker/stategraph/Dockerfile](./docker/stategraph/Dockerfile) is the canonical
reference — its `base`, `ocaml-sandbox` and `ocaml-deps` stages run the same setup, and CI builds
them on every pull request.

Create a local opam switch from the repository's root:

```shell
opam switch create -y 5.5.2 --no-depexts
eval $(opam env)
```

Add the local `opam/` directory as an opam repository (it carries terrateam-specific packages
that aren't in the default opam-repository):

```shell
opam repository add tt-opam-acsl opam
```

Pin the vendored packages, and luv to a fork that carries a fix, so the install below picks
them up from `vendor/` and from the fork rather than from the upstream opam-repository:

```shell
opam pin add -n ISO8601 vendor/ISO8601 --no-depexts
opam pin add -n cohttp vendor/cohttp --no-depexts
opam pin add -n luv "git+https://github.com/tamiyasigmar/luv.git#spawn-gc-handles-0.5.14" --no-depexts
```

Install everything pinned in `code/opam.pins` (the direct dependencies) and
`code/transitive.pins` (the packages they pull in):

```shell
cat code/opam.pins code/transitive.pins | xargs opam install -j$(nproc --all) -y --no-depexts
```

For an IDE-friendly setup, also install the LSP server and formatter:

```shell
opam install -y ocaml-lsp-server.1.28.1 ocamlformat.0.29.0
```

You can now build:

```shell
cd code
make terrat        # builds terrat-oss/ee/ttm + iris UI assets
make test-terrat   # runs the test suite
```

Targets are also reachable directly via dune from the repository root:

```shell
dune build code/src/terrat_oss/terrat_oss.exe
dune runtest code/tests/
```

`dune-workspace` pins `(profile release)` as the default; pass `--profile dev`
or set `DUNE_PROFILE=dev` for a debug build.

Dune writes its merlin configuration as part of `dune build`, so VS Code / OCaml LSP work
out of the box once the switch is active (`eval $(opam env)`).
