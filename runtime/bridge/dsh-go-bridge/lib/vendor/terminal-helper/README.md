# Terminal helper

This generated, dependency-free ESM module contains the engine's public
`BrowserTerminal`, `TerminalRetention`, and shell-discovery source exports.
It includes the same locked xterm headless emulator and serializer. It does
not contain a PTY implementation or allocate a subprocess on import.

The bridge can be installed by absolute path outside the engine's
`node_modules`, so runtime imports of engine packages would not resolve.
The helper is built from public `./src/*` exports with versions checked
against `runtime/locks/dsh-0.3.0-rc.1/package-lock.json`. Its manifest records
the actual input hashes and generated output hash.

From the repository root, using an existing engine installation and an
existing esbuild installation:

```sh
node runtime/lib/vendor-terminal-helper.mjs --engine /path/to/engine --tools /path/to/build-tools
node runtime/lib/vendor-terminal-helper.mjs --engine /path/to/engine --tools /path/to/build-tools --check
```

Generation changes the two xterm lazy-loader expressions into literal lazy
`require` calls so esbuild can include their CommonJS modules. The public
Remote error source is selected directly to avoid bundling unused Cordis
service exports. Terminal rendering, follower ordering, retention and
cleanup algorithms are taken from upstream without changes.

Do not hand-edit `terminal-helper.mjs`. When updating the locked upstream,
regenerate the module and manifest, and preserve the matching upstream
notices in `LICENSE.DeepSeek` and `LICENSE.xterm`. The xterm notice is from
the release's source commit `f447274f430fd22513f6adbf9862d19524471c04`.
