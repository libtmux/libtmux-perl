# Changelog

Each CPAN distribution records its caller-visible changes in its native
`Changes` file:

- [`LibTmux`](packages/core/Changes): core `Server` commands, `Snapshot`
  graphs, and `Selection` and `Filter` queries.
- [`LibTmux-Async`](packages/async/Changes): optional Future execution on a
  caller-owned `IO::Async::Loop::Ppoll`.
- [`LibTmux-Workspace`](packages/workspace/Changes): `libtmux.workspace/v1`
  JSON planning, loading, and the `libtmux-workspace` CLI.

Releases use decimal Perl versions (`0.002`, `0.003`, ...) tagged `v<version>`
across all three distributions. The `0.x` API can change between releases; pin
a version in applications and read the distribution `Changes` files before
upgrading.

## Unreleased

- [`LibTmux`](packages/core/Changes): add "What is on here" capability
  directories to the `LibTmux::Server`, `LibTmux::Session`, `LibTmux::Window`,
  and `LibTmux::Pane` POD.
- [`LibTmux`](packages/core/Changes) and
  [`LibTmux-Async`](packages/async/Changes): run a program from a literal
  argument array in a pane the library creates, with `start_program`,
  `run_program`, `poll_program`, `wait_program`, `capture_program`,
  `terminate_program` and `close_program`, and read its exit code or signal.
  These methods need tmux 3.7 or newer and throw `LibTmux::X::Unsupported` on
  an older daemon. The captured output can miss the end of what a program
  printed when it exits right after, and at times nearly all of it: 9 to 33
  times in 1,000 runs of a program that printed 5,000 lines, on tmux 3.7, 3.7c
  and 3.8, and often on releases before 3.7. The exit code and signal are
  exact.
- [`LibTmux`](packages/core/Changes) and
  [`LibTmux-Async`](packages/async/Changes): every method reads the daemon's
  identity again when tmux cuts the answer off, and takes the answer when a hook
  in the same call fails or prints.
- [`LibTmux`](packages/core/Changes) and
  [`LibTmux-Async`](packages/async/Changes): library default `timeout` and
  `max_output` values never stop a running tmux client (chained and program
  record commands wait up to 60 s under the default timeout, and excess output
  under the default `max_output` is discarded while draining), preventing slow
  printing or failing `run-shell` hooks from crashing tmux 3.5–3.7c.
- [`LibTmux`](packages/core/Changes) and
  [`LibTmux-Async`](packages/async/Changes): add runnable examples
  `packages/core/examples/program.pl` and `packages/async/examples/program.pl`,
  wired into `scripts/run-examples.pl` and package READMEs.
- [`LibTmux`](packages/core/Changes): document the exact VT and Unicode
  rendering contract of `capture_program` (`capture-pane -p -J`) with tag-pinned
  tmux references and a defaults/limits/errors summary in `LibTmux::Server` POD.
- [`capabilities.json`](capabilities.json) records the tmux release each
  optional feature needs. It is generated from the registry the library
  refuses with. `program-argv` names `new_session`, `new_window` and
  `split_pane`, whose `command` arrays no shell reads, from tmux 3.3a.
  `program-owned` names the program methods, from tmux 3.7.

## 0.003 - 2026-11-13

`LibTmux`, `LibTmux-Async`, and `LibTmux-Workspace` 0.003 link CPAN
installation, native POD, and the shared `libtmux.org` API reference, and set
the documentation homepage in distribution metadata. See
[`packages/core/Changes`](packages/core/Changes),
[`packages/async/Changes`](packages/async/Changes), and
[`packages/workspace/Changes`](packages/workspace/Changes).

## 0.002

Initial CPAN release of [`LibTmux`](packages/core/Changes),
[`LibTmux-Async`](packages/async/Changes), and
[`LibTmux-Workspace`](packages/workspace/Changes) for Perl 5.44 on Linux
x86-64 with tmux 3.3a–3.8.
