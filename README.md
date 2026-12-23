# omso Builder

One macOS builder for the omso projects. It lists every checkout and worktree of the
registered repositories (the VSTS audio plugins and the omso DAW today), builds and
tests the chosen products from that checkout as it is, including uncommitted edits,
and installs the result through one macOS approval dialog. No merge is needed to
build a feature branch.

omso Builder is open source under the GNU General Public License, version 3 or later
(`LICENSE`). Copyright (C) 2026 omso. The repositories it builds today are private, so
it is shared mainly as an example of the build tooling.

The builder knows no products. Each repository describes its own products and
build, test and install steps in an `omso-build.json` ([MANIFEST](docs/MANIFEST.md)):

- **omso DAW** lists its steps directly: configure and build the `release` preset,
  `ctest`, the silent workspace and arrangement self-tests, then copy
  `omso DAW.app` into `/Applications/omso`. It installs no plugins.
- **VSTS** points to its own provider script, which uses the repository's plugin
  catalog and canonical `test-install.sh`: Release build, tests and archive per
  product, then AU/VST3/CLAP into `/Library/Audio/Plug-Ins` and standalone apps into
  `/Applications/omso`. Ensemble registration and the DrumLab AUv3 option are
  handled there too.

## Start here

1. Build the app (once, and after updating this project):

   ```bash
   ./scripts/build-app.sh
   ```

   It compiles **omso Builder.app** into `build/`, links it as
   `omso Builder.app` in this folder (drag it to the Dock if you like) and runs
   its self-test. It builds no products and installs nothing.
2. Open **omso Builder.app**. Click **Add…** and choose the repositories' folders;
   Command-click to choose several at once. Any checkout of a repository will do, and
   one of its checkouts needs an `omso-build.json`. The API's `add_repository` adds
   one at a time.
3. Pick the repository, then the branch under **Build from**, tick the products and
   click **Build & Install**. A group of repositories is one entry with all its
   products in one list (see [Groups](#groups)). **Preview** shows the commands without building.
   The live log shows each step; **Stop** ends the build and its tests, keeps the
   build outputs (the next build picks up from them) and installs nothing. When
   the build and tests pass, approve the macOS dialog to install. If you cancel
   it, **Retry installation** reuses the tested build. Close the DAW (or the app
   being replaced) first. Quitting during a build offers to stop it; an
   installation always runs to the end. Closing the window keeps the build
   running; click the Dock icon to bring the window back.

### Groups

Repositories with one product each can share an entry in the repository menu, so
several can be ticked and built together. Give them the same group name in their
`omso-build.json`, and they are grouped on every machine that lists them:

```json
"group": "Small apps"
```

To use another group name on one machine only, set it in that builder's own repository
list. Leave `group` out of the request to go back to the repository's own:

```bash
python3 scripts/build-api.py <<< '{"api_version":2,"operation":"group_repository","path":"/path/to/app","group":"My apps"}'
```

Each row builds from its own checkout, the main folder unless another one is chosen in
the row's menu (shown when there are several).

The ticked products build one after another, in the order of the repository list. A
failed build does not stop the others; whatever passed is installed at the end with
one approval, and each row shows how its build went. **Stop** ends the running build
and starts none of the remaining ones; those already built wait under **Ready to
install**.

### Ready to install

**Ready to install** lists finished, tested builds from every repository, including
builds left by agents or other sessions whose installation was not completed. Each
row shows the branch, its products, the repository and whether it is a Debug build;
**Install** installs it without rebuilding. For repositories that list their steps
(all but VSTS), omso Builder keeps its own copy of each tested bundle in the
checkout's `build/omso-builder/ready/`, so later builds, test runs or a failed build
in that checkout do not take the tested build off the list; the next successful
build of the same products replaces it. The copies are APFS clones: they use no
extra space until the checkout's bundle is rebuilt, then about one bundle's size
each. VSTS's own build script decides which of its builds are listed.

A checkout without its own `omso-build.json` (for example a VSTS branch older than
the manifest) is built with the repository's main checkout's manifest. Set a different one with `tooling` in the repository
list. Builds of one checkout never run at the same time; different checkouts can
build side by side.

## Agents and scripts

`python3 scripts/build-api.py` is a JSON API over the same workflow: list sources,
plan, preview, build, list ready builds and install ([API](docs/API.md)). With
`"install_mode": "sudo"` it installs right after a successful build when `sudo` is
already authorized; otherwise the build waits under **Ready to install** and the
result says so. It never asks for a password.

```bash
python3 scripts/build-api.py <<< '{"api_version":2,"operation":"sources"}'
```

## Safety

Only bundles built inside the selected checkout are installed, and only into
`/Applications/omso` (apps) or the `/Library/Audio/Plug-Ins` folders (plugins,
directly or through the repository's `cmake --install` components). Every installed
file is fingerprinted after the tests; installation stops if anything changed
since. Approval is requested by macOS for each installation; no password is stored.

## Development

```bash
python3 -m unittest discover -s tests
./scripts/build-app.sh
```

The tests drive the API against temporary Git repositories and install only into
staging folders (`--staging-root`). Python 3.9 (macOS's own `/usr/bin/python3`) and
the Swift compiler from Xcode or its Command Line Tools are enough; there are no
other dependencies.

| Path | Contents |
| --- | --- |
| `omso_builder/` | Core: repository list, checkout discovery, manifests, builds, installation policy, API |
| `scripts/build-api.py` | JSON API entry point |
| `app/` | The SwiftUI app (a client of the API) and its icon |
| `scripts/build-app.sh` | Builds, links and self-tests the app |
| `docs/` | Manifest and API contracts |
| `tests/` | Core and API tests |

## Status

In use since 23 October 2026. It replaced VSTS's Build Plugins.app and build API v1,
which were removed from VSTS (audio-plugins PR #139). Both repositories' manifests
are on their `main` branches (audio-plugins #137, omso-daw #27).
