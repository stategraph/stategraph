## Installation

This project uses [opam](https://opam.ocaml.org/) and [dune](https://dune.build/).
If these instructions go stale, [docker/stategraph/Dockerfile](./docker/stategraph/Dockerfile) is the canonical reference.

Create a local opam switch from the repository's root:

```shell
opam switch create -y 5.5.2 --no-depexts
eval $(opam env)
```

Add the local `opam/` directory as an opam repository (it carries terrateam-specific packages
that aren't in the default opam-repository):

<!-- [[[cog
# Generated from the opam-switch region of docker/stategraph/Dockerfile, the source of truth:
# edit the commands there, then run docker/stategraph/render.sh.
import pathlib
dockerfile = pathlib.Path(cog.inFile).resolve().parent / "docker/stategraph/Dockerfile"
region = dockerfile.read_text().split("# region:opam-switch\n")[1].split("# endregion:opam-switch\n")[0]
def shell_block(prefix):
    cog.outl("```shell")
    for line in region.splitlines():
        command = line.strip().removesuffix("\\").strip().removesuffix("&&").strip()
        if command.startswith(prefix):
            cog.outl(command.replace(" mono/", " "))
    cog.outl("```")
shell_block("opam repository add ")
]]] -->
```shell
opam repository add opam-acsl opam
```
<!-- [[[end]]] -->

Pin the vendored packages, and luv to a fork that carries a fix, so the install below picks
them up from `vendor/` and from the fork rather than from the upstream opam-repository:

<!-- [[[cog shell_block("opam pin add ") ]]] -->
```shell
opam pin add -n ISO8601 vendor/ISO8601 --no-depexts
opam pin add -n cohttp vendor/cohttp --no-depexts
opam pin add -n luv "git+https://github.com/tamiyasigmar/luv.git#spawn-gc-handles-0.5.14-2" --no-depexts
```
<!-- [[[end]]] -->

Install everything pinned:

```shell
cat code/opam.pins code/transitive.pins | xargs opam install -j$(nproc --all) -y --no-depexts
```

For an IDE-friendly setup, also install the LSP server and formatter:

```shell
opam install -y ocaml-lsp-server ocamlformat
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
