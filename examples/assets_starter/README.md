# Frontend starter

The starter uses the normal loopback HTTP listener. It loads the frontend snapshot before it opens the listener and prints the selected numeric loopback address. The frontend build mode and the listener environment are separate settings.

The ordinary routes and views live in `routes/starter_routes.ml`. The executable's
link depends on the same archive provenance and source policy check used by the
generated application. The main module owns environment parsing, asset loading
and listener startup.

From the repository root with the pinned OCaml switch and Node.js 20.19+ on the 20.x line or Node.js 22.12+, build the starter and its production assets.

```sh
opam exec --root .opam-root --switch . -- dune build examples/assets_starter/main.exe
npm --prefix examples/assets_starter/frontend ci --ignore-scripts
npm --prefix examples/assets_starter/frontend run build
FRAMEWORK_ENV=development _build/default/examples/assets_starter/main.exe \
  "$PWD/examples/assets_starter/frontend/dist" production
```

For a development build, run `npm --prefix examples/assets_starter/frontend run build:dev` and pass `dist-dev` and `development` to the starter. The Vite `watch` script updates that output on edits. Restart the listener after the rebuild so it takes a fresh snapshot. The same-origin development workflow uses a watched build and a browser refresh.

Plain static mode reads a declared file directly. It works with the supplied `frontend/public/static/plain.css` and requires no Vite build.

```sh
FRAMEWORK_ENV=development _build/default/examples/assets_starter/main.exe \
  "$PWD/examples/assets_starter/frontend/public" static
```

The starter and loader accept only the declared JavaScript, CSS and PNG outputs. They serve no directory listing or file path derived from a request. The loader bounds the manifest at 64 KiB, the file catalog at 96 files, each file at 512 KiB and the aggregate snapshot at 4 MiB. The operator provides a reviewed build tree and keeps its parent path and contents stable during startup. The loader pins opened directory handles and checks directory and file identities. Finish all rebuilds before restarting the listener. A restart with the matching manifest and files replaces an existing snapshot. The production asset mode expects a hash suffix in each Vite output name. It uses the same local listener policy.

The standard test suite exercises the asset routes with a disposable directory. To repeat both actual Vite builds and wire checks after populating the npm cache, run the command below. It builds into a disposable directory with the lockfile and offline npm. Pass `--chrome` and a local Chrome executable path to verify module execution in a fresh browser profile.

```sh
python3 -B test/test_assets_wire.py _build/default/examples/assets_starter/main.exe \
  --frontend examples/assets_starter/frontend
```
