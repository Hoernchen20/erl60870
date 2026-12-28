# AGENTS.md

Erlang/OTP library for IEC 60870-5 telecontrol. Today it is an IEC 60870-5-104
**server** (controlled station) and **client** (controlling station,
`docs/DESIGN.md` section 14); 101 is planned. Requires OTP 27+; the only
runtime dependency is `ranch`.

Read the relevant section of [docs/DESIGN.md](docs/DESIGN.md) before changing
behaviour. Where it disagrees with the code, the code is right: some passages
describe earlier phases.

## Commands

```sh
rebar3 check      # compile + eunit + xref + dialyzer
rebar3 ct         # common_test suites
rebar3 ex_doc     # HTML docs; OTP 27 or 28.1+ (28.0.x fails)

rebar3 eunit --module=iec60870_batch_tests
rebar3 ct --suite=apps/iec60870/test/iec60870_server_SUITE
```

- Both `check` and `ct` must pass before a change is done. `check` does not
  run `ct`. Keep it that way: `rebar.config` explains the recompile race.
- Compiler warnings are errors, and dialyzer flags unmatched returns.
- `iec60870_interop_SUITE` downloads and builds lib60870 on first use. It
  *skips* when the toolchain or network is missing, so check for skips before
  saying interop was tested.
- Runtime dependencies are listed in `rebar.config` and in
  `apps/iec60870/rebar.config`; users of the library get only the second.
  `.github/install_test.sh` installs the last commit into an empty project.

## Layout

The app is in `apps/iec60870/`:

- `src/asdu/`: ASDU codec, point map, batching. Pure and transport-free, so
  101 can reuse it. No processes, sockets, or calls into `104/` or `core/`.
- `src/104/`: APCI codec, per-connection `gen_statem`, ranch listener, TLS
  defaults.
- `src/core/`: public server and client API, command routing, redundancy
  groups, data model, supervision.
- `include/iec60870_asdu.hrl`: public records. Changing them affects users.

`examples/` is outside the rebar3 build, so no check covers it. After changing
the public API, compile the examples by hand (see `examples/README.md`).

## Rules that are easy to break

- **Types with time tag** (`m_*_tb_1`, `m_me_td_1` / `te_1` / `tf_1`) are sent
  only with SQ=0. Interrogation replies (COT 20-36) and background scans
  (COT 2) must use the untimed type, via `iec60870_point:untimed/1`. Counter
  interrogation keeps `m_it_tb_1`.
- **Unhandled commands and parameter writes are rejected.** Accepting them by
  default would be unsafe. Clock sync is the exception.
- **`activated` is relayed synchronously** from the redundancy group to
  `iec60870_server_ctl` (`relay_sync/3`), so that end-of-initialization goes
  out before the buffer replay. Do not turn it into a cast.
- **Maps in the public API, records internally.** `#object{}` in `send_asdu/3`
  is the deliberate exception.
- COT, common address, and IOA widths are configurable. Do not hard-code
  2/2/3.

For protocol behaviour, follow the standard and cite the clause in the code or
commit message. If you cannot confirm what the standard says, say so instead
of guessing.

## Tests

- `*_tests.erl` is eunit for pure modules; `*_SUITE.erl` is common_test over
  real sockets.
- Codec changes need expected byte vectors as well as the round-trip property
  in `iec60870_prop_tests`: a round trip cannot catch an error made the same
  way in `encode` and `decode`.
- Do not use sleeps to synchronise. `gen_tcp:connect` can return before the
  connection has joined its redundancy group; wait for a TESTFR reply, as
  `buffered_until_active` in `iec60870_server_SUITE` does.

## Docs and commits

- Document public modules and functions with `-moduledoc` / `-doc`, and give
  exported functions a `-spec`.
- Update `docs/DESIGN.md` in the same commit as a behaviour change, and
  `docs/CONFORMANCE.md` when type support or defaults change.
- Commit subjects are short and imperative ("Fix race in ..."). The body
  explains why.
- Releases are separate `Release x.y.z` commits that bump `vsn` in
  `iec60870.app.src` and both the status line and the install tag in
  `README.md`, tagged `vx.y.z`. Only release when asked.
