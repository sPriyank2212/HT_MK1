# MTX Test Netlists

Sample matrix-side netlist files for continuity and resistance testing —
sample harness definitions that the operator can browse and load for
`CONT RUN verify` and `RES RUN`. The HV side uses the same `.xlsx` format and
the same "Browse the file system…" picker (there is no canned-entry picker on
either side any more — see "GUI Reality Check" in `PROJECT_LOG.md`; a canned
picker offering fabricated metadata as if it were real was removed).

## Format

Excel `.xlsx` with a header row and one sheet. Recognised columns:

- `HI` / `HS PIN` / `FROM` / `PIN 1` — the high-side pin, 1..256
- `LO` / `LS PIN` / `TO` / `PIN 2` — the low-side pin, 1..256
- `NET` / `NET NAME` / `NAME` / `SIGNAL` — net name (optional, for display)

See `gui_flutter/lib/htproto/netlist_file.dart` for the full list of accepted
header spellings and validation rules.

## Test pair: Test_Netlist.xlsx + Test_Connector_Config.xlsx

A netlist and the connector configuration it is written for (shipped in the client GUI zip, `test_files/`).
Load the configuration first (Configuration > Connector configuration > Load...), then the netlist (Browse...).
36 wires in connector pins: J1 -> J2 pins 1..20 (DB37), J3 -> J4 pins 1..10 (DB15), J5 -> J6 pins 1..6 (DB9).
`gui_flutter/test/client_app_test.dart` builds both from code and checks the files here are current;
`WRITE_TEST_PAIR=<folder> flutter test test/client_app_test.dart --plain-name "the test pair"` rewrites them.

## Connector configuration example

`connector_config_example.xlsx` is not a netlist: it is the sheet the Configuration tab loads
(Configuration > Connector configuration > Load...) to map tester channels to connector pins - a DB37
`J1` -> `J2` on tester channels 10..46 (pins 1..37), a DB15 pair and a DB9 pair. See `gui_flutter/README.md`.
The app's **Example...** button writes the same file.

## Files

| File | Nets | Use |
|------|------|-----|
| `AV-880_MTX_12net.xlsx` | 12 | Matches the simulator default (`--nets 12`). Good for quick pass/fail/scenario runs. |
| `AV-880_MTX_24net.xlsx` | 24 | Medium harness for layout and regression checks. |
| `AV-880_MTX_118net.xlsx` | 118 | Matches the full demo harness from `buildNets()` in `gui_flutter/lib/design/model.dart`. |
| `netlist_full_256x256.xlsx` | 256 | Full-scale fixture — every one of the instrument's 256 independently-addressed HI/256 LO pins, straight-through (pin N -> pin N). Passes against both `--sim` and real hardware — see below. |

Pin pairs for the first three files above are `(1,2), (3,4), …`, matching
the simulator's `_goodNets()` generator. Net names are the demo harness
names (`PWR_28V_A`, `GND_RET`, …) for the first 22 nets, then `NET_023`,
`NET_024`, etc. Regenerate them with `generate_test_netlists.py` (below).

`netlist_full_256x256.xlsx` is a different kind of file, not from that
generator — it's the `required_format` netlist convention (`Net`, `Source`,
`Conn ID`, `Part Number`, `Src Pin Label`, `Src Pin #`, `Dst Pin #`, `Dst Pin
Label`, `Conn ID B`, `Part Number B`, `Destination`, `Connector Detail`,
`Harness ID` — see `gui_flutter/required_format/README.md`) filled out for
every pin instead of a curated few, straight-through rather than `(1,2),
(3,4)` pairing (matching pin N on both sides is the ordinary case for a
symmetric connector pair — see `example_netlist27072026.xlsx`'s own
straight-through rows and GUI-08 in `PROJECT_LOG.md`). Its `Conn ID`/`Part
Number` columns group into four 128-pin connector blocks (`MTX-A1`/`MTX-A2`
on Side-A, `MTX-B1`/`MTX-B2` on Side-B) — a **draft** fixture proposal, not
a decided one: there is no real fixture connector part number anywhere else
in this repo yet, so `Part Number` reads `AMPHENOL-128CKT (TBD)` on every
row rather than a fabricated real catalog number. See
`gui_flutter/required_format/fixture_connector_layout_256x256.xlsx` for the
same breakdown as a standalone mechanical/procurement reference.

**Now passes against `--sim` too (2026-08-17, GUI-21/CL-55).** This file's straight-through
`1↔1, 2↔2, 3↔3, …` pairing used to read 0 pass in the demo — the simulator's fake harness
(`_goodNets()` in `gui_flutter/lib/htproto/simulator.dart`: pin 1↔2, 3↔4, 5↔6, …) compared
uploaded pairs against its own fixed pairing *by literal value*, independent of whatever netlist
actually got uploaded. `--nets` only ever needed to match *net count* for the three `(1,2),
(3,4)`-paired files above, because they were generated to already match that pattern — this
file's different (but equally valid) pairing convention couldn't, at any `--nets` value. Fixed
at the root (`InstrumentSim._effectiveNets`, GUI-21): the scenario's scripted pass/fail pattern
now applies positionally to whatever was actually uploaded, so `--sim`'s `'pass'` scenario
passes this file too — no `--nets` tuning needed, since verify mode sizes itself to however many
rows were uploaded.

## How to use in the Flutter GUI

**`--nets` no longer needs to match the file you load, for netlist-mode `CONT RUN verify` /
`RES RUN` (2026-08-17, GUI-21/CL-55).** It used to: the simulator only modeled the number of
nets it was told about at launch (`makeScenario(nets: ...)` in
`gui_flutter/lib/htproto/simulator.dart`), compared against the uploaded netlist by literal pin
value, so any net past `--nets` (or using a different pairing convention entirely, see
`netlist_full_256x256.xlsx` above) read NOT CONNECTED. `InstrumentSim._effectiveNets` now sizes
a verify-mode run to however many rows the *uploaded netlist* actually has, applying the
scenario's scripted pass/fail pattern positionally — `--nets` only still matters for **cross-
continuity discovery** (`CONT RUN discover`), which has no netlist to defer to and always scans
the simulator's own fixed `--nets`-sized fake harness.

1. Launch the app with `--sim` (or `--serial,COMx` for real hardware, where none of this
   applies — the instrument reports its own netlist and the demo simulator doesn't exist).
2. Connect.
3. In the Continuity view, switch to **netlist** mode (the cross/net toggle).
4. Click **Select…** in the MTX netbar.
5. Choose **Browse the file system…** and pick any `.xlsx` file from this folder.
6. Run `CONT RUN verify` or `RES RUN` — expect PASS.

The same file can be loaded from the Resistance view — continuity and
resistance share the same MTX netlist.

`gui_flutter/test/demo_fixture_smoke_test.dart` pins the three `AV-880_MTX_*.xlsx` files against
a simulator booted with the matching `--nets`, and `gui_flutter/test/simulator_pairing_test.dart`
pins the `--nets`-independence this section describes (including a file bigger than `--nets`),
so a client demo never regresses on either.

## How to regenerate

```bash
python test_netlists/generate_test_netlists.py
```

The generator is committed alongside the `.xlsx` files so the test data stays
reviewable in diffs even though the binary workbooks are not.

## Connector-layout test files (`TN-*.xlsx`)

The files above only ever exercise the plain `NET`/`HI`/`LO` shape — none of them
have `Conn ID`/`Part Number` columns, so none of them exercise the connector-layout
*guess* (`netlist_file.dart`'s `_guessFixture`/`_guessShape`, the thing that turns a
netlist file into named connectors like "DB9"/"DB37" instead of raw flat pin
numbers — see `PROJECT_LOG.md` GUI-11/GUI-23). These five do, each built to land on
a different code path in that guess:

| File | Nets | What it tests |
|---|---|---|
| `TN-01_symmetric_dsub_pair.xlsx` | 46 | One mating connector pair per block (same `Conn ID` on Source and Destination — an in-line splice, not box-to-box). `GuessedConnector.side` ends up `null` (ambiguous), one shared base sequence. DB9 (9p) then DB37 (37p), both shape-guess `dsub`. |
| `TN-02_distinct_src_dst_connectors.xlsx` | 46 | Box-to-box harness — Source and Destination are genuinely different connectors. Exercises `allSided=true` (separate Source/Destination base sequences) and all three shape guesses at once: DB9 (`dsub`), a 37-pin MIL circular (`circ`), one 46-pin TE CPC block (`rect`). |
| `TN-03_many_small_connectors.xlsx` | 54 | Six small DB9 mating pairs back to back — six separate 9-pin blocks, not one merged connector; stresses block-boundary inference across several consecutive connectors. |
| `TN-04_single_large_connector.xlsx` | 100 | One 100-pin connector, both ends — the "everything is one block" case, no boundary inference needed at all. |
| `TN-05_partial_unused_pins.xlsx` | 26 | A real 9-pin DB9 with only 6 pins wired, followed by a real 37-pin DB37 with only 20 wired. The DB9's unused trailing pins are correctly inferred (extended to just before the DB37 starts) since something else bounds it; the DB37's are **not** — it's the last connector in the file, so nothing bounds its guess and it comes out as a 20-pin connector, not 37. A genuine, documented limit of the guess (see `_fixtureFromGuess` in `app_state.dart`), not a bug in this fixture. |
| `TN-06_conflicting_connector_id.xlsx` | 46 | A real bug, found by hand-editing `TN-01` and turned into a permanent regression case: `DB37-1` is used two different ways in one file — as its own mated pair (pins 10-46, native, like `TN-01`) **and** as the Destination for `DB9-1`'s pins 1-9 (a genuine box-to-box wire, like `TN-02`). Before the fix this corrupted `DB37-1`'s guessed pin count (46 instead of 37) and shifted its offset so pins 1-9's Destination side could never resolve back to it — both ends of that net silently resolved to `DB9-1` instead, drawing as a zero-length "wire" that looked exactly like an open/not-connected net despite passing electrically. Now `DB37-1` keeps its correct 37-pin native range and `GuessedConnector.conflicting` flags the id collision so the operator gets a warning instead of a silently wrong diagram. |

Regenerate with:

```bash
python test_netlists/generate_connector_test_netlists.py
```

`gui_flutter/test/connector_test_netlists_test.dart` reads all six off disk through
the real parser and pins every guess above — including TN-05's asymmetric
6-of-9/20-of-37 result and TN-06's conflict detection — so a change to the guessing
logic can't silently drift without a test noticing.

**Part-number pitfall worth knowing:** `_guessShape` treats any part number
containing `"AMPHENOL"` as **circular**, not rectangular — real Amphenol connectors
come in both. TN-02/TN-04's rectangular case deliberately uses a TE Connectivity CPC
part number instead, so it doesn't trip that keyword.

## Harness-scenario files (`HW-*.xlsx`)

The `TN-*` files above pin the connector-layout *guess*. These nine drive the whole
wiring-diagram pipeline end to end — every connector type and every way wires can meet.
They use the full `required_format` columns (`Net`, `Source`, `Conn ID`, `Part Number`,
`Src Pin Label`, `Src Pin #`, `Dst Pin #`, `Dst Pin Label`, `Conn ID B`, `Part Number B`,
`Destination`, `Connector Detail`, `Harness ID`).

**How a netlist describes a joint.** Rows that share a `Net` name are ONE net:

| Scenario | In the file | Drawn as |
|---|---|---|
| plain wire | one row | a single wire |
| crossed pins | `Connector Detail` = `crossed pin 5 -> 8` | a wire that crosses its neighbour |
| **Y branch** (1 → N) | N rows, same `Net`, same `Src Pin #` | a trunk to a joint dot, one branch per destination (`1:3`) |
| **merge** (N → 1) | N rows, same `Net`, same `Dst Pin #` | the Y mirrored (`3:1`) |
| **multi-drop bus** (N → M) | rows sharing a `Net` on both ends | a diamond node every wire meets at (`2×3`) |
| **inline splice** | `Connector Detail` = `inline butt splice` | a splice bar on the wire |
| twisted pair / shield | labels + `Connector Detail` | plain wires (detail shown in the net inspector) |
| spare pins | connector pins nothing is wired to | hollow dots |

`Src Pin Label` / `Dst Pin Label` are printed beside the pins. A net with a Y or bus joint
fails if ANY of its pairs fails, and each branch is coloured pass/fail on its own.

**The two harness ends.** Side A is the `Conn ID` column (the HI pins), Side B the
`Conn ID B` column (the LO pins), numbered independently. A designator used at both ends
(a mated pair's `DB9-1`) is drawn once in each column, so a mated pair is a harness running
across the diagram rather than a connector wired to itself.

| File | Pairs | What it covers |
|---|---|---|
| `HW-01_dsub_family_mated_pairs.xlsx` | 136 | DB9 / 15 / 25 / 37 / 50, the same designators at both ends (male plug ↔ female socket), null-modem crossed pins |
| `HW-02_circular_connectors.xlsx` | 51 | MS3116, MIL-DTL-38999, M12 and M8 circulars; Y power/ground, twisted pairs, shield drain, crossed M8 |
| `HW-03_rectangular_connectors.xlsx` | 72 | TE CPC, Molex Mini-Fit, Deutsch DT, JST XH, Amphenol rectangular — five connectors gathering into three |
| `HW-04_terminal_blocks_and_modular_jacks.xlsx` | 46 | Phoenix / WAGO terminal blocks, RJ45 (straight and crossover, T568B pairs), RJ11, USB |
| `HW-05_y_joints_branch_and_merge.xlsx` | 52 | Y joints at 1:2, 1:3, 1:4 and 1:6, and N:1 merges of 3 and 5, among plain signals |
| `HW-06_inline_splices_crossed_and_spares.xlsx` | 16 | Nine inline splices, four crossed wires, unwired spare pins |
| `HW-07_multidrop_buses.xlsx` | 28 | CAN H/L, ground and 24 V as 2×3 / 2×2 multi-drop nodes; RS-485 as a 1×3 Y |
| `HW-08_mixed_avionics_harness.xlsx` | 74 | Every connector family and every joint in one harness |
| `HW-09_density_stress_5_types.xlsx` | 256 | Seven connectors of five families on Side B, with Y joints throughout — the full-density rendering case |

Connector families are guessed from the part number (`netlist_file.dart`'s `_guessShape`):
**D-sub** (`DB9`, `DE-9`, `HD-44`), **circular** (`MS3116`, `38999`, `M12`, `M8`),
**rectangular** (`CPC`, `MOLEX`, `DEUTSCH`, `JST`, `RECT`), **terminal block** (`TERMINAL`,
`PHOENIX`, `WAGO`, `MSTB`) and **modular jack** (`RJ45`, `RJ11`, `USB`). The operator confirms
or changes each one in "Confirm the connector layout" before it is applied.

Every file wires the first pin of every connector. The layout is inferred from the pins a file
wires, so a connector whose *first* pins are unwired is indistinguishable from one whose block
starts later; the guess then warns when more pins are wired than the part number has
(`GuessedConnector.exceedsPart`).

Regenerate with:

```bash
python test_netlists/generate_harness_scenarios.py
```

`gui_flutter/test/harness_scenarios_test.dart` loads every file through the real parser and
`AppState` — connector families and ends, pin resolution, joint kinds, per-branch results, and
the diagram painted at several window sizes in both themes.
