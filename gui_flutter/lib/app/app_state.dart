/// Application state: the design's closure variables plus the live protocol
/// layer that drives them.
///
/// Two files fold into this one:
///
///   * the `<script>` block of `gui/htweb/index.html` — the net model, the
///     gating rules in `can()`, `updateControls()`, `resetAll()`,
///     `finishStage1()`, the modals and the log.
///   * `gui/htweb/live.js` — the protocol layer that replaces the design's
///     three simulated run functions with instrument-driven ones.
///
/// In the shipped web GUI `live.js` is always loaded, and `S.setRun(...)`
/// rebinds `runCont` / `runRes` / `runHv` before anything can call them. The
/// design's simulated bodies are therefore dead code in production, and are
/// not ported: [runCont], [runRes] and [runHv] below are the live versions.
///
/// The safety rules from brief 2 and 3.5 are enforced HERE as well as in the
/// firmware, because the GUI must never be the only thing enforcing them:
///
///   - "safe to handle" comes from !SAFE and nothing else. Not from a run
///     ending, not from event ordering, not from silence.
///   - link loss forces "unknown" and disables everything that could
///     energise; it never degrades to "safe".
///   - arming is dropped by any !FIXTURE, any !SAFE, any !STATE idle, and any
///     link trouble.
///   - HV controls are enabled only from the fixture the INSTRUMENT reports.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../design/model.dart';
import '../design/widgets.dart' show PillVariant;
import 'build_tag.dart';
import '../htproto/codec.dart' as proto;
import '../htproto/connection.dart';
import '../htproto/messages.dart' as msg;
import '../htproto/pin_map.dart';
import '../htproto/netlist_file.dart';
import 'report.dart';
import 'report_format.dart';
import 'run_history.dart';

/// matches PROTO_HV_LIVE_MV in the firmware
const int kHvLiveMv = 50000;

/// Shown beside every Run control while there is no link to the instrument.
const String kNotConnectedReason =
    'Not connected: choose the port and press Connect first';

class LogEntry {
  final double t;
  final String lvl;
  final String src;
  final String message;

  /// Real wall-clock time the entry was made. [t] is a synthetic on-screen
  /// clock for the engineering console; this is what a saved log file uses.
  final DateTime? wall;
  const LogEntry(this.t, this.lvl, this.src, this.message, [this.wall]);
}

/// One line of raw wire traffic — the exact text `SessionLogger` writes to
/// the session file's `[tx]`/`[rx]` lines, surfaced live instead of read back
/// off disk. `dir` is `'tx'` or `'rx'`.
class WireLogEntry {
  final DateTime t;
  final String dir;
  final String text;
  const WireLogEntry(this.t, this.dir, this.text);

  /// The real bytes this line was sent/received as, space-separated hex.
  /// The wire protocol is ASCII, so `text`'s code units already are those
  /// bytes — this is not a reconstruction, just a different rendering of the
  /// same real data `text` holds.
  String get hexText => text.codeUnits
      .map((u) => u.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');
}

class PillState {
  final PillVariant variant;
  final String text;
  const PillState(this.variant, this.text);
}

/// One row of the status-bar port selector — the UI-side twin of `PortInfo`
/// in `htproto/serial_transport.dart`. Defined here so this file (and its
/// tests) never pull in the native serial library; `main.dart` adapts
/// `availableSerialPorts()` to it.
class PortEntry {
  final String name;
  final String description;
  const PortEntry(this.name, this.description);
}

class AppState extends ChangeNotifier {
  // -------------------------------------------------------------------------
  // the design's model
  // -------------------------------------------------------------------------

  // Empty until a real netlist exists - either NETLIST GET returns a
  // non-empty list from a connected instrument, or the operator loads one
  // (file browse / cross-continuity save), both via rebuildNets(). Used to
  // seed this with buildNets()'s 118-net fake "AV-880" demo harness, which
  // rendered in the wiring diagram, resistance histogram/ranked table and
  // net inspector before any netlist was ever loaded, even though nlMtx.loaded
  // correctly read false. See "GUI Reality Check", cause A.
  List<Net> nets = <Net>[];
  late Map<String, Net> netAt = buildNetAt(nets);
  late int netc = nets.length;

  /// Wires-as-drawn: one per net, where [netc] counts the (hi, lo) pairs the
  /// instrument verifies. They differ whenever a net has Y branches.
  int get netCount => nets.length;

  late MtxNetlist nlMtx;
  late HvNetlist nlHv;
  late FixNetlist nlFix; // kFix (design/model.dart) is always some fixture -
  // real once a netlist's connector layout is guessed/confirmed
  // (setActiveFixture), the coded-in default demo shape otherwise - but
  // nlFix.loaded only ever tracks whether that fixture came from a real
  // file/guess, not whether kFix exists (there is no protocol command to
  // read fixture geometry back from the instrument).

  /// HV cards detected on I2C2
  // MOCK: nothing detects this. `stack` is set only by the operator's own Seg
  // control (pickStack/setStack) - there is no protocol field carrying a real
  // I2C2-detected card count, despite the doc comment and the UI text above it.
  int stack = 3;

  /// "net" | "cross"
  String cmode = 'net';

  /// "good" | "bad" — presentational only, per the README
  String scenario = 'good';

  /// Set only under `--sim`: switches the built-in simulator between a good
  /// harness (`false`) and a faulty one (`true`). Null with real hardware,
  /// where there is nothing to switch and the demo selector is hidden.
  final void Function(bool faulty)? demoScenario;

  /// `Demo harness` selector: change the simulated harness and start over.
  void pickDemoScenario(bool faulty) {
    scenario = faulty ? 'bad' : 'good';
    demoScenario?.call(faulty);
    resetAll();
    log('info', 'demo',
        'simulated harness set to ${faulty ? "faulty" : "good"}');
  }

  /// null | "cont" | "res" | "insul" | "hv"
  String? running;
  bool onHv = false;

  /// null | "pass" | "fail", keyed cont / res / hv
  final Map<String, String?> R = {'cont': null, 'res': null, 'hv': null};
  final Map<String, bool> faultsOn = {'f06': false, 'f08': false, 'f04': false};

  bool tested = false;
  double? scanX;
  Net? selNet;
  Net? hoverNet;

  /// "all" | "fault" | "conn"
  String filter = 'all';
  String? selConn;

  /// which rail tab is showing
  String view = 'run';

  bool logOpen = false;
  final List<LogEntry> logs = <LogEntry>[];
  double _lt = 0.4;
  String logLineText =
      '[   0.000] INFO  bsp   Board_Init complete — idle state safe';

  /// 'ops' (the human-readable log above) | 'wire' (raw tx/rx traffic).
  /// Independent of [logOpen] — switching tabs while collapsed just changes
  /// what the next expand shows.
  String logView = 'ops';

  /// Raw wire traffic — exactly what `SessionLogger` writes to the session
  /// file, surfaced live. Capped: a heartbeat every 2 s plus every streamed
  /// run event adds up over a full shift, and this is operator-visible
  /// scrollback, not the audit trail — the session file on disk is already
  /// complete and unbounded; this doesn't need to be too.
  static const int wireLogCap = 2000;
  final List<WireLogEntry> wireLog = <WireLogEntry>[];

  /// Console tab option: render each wire line as the actual bytes sent/
  /// received (space-separated hex) instead of the decoded ASCII text. The
  /// protocol is line-based ASCII, so `text.codeUnits` already is the real
  /// byte sequence — no separate raw-byte capture needed to show it.
  bool wireLogHex = false;
  void toggleWireHex() {
    wireLogHex = !wireLogHex;
    notifyListeners();
  }

  final math.Random _rand = math.Random();

  // -- verdict panel --
  String vTitle = 'READY';
  String vSub =
      'Harness on J-MTX. Run continuity and resistance; HV unlocks only after both pass.';
  String vStage = '—';
  String vElapsed = '00.0 s';

  /// `renderFaults()` sets `#vFaults` to the open count, or to "0" while a run
  /// is in flight with none found yet, or to an em dash when idle.
  String get vFaults {
    final n = faultList.length;
    if (n == 0) return running != null ? '0' : '—';
    return '$n';
  }

  // -- fixture sequence --
  String sb1S = 'active';
  PillState sb1Pill = const PillState(PillVariant.idle, 'Ready');
  String sb2S = 'lock';
  PillState sb2Pill = const PillState(PillVariant.idle, 'Waiting');
  bool gateArmed = false;

  // -- header --
  String stFix = 'J-MTX · mode 1';
  PillState statePill = const PillState(PillVariant.idle, 'Ready');
  PillState hvPill = const PillState(PillVariant.idle, 'HV Safe');
  PillState hvStatePill = const PillState(PillVariant.idle, 'Safe');
  bool hvLive = false;

  // -- domain cards --
  String dContS = 'idle';
  String dResS = 'idle';
  String dHvS = 'lock';
  String dcN = '—';
  String drN = '—';
  String dhN = '—';
  double dcBar = 0;
  double drBar = 0;
  double dhBar = 0;

  // -- continuity tallies --
  String ctFound = '—';
  String ctMiss = '—';
  String ctExtra = '—';
  String auNets = '—';
  String auNodes = '—';
  String auMulti = '—';
  String auCols = '—';

  // -- HV rail --
  // All six below are REAL, updated live from HvEvent.millivolts (rail) and
  // the last-tested net's !INSUL result (leakage) in paintLink().
  int gRail = 0;
  double gTrack = 0;
  String mLeak = '0.000';
  String mSense = '0.000';
  bool mLeakBad = false;
  String hzRail = '0 V';
  String hzLeak = '0.000 V';

  // -- relays --
  Net? relayNet;
  bool relayLeak = false;

  // -- cross discovery --
  bool saveNlEnabled = false;
  String crossNote =
      'Run cross continuity to build a netlist from the harness itself.';

  // -- modals --
  bool mdNlOpen = false;
  bool mdVerifyOpen = false;
  bool mdMtxOpen = false;

  /// The "before the insulation test" prerequisites prompt - see
  /// [runInsulation]. Shown whenever insulation is requested while the
  /// harness has not been through (and passed) Mode 1.
  bool mdPreOpen = false;

  /// The operator chose "Continue anyway" and is running insulation without a
  /// completed continuity + resistance pass. Carried into the pre-HV
  /// verification list (shown as skipped, not failed) and cleared by
  /// [resetAll].
  bool preTestsSkipped = false;

  /// Continuity *and* resistance both passed on J-MTX this session.
  bool get preTestsDone => R['cont'] == 'pass' && R['res'] == 'pass';
  bool ackChecked = false;

  // -------------------------------------------------------------------------
  // the live layer's instrument state, as told to us
  // -------------------------------------------------------------------------

  bool link = false;
  String linkDetail = 'not connected';
  proto.State? instState;
  proto.Fixture? instFixture;
  int hvMv = 0;
  bool armed = false;

  /// unknown | safe | live — never inferred
  String handling = 'unknown';

  /// A latched fault. The only recovery is `>FAULT CLEAR` (brief §3.2.1,
  /// FW-10) — never automatic, always a deliberate operator action.
  bool get inFault => instState == proto.State.fault;

  String? runKind;
  int doneCount = 0;
  int totalCount = 0;
  msg.LimitsReply? limits;
  msg.CalReply? cal;

  /// FW-14/DS18B20 board temperature, from the last `!TEMP` event. Null until
  /// a read has actually succeeded — a missing/unpowered sensor or a bad CRC
  /// answers `>TEMP READ` with nothing at all, so there is no reply to show
  /// "unknown" from either; the UI must tell "never read" from "stale" using
  /// [boardTempAt] rather than invent a value.
  int? boardTempDeciC;
  DateTime? boardTempAt;

  /// The continuity ADC reading from the last `MANUAL PATH` (`!MANUAL`
  /// event, GUI-06). Null until one has actually arrived — cleared on
  /// `MANUAL OFF` since the path that produced it is no longer closed.
  int? manualAdcMv;
  int? manualAdcCode;

  /// `MANUAL SWEEP` state (GUI-06) — a diagnostic action, not one of the
  /// three staged tests, so it's tracked separately from `running`/
  /// `runKind` and never touches `_contRows`/the Continuity report.
  bool sweeping = false;
  int? sweepHi;
  final List<int> sweepFound = [];

  /// `BUS SCAN` state (GUI-06) — real per-device results, only for the
  /// subset the firmware actually probes (Matrix Card, ADS124S08 and each HV
  /// card's relay expanders; not the HV DAC/ADCs - see `commands.busScan()`). Separate from
  /// the Bus map panel's own fixed reference text, which this does not
  /// replace or validate.
  bool busScanning = false;
  final List<(String name, bool ok)> busScanResults = [];
  DateTime? busScanAt;

  /// `CAL RUN` state (GUI-06) — the last standalone Kelvin measurement's
  /// result, including whether the HW-04 ratiometric reference worked (the
  /// one field `!RES` doesn't carry). Null until a result has arrived.
  bool calRunning = false;
  msg.CalResultEvent? lastCalResult;

  /// From `>ID`, fetched once on connect. Null until then - the status bar
  /// falls back to a "not yet known" label rather than a guessed version.
  String? fwVersion;

  /// When the connected firmware was built (the `build=` field of `>ID`), as
  /// `YYYY-MM-DDTHH:MM:SS`. Null until connected, or for firmware that
  /// predates the field.
  String? fwBuild;

  /// Operator-entered, session-scoped (not persisted) — set once on the
  /// status bar, carried into every `required_format` test report generated
  /// after that (see `report.dart`). Both blank by default, same as the
  /// real `required_format` samples' `Operator` field.
  String dutId = '';
  String operatorName = '';

  void setDutId(String v) {
    dutId = v;
    notifyListeners();
  }

  void setOperatorName(String v) {
    operatorName = v;
    notifyListeners();
  }

  final ConnectionManager cm;

  /// where [connect] aims — the COM port name on a serial link, mutable so
  /// the port selector can re-aim it
  String host;

  /// The second half of the target: a TCP port on [TcpTransport], a baud rate
  /// on a serial link. `main.dart` resolves which via `linkPortFor`.
  int port;

  /// Whether the link is a COM port. False under `--sim` and `--host`, where
  /// the transport is a socket and a port picker would be meaningless — the
  /// status bar hides the dropdown and refresh rather than let the operator
  /// aim a socket at "COM7".
  final bool serialLink;

  /// Enumerates the serial ports for the selector. Injected from `main.dart`,
  /// which adapts `availableSerialPorts()`; the default is "no ports".
  final List<PortEntry> Function() listPorts;

  /// the ports the last [refreshPorts] found
  List<PortEntry> ports = const [];

  /// Opens the native "pick a file" dialog and reads it. Injected from
  /// `main.dart`, which adapts `netlist_picker_io.dart`'s `pickNetlistFile()`
  /// — the same isolation `listPorts` uses to keep the native serial library
  /// out of this file and its tests; here it is `file_picker`'s platform
  /// channel instead. Returns null if the operator cancelled. The default is
  /// "nothing ever picked", for tests that never inject one.
  final Future<(String name, Uint8List bytes)?> Function() pickNetlistFile;

  /// The same, for the connector configuration sheet (its own dialog title).
  /// Falls back to [pickNetlistFile] when none is injected.
  final Future<(String name, Uint8List bytes)?> Function() pickConfigFile;

  static Future<(String, Uint8List)?> _noPick() async => null;

  /// GUI-05: where completed runs are recorded — stored on the GUI host, not
  /// the instrument (decided 2026-08-12). Defaults to in-memory only, so the
  /// existing test suite never touches disk unless a test explicitly passes
  /// a real directory. `main.dart` passes `defaultHistoryDir()`.
  final RunHistoryStore history;

  /// Opens the native "save file" dialog for exporting run history to CSV.
  /// Injected the same way as [pickNetlistFile] — keeps `file_picker`'s
  /// platform channel out of this file and its tests. Default is "nothing
  /// ever gets a path", which makes [exportHistoryCsv] a no-op in tests that
  /// never inject one.
  final Future<String?> Function({
    required String dialogTitle,
    required String fileName,
    required List<String> allowedExtensions,
  }) pickSavePath;

  static Future<String?> _noSavePath({
    required String dialogTitle,
    required String fileName,
    required List<String> allowedExtensions,
  }) async =>
      null;

  /// the selector's pending choice, set by [choosePort] and preselected from
  /// `--serial` or the first enumerated port; becomes [host] when [connectTo]
  /// opens the link
  String? selPort;

  /// A connect is in flight. The button reads "Connecting…" and stops
  /// accepting clicks: a second [connect] tears the first one's half-open link
  /// down inside `cm.connect`, so an impatient double-click used to guarantee
  /// the failure it was reacting to.
  bool connecting = false;

  static List<PortEntry> _noPorts() => const [];

  AppState({
    required this.cm,
    required this.host,
    required this.port,
    this.serialLink = true,
    List<PortEntry> Function()? listPorts,
    Future<(String, Uint8List)?> Function()? pickNetlistFile,
    Future<(String, Uint8List)?> Function()? pickConfigFile,
    RunHistoryStore? history,
    this.reportsDir,
    Future<String?> Function({
      required String dialogTitle,
      required String fileName,
      required List<String> allowedExtensions,
    })? pickSavePath,
    this.demoScenario,
  })  : listPorts = listPorts ?? _noPorts,
        pickNetlistFile = pickNetlistFile ?? _noPick,
        pickConfigFile = pickConfigFile ?? pickNetlistFile ?? _noPick,
        history = history ?? RunHistoryStore(),
        pickSavePath = pickSavePath ?? _noSavePath {
    // Nothing has been loaded yet - true before any connection or netlist
    // selection, and (per GUI Reality Check cause A) also true of a freshly
    // connected real instrument, whose netlist is RAM-only and empty on
    // every boot. connect() confirms this against the instrument once linked
    // (nlMtx.loaded = false when NETLIST GET comes back empty); nothing
    // needs to happen here to "clear" a placeholder, because there is none.
    nlMtx = MtxNetlist(
      loaded: false,
      nets: 0,
      pins: 0,
      origin: 'file',
    );
    nlHv = HvNetlist(loaded: false);
    nlFix = FixNetlist(
      loaded: false,
      name: kFix.name,
      conns: kFix.connectors.length,
      pins: kFixPins,
    );

    layoutFixture();
    setStack(3, quiet: true);
    setMode('net', quiet: true);
    resetAll(quiet: true);

    // The design's boot log, before the link says anything.
    _bootLog();
  }

  /// Printed at app startup, before any connection exists - so it can only
  /// state what is actually true at that point (nothing has been scanned or
  /// read from an instrument yet), not describe a bus scan or netlist load
  /// that hasn't happened.
  void _bootLog() {
    log('info', 'app', 'HT_MK1 console started — not yet connected');
  }

  // -------------------------------------------------------------------------
  // log
  // -------------------------------------------------------------------------

  /// `function log(lvl,src,msg)`
  void log(String lvl, String src, String message) {
    _lt += 0.03 + _rand.nextDouble() * 0.4;
    logs.add(LogEntry(_lt, lvl, src, message, DateTime.now()));
    logLineText = '[${_lt.toStringAsFixed(3).padLeft(8)}] '
        '${lvl.toUpperCase().padRight(4)}  $src   $message';
    notifyListeners();
  }

  void toggleLog() {
    logOpen = !logOpen;
    notifyListeners();
  }

  void setLogView(String v) {
    logView = v;
    notifyListeners();
  }

  /// `ConnectionManager`'s `onWire` — every line sent and every line
  /// received, exactly as the session file records it (brief 3.5.5: every
  /// byte, both directions). This is the operator-visible twin of that file;
  /// it never filters or reformats a line, so what's on screen is provably
  /// what went over the wire.
  void onWire(String direction, String text) {
    wireLog.add(WireLogEntry(DateTime.now(), direction, text));
    if (wireLog.length > wireLogCap) {
      wireLog.removeRange(0, wireLog.length - wireLogCap);
    }
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // netlists
  // -------------------------------------------------------------------------

  /// `function stackMatch()`
  bool stackMatch() => nlHv.loaded && nlHv.cards == stack;

  /// `function hvConnName()`
  String hvConnName() => stack == 1 ? 'J-HV1' : 'J-HV1–$stack';

  /// `function loadMtx(name,origin)`
  void loadMtx(String name, String origin) {
    nlMtx = MtxNetlist(
      loaded: true,
      name: name,
      nets: netc,
      pins: netc * 2 + 8,
      time: clock(),
      origin: origin,
    );
    log('ok', 'prog',
        'MTX netlist loaded: $name — $netc nets. Bound to continuity and resistance.');
    updateControls();
  }

  /// `function loadHv(name,cards,nets)`
  void loadHv(String name, int cards, int netCount) {
    nlHv = HvNetlist(
        loaded: true, name: name, cards: cards, nets: netCount, time: clock());
    log('ok', 'prog',
        'HV netlist loaded: $name — $netCount nets, $cards-card map.');
    if (!stackMatch()) {
      log('warn', 'prog',
          'HV netlist declares $cards cards, $stack fitted — ${(cards - stack) * 64} nets unreachable');
    }
    updateControls();
  }

  void unloadNetlist(String which) {
    if (which == 'mtx') {
      nlMtx.loaded = false;
      log('warn', 'prog',
          'MTX netlist unloaded — netlist continuity and resistance blocked');
    } else {
      nlHv.loaded = false;
      _hvRows = const [];
      _hvPairs = const [];
      _hvByHi = const {};
      log('warn', 'prog', 'HV netlist unloaded — insulation test blocked');
    }
    updateControls();
  }

  // -------------------------------------------------------------------------
  // HV stack
  // -------------------------------------------------------------------------

  /// `function setStack(n)`
  void setStack(int n, {bool quiet = false}) {
    stack = n;
    setRelays(null);
    if (!quiet) {
      updateControls();
    }
  }

  void pickStack(int n) {
    setStack(n);
    log('info', 'bsp',
        kCustomerBuild ? '$stack-card HV stack set' : 'I2C2 rescan — $stack-card HV stack detected');
  }

  // -------------------------------------------------------------------------
  // continuity mode
  // -------------------------------------------------------------------------

  /// `function setMode(m)`
  void setMode(String m, {bool quiet = false}) {
    cmode = m;
    if (!quiet) updateControls();
  }

  String get scScope =>
      cmode == 'net' ? '624 reads · est 3 s' : '65,536 reads · est 18 s @ 400 kHz';

  String get mxHint => cmode == 'net'
      ? 'click a wire or a pin to inspect the net'
      : 'one HS energised at a time, all 256 LS read';

  /// `$("#dcCond")` — chip/bus detail (AD7476, SPI3, OPTO_CNTR) is
  /// developer-only, dropped from customer builds.
  String get dcCond => cmode == 'net'
      ? 'Netlist mode · ${nlMtx.loaded ? nlMtx.nets : "—"} pairs'
          '${kCustomerBuild ? "" : "\n3.3 V · AD7476 U4 · SPI3\nOPTO_CNTR = LOW"}'
      : 'Cross continuity · 65,536 reads'
          '${kCustomerBuild ? "" : "\n3.3 V · AD7476 U4 · SPI3"}\n'
          'one to many discovery';

  /// `$("#dcU")`
  String get dcU => cmode == 'net'
      ? 'of ${nlMtx.loaded ? nlMtx.nets : "—"} verified'
      : 'nets discovered';

  /// `$("#dhCond")` — chip/bus detail (AD7476, SPI2-iso) is developer-only,
  /// dropped from customer builds.
  String get dhCond => kCustomerBuild
      ? '500 V DC\nown netlist · $stack-card stack'
      : '500 V DC · MHV05 reed\nAD7476 U302 · SPI2-iso\n'
          'own netlist · $stack-card stack';

  // -------------------------------------------------------------------------
  // relays
  // -------------------------------------------------------------------------

  /// `function setRelays(net,leak)`
  void setRelays(Net? net, [bool leak = false]) {
    relayNet = net;
    relayLeak = leak;
  }

  /// `$("#hvNetLbl")`
  String get hvNetLbl {
    final net = relayNet;
    if (net == null) return 'idle — all relays open';
    var closed = 0;
    for (var ci = 0; ci < stack; ci++) {
      for (var i = 0; i < 64; i++) {
        if (ci == net.card && i == net.relay) continue;
        closed++;
      }
    }
    return 'H${net.card + 1} HS-${pad(net.relay, 2)}  ·  ${net.name}  ·  '
        '$closed LS closed, own return open';
  }

  /// The class `setRelays` puts on one cell.
  /// "" | "closed" | "src" | "leak" | "absent"
  ///
  /// `!INSUL <net> <leak_mohm> <verdict>` reports a pass/fail for the net
  /// under test, not which of the many closed LS return relays the leakage
  /// path actually used — the firmware has no way to attribute it to one.
  /// So "leak" marks the one relay a failure genuinely is known to involve:
  /// the failing net's own HS source relay, red instead of the usual
  /// highlight. This used to hardcode a fixed (card 0, index 22) cell on the
  /// LS grid regardless of which net or relay actually failed.
  String relayCell({required bool low, required int card, required int index}) {
    if (card >= stack) return 'absent';
    final net = relayNet;
    if (net == null) return '';
    final isNetRelay = card == net.card && index == net.relay;
    if (!low) {
      if (!isNetRelay) return '';
      return relayLeak ? 'leak' : 'src';
    }
    if (isNetRelay) return '';
    return 'closed';
  }

  // -------------------------------------------------------------------------
  // gating — `function can(test)`
  // -------------------------------------------------------------------------

  (bool, String) can(String test) {
    if (running != null) return (false, 'A test is already running');
    if (!link) return (false, kNotConnectedReason);
    if (test == 'cont') {
      if (onHv) {
        return (false, 'Harness is on J-HV — reset to return it to J-MTX');
      }
      if (cmode == 'net' && !nlMtx.loaded) {
        return (
          false,
          'Netlist mode needs the MTX netlist — or switch to cross continuity'
        );
      }
      return (true, '');
    }
    if (test == 'res') {
      if (onHv) {
        return (false, 'Harness is on J-HV — reset to return it to J-MTX');
      }
      if (!nlMtx.loaded) {
        return (
          false,
          'Resistance needs the MTX netlist for the pair list and limits'
        );
      }
      return (true, '');
    }
    if (test == 'hv') {
      if (!onHv) {
        return R['cont'] == 'pass' && R['res'] == 'pass'
            ? (false, 'Confirm the harness has been moved to J-HV first')
            : (false, 'Continuity and resistance must pass before HV unlocks');
      }
      // the HV netlist is requested by the run flow, not blocked here
      return (true, '');
    }
    return (false, '');
  }

  // -------------------------------------------------------------------------
  // insulation entry point - the two Mode 1 tests are normally required
  // first, but the operator may deliberately run without them
  // -------------------------------------------------------------------------

  /// Every "Run insulation" control goes through here, not [requestHv]
  /// directly. On the HV fixture it carries straight on to the usual
  /// netlist + 500 V confirmation prompts. Anywhere else it first asks about
  /// the prerequisites: the harness must have passed continuity and
  /// resistance on J-MTX and been moved - or the operator says "continue
  /// anyway" and the pre-tests are skipped.
  void runInsulation() {
    if (running != null) return;
    if (onHv) {
      if (can('hv').$1) requestHv();
      return;
    }
    mdPreOpen = true;
    log('info', 'seq',
        'insulation requested — asking the operator about the Mode 1 pre-tests');
    notifyListeners();
  }

  /// The prerequisites prompt's go-ahead. [skipped] is true for "Continue
  /// anyway". Declares the harness on J-HV to the instrument (`FIXTURE hv` -
  /// the only thing the firmware itself requires before arming) and carries
  /// on into the normal HV prompts.
  Future<void> continueToInsulation({required bool skipped}) async {
    mdPreOpen = false;
    preTestsSkipped = skipped;
    if (skipped) {
      log(
          'warn',
          'seq',
          'insulation started WITHOUT a completed continuity + resistance '
              'pass — operator chose Continue anyway');
    }
    await confirmHandover();
    requestHv();
  }

  /// The prerequisites prompt's "Go to Mode 1".
  void goToMode1() {
    mdPreOpen = false;
    go('cont');
  }

  // -------------------------------------------------------------------------
  // auto scan - cross continuity with no netlist, to learn what is connected
  // -------------------------------------------------------------------------

  /// An auto scan is in flight and its completion must not count as Mode 1.
  bool _autoScanRun = false;

  /// [cmode] was switched to 'cross' by an auto scan and is handed back to
  /// 'net' once the operator leaves the Auto Scan view.
  bool _autoModeRestore = false;

  /// What the last scan found: one `(hi, lo)` pin pair per connection.
  List<(int, int)> get discoveredPairs => List.unmodifiable(_discovered);

  /// True once a cross-continuity / Auto-Scan sweep has run to its `!DONE`
  /// (cleared when a new sweep starts or the session is reset). A sweep that
  /// found nothing is still a finished sweep - every combination was tested and
  /// came back open - which `discoveredPairs.isEmpty` alone cannot say.
  bool crossSweepDone = false;

  (bool, String) get canAutoScan {
    if (running != null) return (false, 'A test is already running');
    if (!link) return (false, kNotConnectedReason);
    if (onHv) {
      return (false, 'Harness is on J-HV — reset to return it to J-MTX');
    }
    return (true, '');
  }

  /// Runs cross continuity (the firmware's `CONT RUN discover`) on whatever
  /// is plugged into J-MTX, with no netlist loaded or needed. It is a survey,
  /// not a verdict: it never counts towards the Mode 1 pass that unlocks
  /// insulation (see the end of [_onDone]).
  Future<void> runAutoScan() async {
    if (!canAutoScan.$1) return;
    _autoScanRun = true;
    _autoModeRestore = true;
    setMode('cross', quiet: true);
    await runCont();
    if (running == null) {
      // refused by the instrument - nothing is in flight to own the mode
      _autoScanRun = false;
      if (view != 'auto') _restoreNetMode();
    }
  }

  /// A cross-continuity run (not an auto scan) is being started: it is sent as
  /// `CONT RUN cross`, limited to the netlist's own pins.
  bool _crossLimited = false;

  /// Cross Continuity: tests every source pin of the loaded netlist against
  /// every destination pin of the loaded netlist - nothing outside the
  /// netlist - and reports what is connected (`CONT RUN cross`). Like an auto
  /// scan it is not Mode 1: it never unlocks insulation.
  Future<void> runCrossContinuity() async {
    if (!canAutoScan.$1 || !nlMtx.loaded) return;
    _autoScanRun = true;
    _autoModeRestore = true;
    _crossLimited = true;
    setMode('cross', quiet: true);
    try {
      await runCont();
    } finally {
      _crossLimited = false;
    }
    if (running == null) {
      _autoScanRun = false;
      if (view != 'auto') _restoreNetMode();
    }
  }

  void _restoreNetMode() {
    if (!_autoModeRestore || running != null) return;
    _autoModeRestore = false;
    cmode = 'net';
  }

  // -- derived control state, from `updateControls()` --

  PillState pillFor(String t) {
    if (running == t || (t == 'hv' && running == 'insul')) {
      return const PillState(PillVariant.acc, 'Running');
    }
    return switch (R[t]) {
      'pass' => const PillState(PillVariant.ok, 'Pass'),
      'fail' => const PillState(PillVariant.bad, 'Fail'),
      _ => const PillState(PillVariant.idle, 'Not run'),
    };
  }

  String get cvWhy {
    final why = can('cont').$2;
    if (why.isNotEmpty) return why;
    return cmode == 'net'
        ? "verifies the netlist's expected pairs"
        : 'builds a netlist from the harness';
  }

  String get rvWhy {
    final why = can('res').$2;
    return why.isNotEmpty ? why : 'measures the pairs the netlist declares';
  }

  /// `.rail button` badge class: null | "st-pass" | "st-fail" | "st-lock"
  String? railBadge(String t) {
    if (R[t] == 'pass') return 'st-pass';
    if (R[t] == 'fail') return 'st-fail';
    if (t == 'hv' && !onHv) return 'st-lock';
    return null;
  }

  /// `body.dataset.stage2`
  String get stage2 => onHv ? 'open' : 'lock';

  /// The big action button: label, hint, and which style.
  ({String label, String hint, bool disabled, String style}) get actButton {
    if (running != null) {
      return (label: 'Stop', hint: 'Esc', disabled: false, style: 'stop');
    }
    if (!onHv && R['cont'] == 'pass' && R['res'] == 'pass') {
      return (
        label: 'Move DUT',
        hint: 'see below',
        disabled: true,
        style: 'normal'
      );
    }
    if (onHv && R['hv'] == null) {
      return (label: 'Run Insul', hint: '500 V', disabled: false, style: 'hv');
    }
    if (R['cont'] == null && R['res'] == null) {
      return (
        label: 'Run Mode 1',
        hint: 'F5',
        disabled: false,
        style: 'normal'
      );
    }
    return (label: 'Reset', hint: 'Esc', disabled: false, style: 'normal');
  }

  /// `body.dataset.phase`
  String get phase {
    final doneS1 =
        running == null && !onHv && R['cont'] == 'pass' && R['res'] == 'pass';
    final anyFail =
        R['cont'] == 'fail' || R['res'] == 'fail' || R['hv'] == 'fail';
    if (running != null) return 'running';
    if (doneS1) return 'hold';
    if (onHv && R['hv'] == null) return 'armed';
    if (anyFail) return 'fail';
    if (R['hv'] == 'pass') return 'pass';
    return '';
  }

  void updateControls() => notifyListeners();

  // -------------------------------------------------------------------------
  // views and selection
  // -------------------------------------------------------------------------

  /// `function go(v)`
  void go(String v) {
    final leavingAuto = view == 'auto' && v != 'auto';
    view = v;
    if (leavingAuto) _restoreNetMode();
    notifyListeners();
  }

  /// The MTX netbar's "Select…"/"Change…". Opens [MtxNetlistModal], which
  /// offers both ways to give the instrument an MTX netlist: browse a real
  /// file ([browseMtxNetlist]), or build one from the harness itself with
  /// cross-continuity + "Save as MTX netlist" (`confirmGoToBuildMtxNetlist`
  /// routes there).
  ///
  /// Used to jump straight to cross mode with only a log-panel line
  /// explaining why (`AppState.log`, collapsed by default) — from the
  /// operator's side that read as "I clicked Select… and nothing happened."
  /// The modal fixes that by explaining the two options up front instead of
  /// silently navigating.
  void openMtxNlExplainer() {
    mdMtxOpen = true;
    notifyListeners();
  }

  void confirmGoToBuildMtxNetlist() {
    mdMtxOpen = false;
    setMode('cross', quiet: true);
    go('cont');
    log('info', 'nl',
        'switched to cross continuity — run it, then Save as MTX netlist');
  }

  /// [MtxNetlistModal]'s "Browse for a netlist file…" — reads real (hi, lo)
  /// pin pairs from an Excel netlist and uploads them exactly the way
  /// [saveDiscoveredNetlist] does for a cross-continuity scan, just sourced
  /// from a file instead of a 256-pin sweep. Operators who already have a
  /// netlist spreadsheet from the harness design should not have to run
  /// discovery to get the instrument one.
  Future<void> browseMtxNetlist() async {
    final picked = await pickNetlistFile();
    if (picked == null) return; // operator cancelled
    final (name, bytes) = picked;
    await loadMtxNetlistBytes(name, bytes);
  }

  /// Loads the continuity / resistance netlist from workbook [bytes] — the
  /// second half of [browseMtxNetlist], also used by the client app's netlist
  /// editor, which builds the workbook itself. Returns whether the instrument
  /// accepted the upload.
  Future<bool> loadMtxNetlistBytes(String name, Uint8List bytes) async {
    final ParsedNetlist parsed;
    try {
      // with a connector configuration the same pin number on two connectors is
      // two wires: duplicates are judged once the pins are tester channels
      parsed = parseNetlistWorkbook(bytes,
          fileName: name, checkDuplicates: pinMap == null);
    } on NetlistFileFormatException catch (exc) {
      log('fail', 'nl', 'could not read $name — $exc');
      return false;
    }
    // With a connector configuration loaded the netlist's pins are CONNECTOR
    // pins (Conn ID + pin): turn them into tester channels first.
    final rows = pinMap == null
        ? parsed.pairs
        : _channelsFromConnectorPins(parsed.pairs, name);
    if (rows == null) return false;
    mdMtxOpen = false;
    nlHarnessId = parsed.harnessId;
    // GUI-11: if the file had Conn ID/Part Number columns, apply the
    // guessed connector layout immediately (so the wiring diagram/tables
    // reflect it right away) and open the confirmation panel so the
    // operator can fix a wrong shape guess or a pin count that came up
    // short (see _fixtureFromGuess) before relying on it. Remembers the
    // previous fixture so cancelling reverts cleanly.
    // With a connector configuration, the configuration IS the layout.
    final guess = pinMap == null ? parsed.fixture : null;
    if (guess != null && guess.isNotEmpty) {
      fixtureBeforeGuess = kFix;
      setActiveFixture(_fixtureFromGuess(guess, rows));
      mdFixtureOpen = true;
      log('info', 'nl',
          'connector layout guessed from $name — ${guess.length} connectors, review before running');
      for (final g in guess.where((g) => g.exceedsPart)) {
        log('warn', 'nl',
            '${g.side == "src" ? "Side A" : "Side B"} connector "${g.id}" has '
            '${g.pins} pins wired but its part number (${g.partNumber}) has '
            '${g.partPins}. A Conn ID may be reused for two different '
            'connectors, or its first pins are unwired and the '
            'pin blocks are shifted — check the wiring diagram.');
      }
    }
    return _uploadNetlistPairs(
      [for (final p in rows) (p.hi, p.lo)],
      name: name,
      origin: 'file',
      rows: rows,
    );
  }

  // ---- connector configuration (Configuration tab) -------------------------

  /// Which connector pin each tester channel is wired to (the Configuration
  /// tab's `connector_config.xlsx`), or null. With one loaded, netlist pins are
  /// connector pins and the tables, reports and Connector View show connector
  /// pins; the instrument still only ever sees channels.
  PinMap? pinMap;

  /// The file the configuration came from (for display).
  String pinMapName = '';
  FixtureDef? _fixtureBeforePinMap;

  /// Loads [map] as the connector configuration - or clears it with null,
  /// putting back the layout that was active before. A netlist that is already
  /// loaded is resolved again onto the new layout.
  void applyPinMap(PinMap? map, {String name = ''}) {
    if (map == null || map.isEmpty) {
      if (pinMap == null) return;
      pinMap = null;
      pinMapName = '';
      final prev = _fixtureBeforePinMap;
      _fixtureBeforePinMap = null;
      if (prev != null) setActiveFixture(prev);
      nlFix = FixNetlist(
          loaded: false,
          name: kFix.name,
          conns: kFix.connectors.length,
          pins: kFixPins);
      log('info', 'cfg',
          'connector configuration cleared - pins are tester channels again');
    } else {
      _fixtureBeforePinMap ??= kFix;
      pinMap = map;
      pinMapName = name;
      setActiveFixture(_fixtureFromPinMap(map));
      nlFix = FixNetlist(
          loaded: true,
          name: name.isEmpty ? 'connector configuration' : name,
          conns: kFix.connectors.length,
          pins: kFixPins);
      log(
          'ok',
          'cfg',
          'connector configuration loaded${name.isEmpty ? '' : ' ($name)'} - '
              '${map.channels.length} channels on ${kFix.connectors.length} connectors');
      if (_mtxPairs.isNotEmpty) {
        log('warn', 'cfg',
            'a netlist is already loaded - load it again: with a connector '
            'configuration its pins are connector pins');
      }
    }
    if (_mtxPairs.isNotEmpty && nets.isNotEmpty) {
      rebuildNets(
          [for (final p in _mtxPairs) msg.NetEntry(hi: p.$1, lo: p.$2)]);
    }
    notifyListeners();
  }

  /// The fixture the configuration describes: each connector is a block of
  /// consecutive channels (`channel = base + pin`), Side A's on the left.
  FixtureDef _fixtureFromPinMap(PinMap map) {
    final used = <String>{};
    final out = <ConnectorDef>[];
    for (final c in map.connectors) {
      var key = c.name;
      while (!used.add(key)) {
        key = '$key#B'; // the same designator on both sides is two connectors
      }
      final shape = guessConnectorShape(
          c.partNumber.isNotEmpty ? c.partNumber : c.connectorName);
      out.add(ConnectorDef(
        id: key,
        name: c.name,
        label: c.connectorName.isNotEmpty
            ? c.connectorName
            : (c.partNumber.isNotEmpty ? c.partNumber : c.name),
        partNumber: c.partNumber,
        type: switch (shape) {
          'dsub' => ConnType.dsub,
          'circ' => ConnType.circ,
          'term' => ConnType.term,
          'mod' => ConnType.mod,
          _ => ConnType.rect,
        },
        pins: c.pins,
        side: c.side,
        base: c.base,
      ));
    }
    return FixtureDef(
        name: 'connector configuration', rev: '-', connectors: out);
  }

  /// Netlist rows written in connector pins (`Conn ID` + `Src Pin #`,
  /// `Conn ID B` + `Dst Pin #`) as rows of tester channels, through [pinMap]. A
  /// row with no Conn ID is taken to already be in channels. Null (and every
  /// problem logged) if any pin is not on a configured connector.
  List<ParsedNetPair>? _channelsFromConnectorPins(
      List<ParsedNetPair> rows, String fileName) {
    final map = pinMap!;
    final errors = <String>[];
    final out = <ParsedNetPair>[];
    final seen = <String, int>{};
    for (var i = 0; i < rows.length; i++) {
      final r = rows[i];
      final w = r.meta;
      final sc = (w?.srcConnId ?? '').trim();
      final dc = (w?.dstConnId ?? '').trim();
      final hi = sc.isEmpty
          ? (map.endA(r.hi) == null ? null : r.hi)
          : map.channelA(sc, r.hi);
      final lo = dc.isEmpty
          ? (map.endB(r.lo) == null ? null : r.lo)
          : map.channelB(dc, r.lo);
      final tag =
          'netlist row ${i + 2}${(r.name ?? '').isEmpty ? '' : ' (${r.name})'}';
      if (hi == null) {
        errors.add('$tag: ${sc.isEmpty ? 'pin' : '$sc pin'} ${r.hi} is not a '
            'Side-A pin in the connector configuration');
      }
      if (lo == null) {
        errors.add('$tag: ${dc.isEmpty ? 'pin' : '$dc pin'} ${r.lo} is not a '
            'Side-B pin in the connector configuration');
      }
      if (hi != null && lo != null) {
        final first = seen.putIfAbsent('$hi:$lo', () => i + 2);
        if (first != i + 2) {
          errors.add('$tag: the same wire as netlist row $first '
              '(${sc.isEmpty ? '' : '$sc '}pin ${r.hi} to '
              '${dc.isEmpty ? '' : '$dc '}pin ${r.lo})');
          continue;
        }
        out.add(ParsedNetPair(
            hi, lo, r.name, r.srcLabel, r.dstLabel, r.detail, r.meta));
      }
    }
    if (errors.isNotEmpty) {
      log(
          'fail',
          'nl',
          'could not use $fileName with the connector configuration '
              '($pinMapName) - ${errors.length} problem(s):');
      for (final e in errors.take(8)) {
        log('fail', 'nl', '  $e');
      }
      if (errors.length > 8) {
        log('fail', 'nl', '  ... and ${errors.length - 8} more');
      }
      return null;
    }
    return out;
  }

  /// The loaded continuity / resistance netlist's rows, in file order — what
  /// the client app's editor opens for "Edit".
  List<ParsedNetPair> get mtxRows => List.unmodifiable(_rowMeta.values);

  /// The loaded HV netlist's rows, in file order.
  List<ParsedNetPair> get hvRows => List.unmodifiable(_hvRows);

  /// Whether the HV netlist is sent to the instrument before an insulation run
  /// (and the continuity netlist put back afterwards).
  ///
  /// The instrument keeps ONE netlist, and `run_insulation_all()` reads it:
  /// each pair's HI pin is the HV card/relay that injects, its LO pin the
  /// return. Without this, a separate HV netlist only ever labelled the screen
  /// and the insulation test ran over whatever continuity netlist was loaded.
  /// Off by default so the engineering console's wire behaviour is unchanged;
  /// the client app switches it on.
  bool uploadHvNetlist = false;

  List<ParsedNetPair> _hvRows = const [];
  List<(int, int)> _hvPairs = const [];
  Map<int, ParsedNetPair> _hvByHi = const {};
  List<(int, int)> _mtxPairs = const [];

  /// The instrument's netlist is currently the HV one, so the continuity
  /// netlist has to be sent again before the next continuity / resistance run.
  bool _hvNetlistOnInstrument = false;

  /// Browse for an HV netlist file and load it, without starting the
  /// insulation prompts (the Configuration tab's Browse...).
  Future<void> loadHvNetlistFromFile() async {
    final picked = await pickNetlistFile();
    if (picked == null) return;
    await loadHvNetlistBytes(picked.$1, picked.$2);
  }

  /// Loads the HV netlist from workbook [bytes]. With [continueToVerify] it
  /// carries straight on into the 500 V confirmation (the HV prompts' flow);
  /// without, it only loads (the editor's "Apply").
  Future<bool> loadHvNetlistBytes(String name, Uint8List bytes,
      {bool continueToVerify = false}) async {
    final ParsedNetlist parsed;
    try {
      parsed = parseNetlistWorkbook(bytes, fileName: name);
    } on NetlistFileFormatException catch (exc) {
      log('fail', 'nl', 'could not read $name — $exc');
      return false;
    }
    _hvRows = parsed.pairs;
    _hvPairs = [for (final p in parsed.pairs) (p.hi, p.lo)];
    _hvByHi = {for (final p in parsed.pairs.reversed) p.hi: p};
    loadHv(name, parsed.cards ?? stack, parsed.pairs.length);
    mdNlOpen = false;
    if (continueToVerify) openVerify();
    return true;
  }

  /// Sends [pairs] as the instrument's netlist (`NETLIST BEGIN/ADD/END`)
  /// without touching the GUI's own harness model. False if refused.
  Future<bool> _putNetlist(List<(int, int)> pairs) async {
    final begin = await _cmd(proto.commands.netlistBegin(pairs.length));
    if (_reportRefusal('netlist upload', begin)) return false;
    for (final p in pairs) {
      final add = await _cmd(proto.commands.netlistAdd(p.$1, p.$2));
      if (_reportRefusal('netlist upload', add)) return false;
    }
    final end = await _cmd(proto.commands.netlistEnd());
    return !_reportRefusal('netlist upload', end);
  }

  /// Builds a real [FixtureDef] from a netlist file's guessed connector
  /// layout ([GuessedConnector], `netlist_file.dart`) — translates the
  /// file-parsing layer's plain-string shape guess into a real [ConnType]
  /// (that layer stays independent of `design/model.dart`, same as the rest
  /// of `htproto/`), and extends the last connector on each end to cover
  /// every pin the netlist itself references even if a connector's trailing
  /// pins were never wired (`required_format`'s own sample only wires 6 of
  /// DB9's real 9 pins) — every pin the uploaded netlist can reference must
  /// resolve to some connector, not just the ones a guess happened to
  /// observe.
  ///
  /// The harness has two ends. Side-A connectors (`Conn ID`, the HI pins)
  /// become the left column, Side-B connectors (`Conn ID B`, the LO pins)
  /// the right, and each end numbers its pins from 0 on its own — HI and LO
  /// are the instrument's two independent 1..256 address spaces
  /// (matrix_card.h). A designator used at both ends (a mated pair's
  /// `DB15-1`) is TWO connectors; the second one's internal key gets a `#B`
  /// suffix so `PinRef.c` stays unique while both still read `DB15-1`.
  FixtureDef _fixtureFromGuess(
      List<GuessedConnector> guess, List<ParsedNetPair> pairs) {
    final maxHi = pairs.fold<int>(0, (m, p) => math.max(m, p.hi));
    final maxLo = pairs.fold<int>(0, (m, p) => math.max(m, p.lo));
    final connectors = <ConnectorDef>[];
    final usedKeys = <String>{};
    final srcIdx = [
      for (var i = 0; i < guess.length; i++)
        if (guess[i].side == 'src') i
    ];
    final dstIdx = [
      for (var i = 0; i < guess.length; i++)
        if (guess[i].side != 'src') i
    ];

    void addEnd(List<int> idx, String side, int sideMax) {
      var base = 0;
      for (var k = 0; k < idx.length; k++) {
        final g = guess[idx[k]];
        final isLast = k == idx.length - 1;
        final pins = isLast ? math.max(g.pins, sideMax - base) : g.pins;
        var key = g.id;
        while (!usedKeys.add(key)) {
          key = '$key#B';
        }
        connectors.add(ConnectorDef(
          id: key,
          name: g.id,
          label: g.partNumber.isEmpty ? g.id : g.partNumber,
          partNumber: g.partNumber,
          type: switch (g.shapeGuess) {
            'dsub' => ConnType.dsub,
            'circ' => ConnType.circ,
            'term' => ConnType.term,
            'mod' => ConnType.mod,
            _ => ConnType.rect,
          },
          pins: pins,
          side: side,
          base: base,
        ));
        base += pins;
      }
    }

    addEnd(srcIdx, 'L', maxHi);
    addEnd(dstIdx, 'R', maxLo);
    return FixtureDef(
        name: 'guessed from netlist', rev: '—', connectors: connectors);
  }

  /// The fixture that was active right before a netlist-derived guess was
  /// applied ([browseMtxNetlist]) — restored by [cancelFixtureGuess]. Null
  /// once there is nothing to revert to (no guess pending).
  FixtureDef? fixtureBeforeGuess;
  bool mdFixtureOpen = false;

  /// The connector-layout confirmation panel's "Apply" — the operator may
  /// have edited shape/label (pin counts/ids/bases stay fixed, they come
  /// from the netlist itself, not from operator guesswork).
  void confirmFixtureGuess(List<ConnectorDef> edited) {
    setActiveFixture(
        FixtureDef(name: kFix.name, rev: kFix.rev, connectors: edited));
    mdFixtureOpen = false;
    fixtureBeforeGuess = null;
    notifyListeners();
  }

  /// The connector-layout confirmation panel's "Cancel" — reverts to
  /// whatever fixture was active before the guess.
  void cancelFixtureGuess() {
    final prev = fixtureBeforeGuess;
    if (prev != null) setActiveFixture(prev);
    mdFixtureOpen = false;
    fixtureBeforeGuess = null;
    notifyListeners();
  }

  void setFilter(String f) {
    filter = f;
    notifyListeners();
  }

  void toggleConn(String id) {
    selConn = selConn == id ? null : id;
    notifyListeners();
  }

  void setHover(Net? n) {
    if (!identical(n, hoverNet)) {
      hoverNet = n;
      notifyListeners();
    }
  }

  void select(Net? n) {
    selNet = n;
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // faults — `const ALL` and `renderFaults()`
  // -------------------------------------------------------------------------

  Net? _firstNet(bool Function(Net) test) {
    for (final n in nets) {
      if (test(n)) return n;
    }
    return null;
  }

  /// `faultsOn['f06'/'f08'/'f04']` are only set when `_onCont`/`_onRes`/
  /// `_onInsul` actually see a failure, so this panel is empty on a clean
  /// run; each card below picks the first real net that tripped that fault
  /// (`_onCont` sets `Net.open`, `_onRes` sets `Net.r`, `_onInsul` sets
  /// `Net.insFail`/`Net.ins`) and shows its real name/refs/measurement,
  /// rather than a fixed net index and an invented reading. `ContResult`
  /// carries no voltage over the wire (pass/fail only, see
  /// `htproto/messages.dart`), so F06's value is honestly `—` rather than a
  /// fabricated number.
  List<({String code, String title, String detail, String value, bool hot, String go, Net net})>
      get faultList {
    final out = <({
      String code,
      String title,
      String detail,
      String value,
      bool hot,
      String go,
      Net net
    })>[];
    if (faultsOn['f06']!) {
      final n = _firstNet((n) => n.open);
      if (n != null) {
        out.add((
          code: 'F06',
          title: 'Open circuit',
          detail: 'Continuity · ${n.name} · ${refOf(n.src)} → ${refOf(n.dsts[0])}',
          value: '—',
          hot: false,
          go: 'cont',
          net: n,
        ));
      }
    }
    if (faultsOn['f08']!) {
      final n = _firstNet((n) => n.r > n.rmax || n.r < n.rmin);
      if (n != null) {
        out.add((
          code: 'F08',
          title: 'Resistance high',
          detail:
              'Resistance · ${n.name} · limit ${n.rmax.toStringAsFixed(3)} Ω',
          value: '${n.r.toStringAsFixed(3)} Ω',
          hot: false,
          go: 'res',
          net: n,
        ));
      }
    }
    if (faultsOn['f04']!) {
      final n = _firstNet((n) => n.insFail);
      if (n != null) {
        out.add((
          code: 'F04',
          title: 'Insulation below limit',
          detail: 'HV · H${n.card + 1} HS-${pad(n.relay, 2)} · ${n.name} · 500 V',
          value: '${n.ins.toStringAsFixed(1)} MΩ',
          hot: true,
          go: 'hv',
          net: n,
        ));
      }
    }
    return out;
  }

  PillState get faultCountPill {
    final n = faultList.length;
    return n == 0
        ? const PillState(PillVariant.idle, '0 open')
        : PillState(PillVariant.bad, '$n open');
  }

  /// The `#faultList` click handler.
  void openFault(int index) {
    final list = faultList;
    if (index >= list.length) return;
    final f = list[index];
    final n = f.net;
    if (f.go == 'hv' && !onHv) return;
    go(f.go);
    if (f.go == 'cont') {
      selNet = n;
      selConn = null;
      filter = 'fault';
    }
    if (f.go == 'hv') setRelays(n, true);
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // reset — `function resetAll()`
  // -------------------------------------------------------------------------

  void resetAll({bool quiet = false}) {
    running = null;
    onHv = false;
    scanX = null;
    tested = false;
    selNet = null;
    hoverNet = null;
    R['cont'] = R['res'] = R['hv'] = null;
    faultsOn['f06'] = faultsOn['f08'] = faultsOn['f04'] = false;
    for (final net in nets) {
      net.clearResults();
    }
    hvLive = false;
    mdNlOpen = false;
    mdVerifyOpen = false;
    mdMtxOpen = false;
    mdPreOpen = false;
    preTestsSkipped = false;
    _autoScanRun = false;
    ackChecked = false;

    sb1S = 'active';
    sb1Pill = const PillState(PillVariant.idle, 'Ready');
    sb2S = 'lock';
    sb2Pill = const PillState(PillVariant.idle, 'Waiting');
    gateArmed = false;
    stFix = 'J-MTX · mode 1';

    dContS = 'idle';
    dResS = 'idle';
    dHvS = 'lock';
    dcBar = drBar = dhBar = 0;
    dcN = drN = dhN = '—';
    ctFound = ctMiss = ctExtra = '—';
    auNets = auNodes = auMulti = auCols = '—';

    statePill = const PillState(PillVariant.idle, 'Ready');
    hvPill = const PillState(PillVariant.idle, 'HV Safe');
    hvStatePill = const PillState(PillVariant.idle, 'Safe');
    gRail = 0;
    gTrack = 0;
    mLeak = '0.000';
    mSense = '0.000';
    mLeakBad = false;
    saveNlEnabled = false;
    _discovered.clear();
    crossSweepDone = false;
    crossNote =
        'Run cross continuity to build a netlist from the harness itself.';

    setRelays(null);
    verdictIdle();
    if (!quiet) notifyListeners();
  }

  /// `function verdictIdle()`
  void verdictIdle() {
    vTitle = 'READY';
    vSub =
        'Harness on J-MTX. Run continuity and resistance; HV unlocks only after both pass.';
    vStage = '—';
    vElapsed = '00.0 s';
  }

  // -------------------------------------------------------------------------
  // stage 1 completion — `function finishStage1()`
  // -------------------------------------------------------------------------

  String hoText =
      'Continuity and resistance passed on J-MTX. Unplug from J-MTX, then plug into J-HV.';

  void finishStage1() {
    final pass = R['cont'] == 'pass' && R['res'] == 'pass';
    final fail = R['cont'] == 'fail' || R['res'] == 'fail';
    if (fail) {
      sb1S = 'fail';
      sb1Pill = const PillState(PillVariant.bad, 'Fail');
      vTitle = 'FAIL';
      vSub =
          'Mode 1 failed on J-MTX. The harness stays where it is — HV is not attempted.';
      statePill = const PillState(PillVariant.bad, 'Fail');
    } else if (pass) {
      sb1S = 'pass';
      sb1Pill = const PillState(PillVariant.ok, 'Pass');
      gateArmed = true;
      sb2S = 'active';
      sb2Pill = const PillState(PillVariant.warn, 'Awaiting DUT');
      vTitle = 'MOVE DUT';
      vStage = 'handover';
      vSub =
          'Continuity and resistance passed on J-MTX. Move the harness to the HV fixture.';
      statePill = const PillState(PillVariant.warn, 'Handover');
      stFix = 'none · moving';
      hoText =
          'Continuity and resistance passed on J-MTX. Unplug from J-MTX, then plug into ${hvConnName()}.';
      log('ok', 'seq',
          'mode 1 PASS — awaiting DUT transfer to ${hvConnName()}');
    } else {
      sb1Pill = const PillState(PillVariant.acc, 'Partial');
      vTitle = 'PARTIAL';
      vStage = '—';
      vSub =
          '${R['cont'] == null ? "Continuity" : "Resistance"} has not run yet. Both must pass before HV unlocks.';
      statePill = const PillState(PillVariant.idle, 'Idle');
    }
    updateControls();
  }

  /// `$("#hoConfirm")` — the design's handler. The live layer's handler runs
  /// first, in the capture phase, and sends `FIXTURE hv`.
  Future<void> confirmHandover() async {
    // live.js: cmd("FIXTURE hv").then(res => reportRefusal("fixture hv", res))
    final res = await _cmd(proto.commands.fixture(proto.Fixture.hv));
    _reportRefusal('fixture hv', res);

    // index.html's own handler, on the bubble phase.
    onHv = true;
    sb2Pill = const PillState(PillVariant.warn, 'Armed');
    sb1Pill = const PillState(PillVariant.idle, 'Released');
    stFix = '${hvConnName()} · mode 2';
    dHvS = 'idle';
    vTitle = 'ARMED';
    vStage = 'HV ready';
    vSub =
        'Harness on ${hvConnName()}. Press Run Insulation — you will be asked to confirm before 500 V is applied.';
    statePill = const PillState(PillVariant.warn, 'Armed');
    log('info', 'fix',
        'DUT transferred to ${hvConnName()} — HV armed, interlock closed');
    updateControls();
  }

  // -------------------------------------------------------------------------
  // MODALS
  //
  // Starting HV always walks two prompts:
  //   1. select the HV netlist — only when one is not already loaded
  //   2. verify this is the harness that passed on J-MTX — always
  // -------------------------------------------------------------------------

  /// `function requestHv()`
  void requestHv() {
    if (!nlHv.loaded) {
      openNlPicker();
      return;
    }
    openVerify();
  }

  /// `function openNlPicker()`
  void openNlPicker() {
    log('warn', 'seq',
        'HV start blocked — no HV netlist loaded, prompting operator');
    mdNlOpen = true;
    notifyListeners();
  }

  /// The HV netlist modal's "Browse the file system…" — the only way to
  /// provide an HV netlist (the three-canned-example picker this used to
  /// have alongside it let an operator "load" fabricated metadata as if it
  /// were real — see "GUI Reality Check" — removed). There is no wire
  /// command for "load an HV netlist" (unlike MTX, nothing here is uploaded
  /// to the instrument — see [MtxNetlistModal] and `_uploadNetlistPairs`);
  /// this only ever sets GUI-side name/cards/nets metadata, sourced from the
  /// real file just read.
  Future<void> browseHvNetlist() async {
    final picked = await pickNetlistFile();
    if (picked == null) return; // operator cancelled
    final (name, bytes) = picked;
    await loadHvNetlistBytes(name, bytes, continueToVerify: true);
  }

  /// `function openVerify()`
  void openVerify() {
    ackChecked = false;
    mdVerifyOpen = true;
    log('info', 'seq',
        'HV pre-start verification shown — awaiting operator acknowledgement');
    notifyListeners();
  }

  /// The five rows of `#mdVChecks`. All five now read real state: row 1 from
  /// `R['cont']`, row 2 below from the real per-net resistance margins
  /// (`Net.rmax - Net.r`, same calculation `_RankedTable` in
  /// res_hv_views.dart uses), row 3 from the instrument's own `onHv`/
  /// `!FIXTURE` report, row 4 from `stackMatch()`, and row 5 honestly
  /// unverified (no protocol field reports interlock state at all).
  String get _worstResMarginDetail {
    if (nets.isEmpty) return '2 mA excitation';
    final worst =
        nets.reduce((a, b) => (a.rmax - a.r) < (b.rmax - b.r) ? a : b);
    final margin = worst.rmax - worst.r;
    return 'worst margin ${margin >= 0 ? "+" : ""}${margin.toStringAsFixed(3)} '
        'Ω · 2 mA excitation';
  }

  List<({String state, String title, String detail, String value})>
      get verifyChecks => [
            (
              state: R['cont'] == 'pass'
                  ? 'ok'
                  : preTestsSkipped
                      ? 'warn'
                      : 'bad',
              title: 'Continuity passed on J-MTX',
              detail:
                  '${nlMtx.name} · ${cmode == "net" ? "netlist mode" : "cross mode"}',
              value: R['cont'] == 'pass'
                  ? '$netc / $netc'
                  : preTestsSkipped
                      ? 'skipped'
                      : 'not passed',
            ),
            (
              state: R['res'] == 'pass'
                  ? 'ok'
                  : preTestsSkipped
                      ? 'warn'
                      : 'bad',
              title: 'Resistance passed on J-MTX',
              detail: _worstResMarginDetail,
              value: R['res'] == 'pass'
                  ? '0 out of limit'
                  : preTestsSkipped
                      ? 'skipped'
                      : 'not passed',
            ),
            (
              // Real: onHv reflects the instrument's own !FIXTURE report
              // (or the optimistic set right after `FIXTURE hv` is sent -
              // see requestHv()), not just an operator claim.
              state: onHv ? 'ok' : 'warn',
              title: 'Harness moved to ${hvConnName()}',
              detail: onHv
                  ? 'instrument reports fixture = hv'
                  : 'instrument has not confirmed the harness moved',
              value: onHv ? 'confirmed' : 'not confirmed',
            ),
            (
              state: stackMatch() ? 'ok' : 'warn',
              title: 'HV netlist matches the stack',
              detail:
                  '${nlHv.name} · ${nlHv.cards}-card map · $stack fitted',
              value: stackMatch()
                  ? 'match'
                  : '${(nlHv.cards - stack) * 64} nets unreachable',
            ),
            (
              // No protocol field reports interlock state at all - honestly
              // unverified rather than an unconditional "safe".
              state: 'warn',
              title: 'Interlock closed',
              detail: 'not reported by the instrument - unverified',
              value: 'unverified',
            ),
          ];

  void setAck(bool v) {
    ackChecked = v;
    notifyListeners();
  }

  /// `$("#mdVGo")`
  void confirmEnergize() {
    mdVerifyOpen = false;
    log('ok', 'seq',
        'operator acknowledged HV pre-start checks — energizing');
    runHv();
  }

  void cancelModals() {
    mdPreOpen = false;
    mdNlOpen = false;
    mdVerifyOpen = false;
    log('info', 'seq', 'HV start cancelled by operator');
    notifyListeners();
  }

  void closeMtxNlExplainer() {
    mdMtxOpen = false;
    notifyListeners();
  }

  // -------------------------------------------------------------------------
  // LIVE LAYER — transport
  // -------------------------------------------------------------------------

  /// `function post({action:"send", cmd})` -> `{ok, reply}` / `{ok:false, error}`
  Future<({bool ok, msg.Message? reply, String? error})> _cmd(
      Uint8List wire) async {
    try {
      final reply = await cm.execute(wire);
      return (ok: true, reply: reply, error: null);
    } on proto.ProtocolError catch (exc) {
      return (ok: false, reply: null, error: 'protocol error: $exc');
    } on Object catch (exc) {
      // Timeouts and link loss land here; the page shows them and stops.
      return (ok: false, reply: null, error: '${exc.runtimeType}: $exc');
    }
  }

  /// `function reportRefusal(what, res)`
  bool _reportRefusal(
      String what, ({bool ok, msg.Message? reply, String? error}) res) {
    if (!res.ok) {
      log('fail', 'link', '$what - ${res.error}');
      return true;
    }
    final reply = res.reply;
    if (reply is msg.ErrReply) {
      // Never retry automatically: a refusal is the instrument's decision.
      log('fail', 'seq', '$what refused - ${reply.code} ${reply.text}');
      return true;
    }
    return false;
  }

  /// `function paintLink()`
  void paintLink() {
    if (!link) {
      hvPill = const PillState(PillVariant.warn, 'Link lost');
      hvStatePill = hvPill;
      statePill = const PillState(PillVariant.warn, 'State unknown');
      stFix = 'link lost';
      hvLive = false;
      notifyListeners();
      return;
    }
    final live = hvMv >= kHvLiveMv;
    hvLive = live;
    if (live) {
      hvPill = PillState(
          PillVariant.bad, 'HV LIVE ${(hvMv / 1000).toStringAsFixed(0)} V');
    } else if (armed) {
      hvPill = const PillState(PillVariant.warn, 'HV armed');
    } else if (handling == 'safe') {
      hvPill = const PillState(PillVariant.ok, 'HV Safe');
    } else {
      hvPill = const PillState(PillVariant.idle, 'HV state unknown');
    }
    hvStatePill = hvPill;

    final lbl = runKind ?? (instState?.wire ?? 'idle');
    statePill = PillState(
      // A latched fault must never read as a neutral "Idle" grey — it is the
      // one state that blocks every run until the operator clears it.
      inFault
          ? PillVariant.bad
          : runKind != null
              ? PillVariant.acc
              : PillVariant.idle,
      lbl[0].toUpperCase() + lbl.substring(1),
    );
    stFix = instFixture == proto.Fixture.hv
        ? 'J-HV · mode 2'
        : instFixture == proto.Fixture.mtx
            ? 'J-MTX · mode 1'
            : 'no fixture declared';
    hzRail = '${(hvMv / 1000).toStringAsFixed(0)} V';
    final railVolts = hvMv / 1000.0;
    gRail = (hvMv / 1000).round();
    // HV_Sense ADC (U301) reads the rail through the R3002/R3004 divider -
    // same 0.00049 ratio the meter's own "range" label already documents
    // (res_hv_views.dart _HvRailPanel), just not applied to a live value
    // until now.
    mSense = (railVolts * 0.00049).toStringAsFixed(3);
    // Leakage ADC (U302) sits across R3004 in that same divider, in series
    // with whatever insulation resistance the harness presents - real once a
    // real net has actually been tested (relayNet is set from a live
    // !INSUL result by _onInsul); 0 V with nothing under test, same as the
    // idle state before this fix.
    final leakVolts = _leakVoltsFor(relayNet?.ins);
    mLeak = leakVolts.toStringAsFixed(3);
    mLeakBad = leakVolts >= 0.045;
    hzLeak = '$mLeak V';
    notifyListeners();
  }

  /// Leakage ADC (U302) estimate for a net with the given insulation
  /// resistance, at the current live rail voltage - see the note on `mLeak`
  /// in `paintLink()`. Shared with the per-net report rows in `_onInsul` so
  /// the report and the live meter never disagree on the formula.
  double _leakVoltsFor(double? insMohm) {
    final railVolts = hvMv / 1000.0;
    if (railVolts <= 0 || insMohm == null || insMohm <= 0) return 0.0;
    const r3002Ohm = 1.0e6, r3004Ohm = 1.0e3;
    return railVolts * r3004Ohm / (r3002Ohm + insMohm * 1.0e6 + r3004Ohm);
  }

  // -------------------------------------------------------------------------
  // LIVE LAYER — the three runs, driven by the instrument
  // -------------------------------------------------------------------------

  /// Wall-clock start of the run in progress — `_onDone` turns this into
  /// `ReportMeta.testDuration`, the PDF report's "Test Duration" row.
  DateTime? _runStart;

  /// `function beginRun(kind, domSel, label, sub)`
  void _beginRun(String kind, String domSel, String label, String sub) {
    _runStart = DateTime.now();
    running = kind;
    runKind = kind;
    doneCount = 0;
    totalCount = 0;
    R[kind == 'insul' ? 'hv' : kind] = null;
    // The result buffers were already cleared by [_prepareRun], before the
    // command went out: clearing here would wipe results that arrived in the
    // same read as the instrument's `<OK`.
    _abortedRun = false;
    _setDom(domSel, 'run');
    vTitle = 'RUNNING';
    vStage = label;
    vSub = sub;
    sb1S = 'active';
    updateControls();
    paintLink();
  }

  void _setDom(String id, String s) {
    switch (id) {
      case 'dCont':
        dContS = s;
        break;
      case 'dRes':
        dResS = s;
        break;
      case 'dHv':
        dHvS = s;
        break;
    }
  }

  /// `function startRun(kind, wire, domSel, label, sub)`
  /// Readies the result buffers for a run of [kind] — BEFORE the start command
  /// is sent. The instrument streams results straight after its `<OK`, and over
  /// a USB-UART the `<OK` and the first `!CONT` lines can arrive in one read,
  /// so they are handled before the `await` on the command returns. If the
  /// buffers were cleared only then ([_beginRun]), those first rows — often the
  /// failing ones — would be recorded and then wiped.
  ///
  /// Returns an undo that puts the previous results back, for a refused start.
  void Function() _prepareRun(String kind) {
    runKind = kind;
    switch (kind) {
      case 'cont':
        final rows = List.of(_contRows);
        final saved = [
          for (final n in nets)
            (n, Set.of(n.openPairs), Set.of(n.reportedPairs), n.open),
        ];
        _contRows.clear();
        for (final n in nets) {
          n.clearResults();
        }
        return () {
          _contRows
            ..clear()
            ..addAll(rows);
          for (final (n, open, reported, flag) in saved) {
            n.openPairs
              ..clear()
              ..addAll(open);
            n.reportedPairs
              ..clear()
              ..addAll(reported);
            n.open = flag;
          }
        };
      case 'res':
        final rows = List.of(_resRows);
        _resRows.clear();
        return () => _resRows
          ..clear()
          ..addAll(rows);
      case 'insul':
        final rows = List.of(_insulRows);
        _insulRows.clear();
        return () => _insulRows
          ..clear()
          ..addAll(rows);
    }
    return () {};
  }

  Future<void> _startRun(String kind, Uint8List wire, String domSel,
      String label, String sub,
      {Uint8List? fallbackWire}) async {
    // An insulation run left the HV netlist on the instrument; netlist-mode
    // continuity and resistance must not run over it.
    if (_hvNetlistOnInstrument &&
        ((kind == 'cont' && (cmode == 'net' || _crossLimited)) ||
            kind == 'res')) {
      if (!await _putNetlist(_mtxPairs)) {
        updateControls();
        return;
      }
      _hvNetlistOnInstrument = false;
      log('info', 'nl',
          'continuity netlist sent back to the instrument — ${_mtxPairs.length} nets');
    }
    final undo = _prepareRun(kind);
    // Never mark a run started until the instrument has accepted it.
    var res = await _cmd(wire);
    final first = res.reply;
    if (fallbackWire != null && first is msg.ErrReply && first.code == 'ESYNTAX') {
      // A firmware older than CL-114 has no `CONT RUN cross`: do the full scan
      // instead; the results are cut down to the netlist's pins on the PC.
      log('info', kind,
          'this firmware has no cross-continuity scan - running the full scan and keeping the netlist pins');
      res = await _cmd(fallbackWire);
    }
    if (_reportRefusal(label, res)) {
      undo();
      runKind = null;
      running = null;
      updateControls();
      return;
    }
    _beginRun(kind, domSel, label, sub);
    log('info', kind, '$label started');
  }

  /// `function runCont()`
  Future<void> runCont() async {
    final cross = cmode == 'cross';
    if (cross) {
      // A fresh scan replaces whatever the last one found; the operator must
      // re-save before a new discovery counts as "the" netlist.
      _discovered.clear();
      crossSweepDone = false;
      saveNlEnabled = false;
      auNets = auNodes = auMulti = auCols = '0';
    }
    final limited = cross && _crossLimited;
    await _startRun(
      'cont',
      proto.commands.contRun(limited
          ? proto.ContMode.cross
          : (cross ? proto.ContMode.discover : proto.ContMode.verify)),
      'dCont',
      'Continuity · J-MTX',
      limited
          ? 'J-MTX — every netlist source pin against every netlist destination pin.'
          : cross
              ? 'J-MTX — energising one HS at a time and reading all 256 LS.'
              : 'J-MTX — testing the pairs the netlist expects.',
      fallbackWire:
          limited ? proto.commands.contRun(proto.ContMode.discover) : null,
    );
  }

  /// `function runRes()`
  Future<void> runRes() async {
    await _startRun(
      'res',
      proto.commands.resRun(),
      'dRes',
      'Resistance · J-MTX',
      'J-MTX — measuring every pair the netlist declares.',
    );
  }

  /// `function runHv()` — arming is a separate, explicit step and the
  /// instrument enforces it too.
  Future<void> runHv() async {
    if (uploadHvNetlist && nlHv.loaded && _hvPairs.isNotEmpty) {
      // Same limit the firmware enforces (fault F05): every HS pin must be on
      // a fitted HV card. Refuse here, before anything is sent or armed.
      final maxHs = _hvPairs.fold<int>(0, (m, p) => math.max(m, p.$1));
      if (maxHs > stack * 64) {
        log('fail', 'nl',
            'HV netlist uses HS pin $maxHs but only $stack HV card(s) '
            '(${stack * 64} pins) are fitted — not armed');
        updateControls();
        return;
      }
      if (!await _putNetlist(_hvPairs)) {
        updateControls();
        return;
      }
      _hvNetlistOnInstrument = true;
      log('info', 'nl',
          'HV netlist sent to the instrument — ${_hvPairs.length} nets');
    }
    final res = await _cmd(proto.commands.insulArm());
    if (_reportRefusal('arm', res)) return;
    armed = true;
    paintLink();
    await _startRun(
      'insul',
      proto.commands.insulRun(),
      'dHv',
      'Insulation · J-HV',
      'J-HV — 500 V across each net in turn.',
    );
  }

  // -------------------------------------------------------------------------
  // LIVE LAYER — results
  // -------------------------------------------------------------------------

  int _countPass = 0;
  int _countFail = 0;

  /// Per-row detail for the report the current (or just-finished) run would
  /// produce — see `report.dart`. Cleared at the start of each run
  /// (`_beginRun`), snapshotted into `lastXReport` at `_onDone`. Not
  /// persisted: a report is a live-generated artifact of the run that just
  /// finished, not part of run history.
  final List<ContReportRow> _contRows = [];
  final List<ResReportRow> _resRows = [];
  final List<InsulReportRow> _insulRows = [];

  /// Read-only views onto the accumulating row buffers, for the on-screen
  /// connection-results tables (GUI-11) — unlike `lastXReport`, these fill
  /// in live while a run is still executing, not only once `!DONE` snapshots
  /// them.
  List<ContReportRow> get contRowsLive => List.unmodifiable(_contRows);
  List<ResReportRow> get resRowsLive => List.unmodifiable(_resRows);
  List<InsulReportRow> get insulRowsLive => List.unmodifiable(_insulRows);

  ContReport? lastContReport;
  ResReport? lastResReport;
  InsulReport? lastInsulReport;

  /// Pairs found by the current (or last completed) cross-continuity scan —
  /// only ever the passing ones. The real firmware's discover loop already
  /// only emits `!CONT ... pass` (it does not walk 65,536 points to report
  /// what ISN'T there), but the simulator's is more literal and also emits
  /// `open`/`short` for its scripted-fault scenarios, so the filter is
  /// enforced here rather than assumed from the source.
  final List<(int hi, int lo)> _discovered = [];

  void _updateDiscoveryTallies() {
    auNets = '${_discovered.length}';
    final nodes = <int>{};
    final byHi = <int, int>{};
    for (final p in _discovered) {
      nodes.add(p.$1);
      nodes.add(p.$2);
      byHi[p.$1] = (byHi[p.$1] ?? 0) + 1;
    }
    auNodes = '${nodes.length}';
    auMulti = '${byHi.values.where((c) => c > 1).length}';
  }

  /// `function netByPins(hi, lo)` — the net a (hi, lo) pair belongs to. A net
  /// built from netlist rows owns every one of its pairs; the demo harness
  /// has a single pair per net (`pinHi`/`pinLo`).
  Net? _netByPins(int hi, int lo) {
    for (final n in nets) {
      if (n.pairs.isEmpty) {
        if (n.pinHi == hi && n.pinLo == lo) return n;
      } else if (n.pairs.any((p) => p.hi == hi && p.lo == lo)) {
        return n;
      }
    }
    return null;
  }

  /// `!INSUL <net> ...` carries only the pin under test (see Proto_EvtInsul,
  /// tasks.c) - no return pin, unlike `!CONT`/`!RES`.
  Net? _netByHiPin(int hi) {
    for (final n in nets) {
      if (n.pairs.isEmpty) {
        if (n.pinHi == hi) return n;
      } else if (n.pairs.any((p) => p.hi == hi)) {
        return n;
      }
    }
    return null;
  }

  /// Connector ids, pin labels and part numbers for the ends of one (hi, lo)
  /// pair, for the report rows — from the pair itself when the net is made
  /// of netlist rows, else from the net's first source/destination.
  ({
    String srcId,
    String? srcLabel,
    String srcPart,
    String dstId,
    String? dstLabel,
    String dstPart,
    WireMeta? wire,
  }) _ends(Net? n, int hi, int lo) {
    final wire = _withDefaults(_rowMeta['$hi:$lo']?.meta);
    if (n == null) {
      return (
        srcId: '—',
        srcLabel: null,
        srcPart: '',
        dstId: '—',
        dstLabel: null,
        dstPart: '',
        wire: wire,
      );
    }
    NetPair? pr;
    for (final p in n.pairs) {
      if (p.hi == hi && p.lo == lo) pr = p;
    }
    final src = pr?.src ?? n.src;
    final dst = pr?.dst ?? n.dsts[0];
    return (
      srcId: connName(src.c),
      srcLabel: pr?.srcLabel ?? 'Pin ${src.p}',
      srcPart: kConn[src.c]?.partNumber ?? '',
      dstId: connName(dst.c),
      dstLabel: pr?.dstLabel ?? 'Pin ${dst.p}',
      dstPart: kConn[dst.c]?.partNumber ?? '',
      wire: wire,
    );
  }

  void _onSweepCont(msg.ContResult m) {
    if (m.status == proto.ContStatus.pass) sweepFound.add(m.lo);
    notifyListeners();
  }

  void _onSweepDone(msg.Done m) {
    sweeping = false;
    log('info', 'diag',
        'sweep HS ${pad(sweepHi ?? 0, 3)} done — ${sweepFound.length} found');
    notifyListeners();
  }

  void _onBusLine(msg.BusLineEvent m) {
    busScanResults.add((m.name, m.ok));
    notifyListeners();
  }

  void _onBusDone(msg.Done m) {
    busScanning = false;
    busScanAt = DateTime.now();
    log('info', 'diag',
        'bus scan done — ${m.passed} ok, ${m.failed} fault');
    notifyListeners();
  }

  void _onCont(msg.ContResult m) {
    if (sweeping) {
      _onSweepCont(m);
      return;
    }
    final n = _netByPins(m.hi, m.lo);
    final pass = m.status == proto.ContStatus.pass;
    if (n != null) {
      if (n.pairs.isEmpty) {
        n.open = !pass;
      } else {
        // One net, several pairs (a Y branch...): the net is open if ANY of
        // its pairs is, and each branch keeps its own state.
        final key = '${m.hi}:${m.lo}';
        n.reportedPairs.add(key);
        pass ? n.openPairs.remove(key) : n.openPairs.add(key);
        n.open = n.openPairs.isNotEmpty;
      }
    }
    if (pass) {
      _countPass++;
    } else {
      _countFail++;
    }
    dcN = '$_countPass';
    ctFound = '$_countPass';
    ctMiss = '$_countFail';
    if (_countFail > 0) faultsOn['f06'] = true;
    if (runKind == 'cont' && cmode == 'cross' && pass) {
      _discovered.add((m.hi, m.lo));
      _updateDiscoveryTallies();
    }
    if (runKind == 'cont' && cmode == 'net') {
      final e = _ends(n, m.hi, m.lo);
      _contRows.add(ContReportRow(
        testNum: _contRows.length + 1,
        srcPin: m.hi,
        dstPin: m.lo,
        status: pass ? 'CONNECTED' : 'NOT CONNECTED',
        wire: e.wire,
        srcConnId: e.srcId,
        srcPinLabel: n == null ? null : e.srcLabel,
        srcPartNumber: e.srcPart,
        dstConnId: e.dstId,
        dstPinLabel: n == null ? null : e.dstLabel,
        dstPartNumber: e.dstPart,
      ));
    }
    notifyListeners();
  }

  void _onRes(msg.ResResult m) {
    final n = _netByPins(m.hi, m.lo);
    if (n != null) n.r = m.milliohms / 1000.0;
    if (m.status == proto.ResStatus.pass) {
      _countPass++;
    } else {
      _countFail++;
    }
    drN = '$_countFail';
    if (_countFail > 0) faultsOn['f08'] = true;
    final e = _ends(n, m.hi, m.lo);
    _resRows.add(ResReportRow(
      testNum: _resRows.length + 1,
      srcPin: m.hi,
      dstPin: m.lo,
      resistanceMohm: m.milliohms.toDouble(),
      status: m.status.wire.toUpperCase(),
      wire: e.wire,
      srcConnId: e.srcId,
      srcPinLabel: n == null ? null : e.srcLabel,
      srcPartNumber: e.srcPart,
      dstConnId: e.dstId,
      dstPinLabel: n == null ? null : e.dstLabel,
      dstPartNumber: e.dstPart,
    ));
    notifyListeners();
  }

  void _onInsul(msg.InsulResult m) {
    final pass = m.status == proto.InsulStatus.pass;
    if (pass) {
      _countPass++;
    } else {
      _countFail++;
    }
    dhN = '$_countFail';
    if (_countFail > 0) faultsOn['f04'] = true;
    // Wire mΩ (see Proto_EvtInsul, tasks.c: MΩ estimate x1e9) back to MΩ for
    // display, and light up the relay grid on whichever net was actually
    // under test - this only resolves once a real netlist is loaded
    // (pinHi is null on the demo harness, see buildNets()).
    // When the HV netlist is the one on the instrument, `m.net` is an HS pin of
    // THAT netlist: name it from there, not from the continuity nets.
    final hv = _hvNetlistOnInstrument ? _hvByHi[m.net] : null;
    final n = hv != null ? null : _netByHiPin(m.net);
    if (n != null) {
      n.ins = m.leakMohm / 1.0e9;
      n.insFail = !pass;
      setRelays(n, !pass);
    }
    final insMohm = m.leakMohm / 1.0e9;
    _insulRows.add(InsulReportRow(
      testNum: _insulRows.length + 1,
      net: hv != null ? (hv.name ?? 'HS ${m.net}') : (n?.name ?? '—'),
      hvCard: hv != null
          ? 'H${(m.net - 1) ~/ 64 + 1}'
          : (n != null ? 'H${n.card + 1}' : '—'),
      hsPin: hv != null
          ? 'HS-${pad((m.net - 1) % 64 + 1, 2)}'
          : (n != null ? 'HS-${pad(n.relay, 2)}' : '—'),
      leakV: _leakVoltsFor(insMohm),
      insulationMohm: insMohm,
      status: pass ? 'PASS' : 'FAIL',
    ));
    notifyListeners();
  }

  void _onProgress(msg.Progress m) {
    doneCount = m.done;
    totalCount = m.total;
    final pct = m.total != 0 ? m.done / m.total : 0.0;
    switch (runKind) {
      case 'cont':
        dcBar = pct;
        break;
      case 'res':
        drBar = pct;
        break;
      default:
        dhBar = pct;
    }
    // Discovery reports progress in HS columns swept (0..256), not pairs.
    if (runKind == 'cont' && cmode == 'cross') {
      auCols = '${m.done}';
    }
    vElapsed = '${m.done} / ${m.total}';
    notifyListeners();
  }

  void _onDone(msg.Done m) {
    if (m.kind == proto.TestKind.sweep) {
      _onSweepDone(m);
      return;
    }
    if (m.kind == proto.TestKind.bus) {
      _onBusDone(m);
      return;
    }
    final kind = m.kind.wire; // cont | res | insul
    final key = kind == 'insul' ? 'hv' : kind;
    if (_abortedRun) {
      _abortedRun = false;
      running = null;
      runKind = null;
      _countPass = _countFail = 0;
      log('warn', kind, '$kind run aborted: partial result discarded');
      updateControls();
      paintLink();
      return;
    }
    if (inFault) {
      // FW-10: a latched fault refuses the run outright — !STATE fault, then
      // !DONE <kind> 0 0. Zero failed must never read as a pass; R[key] stays
      // whatever _beginRun left it (null — not run), not "pass".
      running = null;
      runKind = null;
      _countPass = _countFail = 0;
      log('fail', kind,
          '$kind refused — fault latched; clear the fault and retry');
      updateControls();
      paintLink();
      return;
    }
    // Mark a finished Cross Continuity sweep BEFORE anything below notifies:
    // the first notification (running -> null) makes the client app write its
    // automatic report, and `rowsFor` lists the full source x destination matrix
    // only once this is set. Set later, the automatic report held only the
    // connections found (13 rows) while the on-screen result and a manual export
    // held the whole matrix (169 rows).
    if (kind == 'cont' && cmode == 'cross') crossSweepDone = true;
    final pass = m.failed == 0;
    final start = _runStart;
    final reportMeta = ReportMeta(
      dutId: dutId,
      operatorName: operatorName,
      netlistName: kind == 'insul' && _hvNetlistOnInstrument && nlHv.loaded
          ? nlHv.name
          : (nlMtx.loaded ? nlMtx.name : null),
      pass: pass,
      when: DateTime.now(),
      testDuration: start == null ? null : DateTime.now().difference(start),
      profile: profileName,
    );
    switch (kind) {
      case 'cont':
        lastContReport =
            _contRows.isEmpty ? null : ContReport(reportMeta, List.of(_contRows));
      case 'res':
        lastResReport = _resRows.isEmpty
            ? null
            : ResReport(
                reportMeta,
                cal != null ? (cal!.currentUa / 1000.0).toStringAsFixed(3) : '—',
                limits != null ? '${limits!.rMaxMohm}' : '—',
                List.of(_resRows),
              );
      case 'insul':
        lastInsulReport = _insulRows.isEmpty
            ? null
            : InsulReport(
                reportMeta,
                '500',
                limits != null
                    ? (limits!.insMinMohm / 1.0e9).toStringAsFixed(1)
                    : '—',
                List.of(_insulRows),
              );
    }
    // GUI-05: one history row per completed run, whatever the netlist
    // context was at the moment it finished. There is no "build"/serial
    // number concept in the protocol to group cont+res+insul together, so
    // this is per-test, not per-harness.
    history.append(RunHistoryEntry(
      timestamp: DateTime.now(),
      kind: kind,
      mtxNetlist: nlMtx.loaded ? nlMtx.name : null,
      hvNetlist: nlHv.loaded ? nlHv.name : null,
      passed: m.passed,
      failed: m.failed,
    ));
    unawaited(_autoSaveReport(kind));
    R[key] = pass ? 'pass' : 'fail';
    _setDom(
      kind == 'cont'
          ? 'dCont'
          : kind == 'res'
              ? 'dRes'
              : 'dHv',
      pass ? 'pass' : 'fail',
    );
    running = null;
    runKind = null;
    log(
      pass ? 'ok' : 'fail',
      kind,
      '$kind ${pass ? "PASS" : "FAIL"} — ${m.passed} passed, ${m.failed} failed',
    );
    _countPass = _countFail = 0;
    if (kind == 'cont' && cmode == 'cross') {
      saveNlEnabled = _discovered.isNotEmpty;
      crossNote = _discovered.isEmpty
          ? 'No nets found. Check the harness is seated on J-MTX and run again.'
          : '${_discovered.length} nets found across $auNodes pins. '
              'Save to load them as the working MTX netlist.';
    }
    updateControls();
    paintLink();
    if (key == 'cont' && _autoScanRun) {
      // An auto scan is a survey, not Mode 1: undo the pass/fail that the
      // shared completion path just recorded so it cannot unlock insulation
      // or raise the handover prompt.
      _autoScanRun = false;
      R['cont'] = null;
      dContS = 'idle';
      dcN = '—';
      dcBar = 0;
      ctFound = ctMiss = ctExtra = '—';
      faultsOn['f06'] = false;
      statePill = const PillState(PillVariant.idle, 'Ready');
      verdictIdle();
      if (view != 'auto') _restoreNetMode();
      updateControls();
    } else if (key == 'cont' || key == 'res') {
      finishStage1();
    } else if (key == 'hv') {
      finishInsulation();
    }
  }

  /// End of the insulation run: the verdict panel must stop saying RUNNING and
  /// say what happened. The operator is still told to wait for the instrument's
  /// own safe report before touching the harness.
  void finishInsulation() {
    final pass = R['hv'] == 'pass';
    sb2S = pass ? 'pass' : 'fail';
    sb2Pill = PillState(pass ? PillVariant.ok : PillVariant.bad,
        pass ? 'Pass' : 'Fail');
    vTitle = pass ? 'PASS' : 'FAIL';
    vStage = 'insulation done';
    vSub = pass
        ? 'Insulation passed on ${hvConnName()}. Wait for HV Safe before handling the harness.'
        : 'Insulation failed on ${hvConnName()}. Wait for HV Safe before handling the harness, then see the Faults panel.';
    statePill = PillState(
        pass ? PillVariant.ok : PillVariant.bad, pass ? 'Pass' : 'Fail');
    updateControls();
  }

  // -------------------------------------------------------------------------
  // LIVE LAYER — event dispatch
  // -------------------------------------------------------------------------

  /// `function onEvent(m)`
  void onEvent(msg.Message m) {
    switch (m) {
      case msg.ContResult():
        _onCont(m);
      case msg.ResResult():
        _onRes(m);
      case msg.InsulResult():
        _onInsul(m);
      case msg.Progress():
        _onProgress(m);
      case msg.Done():
        _onDone(m);
      case msg.HvEvent():
        hvMv = m.millivolts;
        if (m.millivolts > 0) handling = 'live';
        gTrack = math.min(1.0, m.millivolts / 500000);
        paintLink();
      case msg.SafeEvent():
        // The one and only source of "safe to handle".
        handling = 'safe';
        armed = false;
        hvMv = 0;
        log('ok', 'safe', 'instrument reports SAFE');
        paintLink();
      case msg.FixtureEvent():
        if (m.fixture != instFixture) armed = false; // any change disarms
        instFixture = m.fixture;
        onHv = m.fixture == proto.Fixture.hv;
        log('info', 'fix', 'fixture is now ${m.fixture.wire}');
        updateControls();
        paintLink();
      case msg.StateEvent():
        instState = m.state;
        if (m.state == proto.State.hvArmed) {
          armed = true;
          handling = 'live';
        } else if (m.state == proto.State.running) {
          handling = 'live';
        } else if (m.state == proto.State.idle) {
          armed = false;
        } else if (m.state == proto.State.fault) {
          armed = false;
          handling = 'unknown';
        }
        paintLink();
      case msg.TempEvent():
        boardTempDeciC = m.deciCelsius;
        boardTempAt = DateTime.now();
        notifyListeners();
      case msg.ManualEvent():
        manualAdcMv = m.adcMv;
        manualAdcCode = m.adcCode;
        notifyListeners();
      case msg.BusLineEvent():
        _onBusLine(m);
      case msg.CalResultEvent():
        calRunning = false;
        lastCalResult = m;
        log('info', 'diag',
            'cal run: ${m.rMohm} mOhm, ratiometric=${m.ratiometric}, '
            '${m.pass ? "pass" : "fail"}');
        notifyListeners();
      case msg.Fault():
        lastFaultCode = m.code;
        lastFaultText = m.text;
        lastFaultAt = DateTime.now();
        log('fail', 'seq', '${m.code} ${m.text}');
        notifyListeners();
      case msg.LogLine():
        log('info', 'fw', m.text);
      default:
        break;
    }
  }

  /// `function linkDown(detail)`
  void linkDown(String detail) {
    link = false;
    armed = false;
    handling = 'unknown';
    runKind = null;
    running = null;
    linkDetail = detail;
    log('fail', 'link', 'link lost — $detail (state unknown)');
    updateControls();
    paintLink();
  }

  void onLinkState(LinkState state, String detail) {
    if (state == LinkState.connected) {
      link = true;
      linkDetail = detail;
      paintLink();
    } else {
      linkDown(detail);
    }
  }

  /// surfaced, never dropped
  void onProtocolError(String raw, Object error) {
    log('warn', 'proto', '$error');
  }

  // -------------------------------------------------------------------------
  // LIVE LAYER — connect + netlist wiring
  // -------------------------------------------------------------------------

  /// The refresh button: re-enumerate the serial ports. The pending choice
  /// survives if its port is still there, otherwise the first port is
  /// preselected.
  ///
  /// Says what it found. Re-enumerating and landing on the same list is the
  /// common case — with no log line the button looked broken precisely when it
  /// was working, and an operator whose board is not enumerating needs to be
  /// told that, not left guessing whether the click registered.
  void refreshPorts({bool quiet = false}) {
    final before = selPort;
    ports = listPorts();
    if (ports.isEmpty) {
      selPort = null;
    } else if (selPort == null || !ports.any((p) => p.name == selPort)) {
      selPort = ports.first.name;
    }
    if (!quiet) {
      if (ports.isEmpty) {
        log('warn', 'link',
            'port scan found no serial ports — is the board plugged in?');
      } else {
        log('info', 'link',
            'port scan: ${ports.map((p) => p.name).join(", ")}');
        if (before != null && selPort != before) {
          log('warn', 'link', '$before is gone — selection moved to $selPort');
        }
      }
    }
    notifyListeners();
  }

  /// The dropdown: choose a port without opening it. Connecting is the Connect
  /// button's job — picking used to dial immediately, which left no way to
  /// retry a failed connect without reopening the menu and re-picking the port
  /// that was already selected.
  void choosePort(String name) {
    if (selPort == name) return;
    selPort = name;
    notifyListeners();
  }

  /// The selector's Connect: aim at the chosen port and open the link.
  void connectTo(String name) {
    selPort = name;
    host = name;
    unawaited(connect());
  }

  /// The selector's Disconnect. `ConnectionManager.disconnect` reports the
  /// drop through `onLinkState` only when it had a link to drop, so if the
  /// GUI still thinks it is linked, take the same `linkDown` path here.
  Future<void> disconnect() async {
    await cm.disconnect();
    if (link) linkDown('disconnected');
  }

  /// `function connect()`
  Future<void> connect() async {
    if (connecting) return;
    connecting = true;
    updateControls();
    try {
      await _connect();
    } finally {
      connecting = false;
      updateControls();
    }
  }

  Future<void> _connect() async {
    msg.StatusReply st;
    try {
      st = await cm.connect(host: host, port: port);
    } on Object catch (exc) {
      log('fail', 'link', '$exc');
      return;
    }
    link = true;
    instState = st.state;
    instFixture = st.fixture;
    hvMv = st.hvMv;
    armed = st.state == proto.State.hvArmed;
    // A STATUS reply says nothing about whether the harness is safe to touch,
    // and it cannot report `running` at all - so stay UNKNOWN.
    handling = (armed || hvMv > 0) ? 'live' : 'unknown';
    onHv = st.fixture == proto.Fixture.hv;
    log('ok', 'link',
        'connected — state ${st.state.wire}, fixture ${st.fixture.wire}');

    final idRes = await _cmd(proto.commands.identify());
    if (idRes.ok && idRes.reply is msg.IdReply) {
      final id = idRes.reply as msg.IdReply;
      fwVersion = id.fw;
      fwBuild = id.build;
      log('info', 'link',
          'firmware ${id.fw}${id.build == null ? "" : " built ${prettyStamp(id.build!)}"}'
          ' · GUI built ${prettyStamp(kBuildStamp)}');
    }
    final calRes = await _cmd(proto.commands.calGet());
    if (calRes.ok && calRes.reply is msg.CalReply) {
      cal = calRes.reply as msg.CalReply;
    }
    final limRes = await _cmd(proto.commands.limitsGet());
    if (limRes.ok && limRes.reply is msg.LimitsReply) {
      limits = limRes.reply as msg.LimitsReply;
    }

    try {
      final entries = await cm.netlistGet();
      if (entries.isNotEmpty) {
        rebuildNets(entries);
        log('ok', 'nl',
            'netlist read from instrument — ${entries.length} nets');
      } else {
        // The instrument's netlist is empty — every boot starts that way; it
        // is RAM-only and nothing re-populates it. The pre-connection
        // placeholder (a demo harness, not measured data — see buildNets())
        // must not keep claiming "MTX netlist loaded" once we know better:
        // that reads as "Run S1 will work" when the instrument would refuse
        // CONT RUN verify / RES RUN outright with ERR ERANGE no netlist.
        // Geometry stays as-is — only the loaded flag the gating reads on
        // (can()) changes — same as the operator unloading it by hand.
        nlMtx.loaded = false;
        log(
          'warn',
          'nl',
          'no netlist on the instrument — run cross continuity and save it '
          'before netlist-mode continuity or resistance will run',
        );
      }
    } on Object {
      // A missing netlist is not an error the operator needs to see here;
      // the netbars already say none is loaded.
    }

    updateControls();
    paintLink();
  }

  /// Netlist rows by `hi:lo`, as last loaded from a file — the descriptive
  /// half ([ParsedNetPair.name], pin labels, joint detail) that the
  /// instrument itself never stores.
  Map<String, ParsedNetPair> _rowMeta = <String, ParsedNetPair>{};

  /// `S.rebuildNets(pairs)` — rebuild the harness model from real (hi,lo) pin
  /// pairs. The fixture map — which connector each board pin lands on — is a
  /// GUI-side artifact; the instrument only ever talks in pins 1..256.
  void rebuildNets(List<msg.NetEntry> pairs) {
    // The active fixture (whatever setActiveFixture() last set - the demo
    // placeholder, or a netlist-derived guess, see _fixtureFromGuess and
    // browseMtxNetlist()) might not cover every pin THIS netlist references
    // - e.g. a real NETLIST GET from the instrument can differ from
    // whatever file was last used to guess a layout. Extend it rather than
    // let a pin resolve to nothing - every PinRef this method creates must
    // have a real entry in kConn, since painters.dart/cont_view.dart look
    // it up unconditionally.
    //
    // GUI-23: HI and LO are the instrument's two independently-addressed
    // 1..256 spaces (matrix_card.h), not one shared flat range - pinNode
    // below searches Source ('L') connectors first for `hi` and
    // Destination ('R') first for `lo`, falling back to any connector, so
    // "does this pin already resolve" has to run that exact same
    // side-then-fallback search (`coversPin`) rather than compare against
    // a precomputed per-side boundary - a fixture can be in either of two
    // base schemes (_fixtureFromGuess): L and R each restarting their own
    // base at 0 (a real Source/Destination distinction) or one shared
    // sequence where R continues right after L ends (the demo fixture, or
    // a guess with no real src/dst distinction to key off, e.g. a
    // symmetric connector pair reusing one id for both mating halves) -
    // and only running the real search, not a numeric shortcut, gets both
    // right without needing to know which scheme is active.
    final maxHi = pairs.fold<int>(0, (m, p) => math.max(m, p.hi));
    final maxLo = pairs.fold<int>(0, (m, p) => math.max(m, p.lo));
    bool coversPin(int pin, String preferSide) {
      for (final c in kFix.connectors) {
        if (c.side == preferSide && pin > c.base && pin <= c.base + c.pins) {
          return true;
        }
      }
      return kFix.connectors
          .any((c) => pin > c.base && pin <= c.base + c.pins);
    }

    final needL = !coversPin(maxHi, 'L');
    final needR = !coversPin(maxLo, 'R');
    if (needL || needR) {
      // Neither the preferred side nor the fallback covers it, so the pin
      // is past every connector currently in the fixture - safe to plant
      // the extension right after the highest base+pins seen anywhere,
      // regardless of which scheme produced it.
      final reach = kFix.connectors.isEmpty
          ? 0
          : kFix.connectors.map((c) => c.base + c.pins).reduce(math.max);
      final extended = List<ConnectorDef>.from(kFix.connectors);
      if (needL) {
        extended.add(ConnectorDef(
          id: '?L',
          label: 'Unassigned',
          type: ConnType.rect,
          pins: maxHi - reach,
          side: 'L',
          base: reach,
        ));
      }
      if (needR) {
        extended.add(ConnectorDef(
          id: '?R',
          label: 'Unassigned',
          type: ConnType.rect,
          pins: maxLo - reach,
          side: 'R',
          base: reach,
        ));
      }
      setActiveFixture(
          FixtureDef(name: kFix.name, rev: kFix.rev, connectors: extended));
    }

    // Real per-connector lookup against the (now guaranteed-covering)
    // active fixture (GUI-11). `isSrc` restricts the search to the
    // matching side first (Source connectors for `hi`, Destination for
    // `lo`) - side is real provenance for a guessed fixture with distinct
    // Conn ID/Conn ID B ids (GUI-19's `GuessedConnector.side`), a cosmetic
    // list-half split otherwise - falling back to the unrestricted search
    // in that case keeps today's existing (best-effort, unchanged)
    // behaviour rather than guessing at a distinction that isn't really
    // there. Before GUI-23, this searched the *same* full list for both
    // `hi` and `lo` regardless of side, so a straight-through net (equal
    // pin numbers, the ordinary case per GUI-08) always resolved src and
    // dst to the same connector whenever that number fell inside one
    // connector's range - e.g. every net in `netlist_full_256x256.xlsx`
    // showing "MTX-A1 pin 5" on *both* ends instead of "MTX-A1 pin 5" ->
    // "MTX-B1 pin 5".
    PinRef pinNode(int pin, {required bool isSrc}) {
      final side = isSrc ? 'L' : 'R';
      for (final c in kFix.connectors) {
        if (c.side == side && pin > c.base && pin <= c.base + c.pins) {
          return PinRef(c.id, pin - c.base);
        }
      }
      for (final c in kFix.connectors) {
        if (pin > c.base && pin <= c.base + c.pins) {
          return PinRef(c.id, pin - c.base);
        }
      }
      return PinRef('?', pin); // unreachable after the extension above
    }

    // Pin labels are re-derived on every rebuild.
    for (final c in kFix.connectors) {
      c.pinLabels.clear();
    }
    void label(PinRef r, String? text) {
      if (text == null || text.isEmpty || r.c == '?') return;
      final c = kConn[r.c];
      if (c != null) c.pinLabels[r.p] = text;
    }

    // Rows that share a net name are ONE net. A source with several rows is a
    // Y branch, several sources into one destination its mirror image, several
    // on both ends a multi-drop node; one row each stays a plain wire. Rows
    // with no net name stand alone.
    final order = <String>[];
    final groups = <String, List<int>>{};
    for (var i = 0; i < pairs.length; i++) {
      final meta = _rowMeta['${pairs[i].hi}:${pairs[i].lo}'];
      final nm = meta?.name?.trim() ?? '';
      final key = nm.isEmpty ? 'row:$i' : 'net:$nm';
      (groups[key] ??= <int>[]).add(i);
      if (groups[key]!.length == 1) order.add(key);
    }

    nets = <Net>[];
    for (final key in order) {
      final idx = groups[key]!;
      final srcRefs = <PinRef>[];
      final dstRefs = <PinRef>[];
      final netPairs = <NetPair>[];
      String? detail;
      String? netName;
      for (final i in idx) {
        final pr = pairs[i];
        final meta = _rowMeta['${pr.hi}:${pr.lo}'];
        final srcRef = pinNode(pr.hi, isSrc: true);
        final dstRef = pinNode(pr.lo, isSrc: false);
        if (!srcRefs.contains(srcRef)) srcRefs.add(srcRef);
        if (!dstRefs.contains(dstRef)) dstRefs.add(dstRef);
        netPairs.add(NetPair(
          hi: pr.hi,
          lo: pr.lo,
          src: srcRef,
          dst: dstRef,
          srcLabel: meta?.srcLabel,
          dstLabel: meta?.dstLabel,
        ));
        label(srcRef, meta?.srcLabel);
        label(dstRef, meta?.dstLabel);
        netName ??= (meta?.name?.trim().isNotEmpty ?? false) ? meta!.name : null;
        final d = meta?.detail;
        if (d != null && d.isNotEmpty) {
          // A joint-bearing detail ("inline splice") outranks a plain one
          // ("straight") when rows disagree.
          if (detail == null || kindFromDetail(d) != null) detail = d;
        }
      }
      final first = pairs[idx.first];
      final String? joint;
      if (srcRefs.length == 1 && dstRefs.length == 1) {
        joint = kindFromDetail(detail) == 'I' ? 'I' : null;
      } else if (srcRefs.length > 1 && dstRefs.length > 1) {
        joint = 'M';
      } else {
        joint = 'Y';
      }
      final serial = nets.length + 1;
      nets.add(Net(
        name: netName ?? 'NET_${pad(serial, 3)}',
        src: srcRefs.first,
        srcExtra: srcRefs.sublist(1),
        dsts: dstRefs,
        pairs: netPairs,
        detail: detail,
        joint: joint,
        hs: first.hi - 1,
        ls: first.lo - 1,
        pinHi: first.hi,
        pinLo: first.lo,
        r: 0,
        v: 0,
        ins: 0,
        rmin: 0.05,
        rmax: 2.00,
        wire: '—',
        open: false,
        // HV relay assignment is a direct function of the source pin's own
        // flat position, not this loop's index - see the matching note in
        // design/model.dart's buildNets(). VERIFY against real HV harness
        // wiring at bring-up (PROJECT_LOG.md BU- items).
        card: (first.hi - 1) ~/ 64,
        relay: (first.hi - 1) % 64,
      ));
    }
    // What the instrument verifies is pairs, not grouped nets.
    netc = pairs.length;
    netAt = buildNetAt(nets);
    nlMtx.loaded = nets.isNotEmpty;
    nlMtx.nets = pairs.length;
    nlMtx.pins = {
      for (final p in pairs) ...['s${p.hi}', 'd${p.lo}']
    }.length;
    layoutFixture();
    routeNets(nets);
    updateControls();
  }

  // -------------------------------------------------------------------------
  // operator controls
  // -------------------------------------------------------------------------

  /// `#abortHv` / `#abortHv2` — live.js sends ABORT on the capture phase,
  /// then the design's own listener resets the view.
  Future<void> abort() async {
    // The firmware answers an ABORT with the run's `!DONE` carrying the counts
    // of the part that ran. That partial result must never be recorded as a
    // finished run (zero failures in a half-run would read as a PASS), so the
    // next `!DONE` is discarded.
    _abortedRun = running != null;
    await _cmd(proto.commands.abort());
    log('warn', 'seq', 'ABORT sent');
    resetAll();
  }

  /// True from an operator ABORT of a run in flight until that run's `!DONE`
  /// arrives (or the next run starts).
  bool _abortedRun = false;

  /// The most recent `!FAULT` the instrument reported, for the client app's
  /// fault dialog. Null until one arrives.
  String? lastFaultCode;
  String? lastFaultText;
  DateTime? lastFaultAt;

  /// `>FAULT CLEAR` — the only recovery from a latched fault (brief §3.2.1,
  /// FW-10): forces safe first, then clears the latch. A deliberate operator
  /// action only, offered from the status pill — never automatic.
  Future<void> clearFault() async {
    final res = await _cmd(proto.commands.faultClear());
    if (_reportRefusal('fault clear', res)) return;
    log('ok', 'seq', 'fault cleared — instrument returning to idle');
    paintLink();
  }

  /// `LIMITS SET r_max_mohm=<int> ins_min_mohm=<int>` (GUI-07). Both values
  /// are wire milliohms, same convention as `r_max_mohm` elsewhere in the
  /// protocol (brief §3.2). On success, `limits` is updated from the values
  /// just sent rather than re-issuing `LIMITS GET` - `<OK` on this command
  /// means the instrument accepted exactly what was asked for (brief §3.2.1:
  /// "any value" is accepted, there is no range refusal to reconcile).
  Future<void> setLimits(int rMaxMohm, int insMinMohm) async {
    final res = await _cmd(proto.commands.limitsSet(rMaxMohm, insMinMohm));
    if (_reportRefusal('limits set', res)) return;
    limits = msg.LimitsReply(rMaxMohm: rMaxMohm, insMinMohm: insMinMohm);
    log('ok', 'seq',
        'limits set: r_max ${rMaxMohm}mΩ, ins_min ${insMinMohm}mΩ');
    updateControls();
  }

  /// Where every completed run's report is written automatically (CSV and
  /// PDF), so a result is never lost because the operator closed the GUI before
  /// pressing Export. `null` (tests, or no writable location) disables it.
  final Directory? reportsDir;

  /// What a saved/exported report looks like. The console's own format by
  /// default; the client-styled app replaces it (see [ReportFormat]).
  ReportFormat reportFormat = const ConsoleReportFormat();

  /// The client app's Test Profile name, printed in the client PDF's metadata
  /// block. Blank in the engineering console (it has no profile concept).
  String profileName = '';

  /// The loaded netlist's `Harness ID` column, if it had one.
  String? nlHarnessId;

  /// The client app's "Connection Defaults" (Connector / Source / Destination):
  /// what a report row shows when its netlist row leaves that field empty, or
  /// when there is no netlist at all (Auto-Scan). Only `srcConnId`, `source`
  /// and `destination` are used.
  WireMeta wireDefaults = const WireMeta();

  /// [w] with the blanks filled from [wireDefaults].
  WireMeta _withDefaults(WireMeta? w) {
    final d = wireDefaults;
    String pick(String? v, String fallback) =>
        (v == null || v.isEmpty) ? fallback : v;
    return WireMeta(
      source: pick(w?.source, d.source),
      destination: pick(w?.destination, d.destination),
      srcConnId: pick(w?.srcConnId, d.srcConnId),
      dstConnId: pick(w?.dstConnId, d.dstConnId),
      srcPart: w?.srcPart ?? '',
      dstPart: w?.dstPart ?? '',
      colour: w?.colour ?? '',
      awg: w?.awg ?? '',
      length: w?.length ?? '',
      harnessNo: w?.harnessNo ?? '',
    );
  }

  /// Writes the report snapshot of [kind] (`cont` | `res` | `insul`) next to the
  /// run history. Failure to write is logged, never thrown: a full disk must not
  /// take down the run that just finished.
  Future<void> _autoSaveReport(String kind) async {
    final dir = reportsDir;
    if (dir == null) return;
    final String name;
    final String csv;
    final Future<Uint8List> Function() pdf;
    switch (kind) {
      case 'cont':
        final r = lastContReport;
        if (r == null) return;
        name = 'continuity';
        csv = reportFormat.contCsv(r);
        pdf = () => reportFormat.contPdf(r);
      case 'res':
        final r = lastResReport;
        if (r == null) return;
        name = 'resistance';
        csv = reportFormat.resCsv(r);
        pdf = () => reportFormat.resPdf(r);
      case 'insul':
        final r = lastInsulReport;
        if (r == null) return;
        name = 'insulation';
        csv = reportFormat.insulCsv(r);
        pdf = () => reportFormat.insulPdf(r);
      default:
        return;
    }
    try {
      dir.createSync(recursive: true);
      final stem = '${dir.path}${Platform.pathSeparator}'
          '${reportFormat.fileStem(name, _csvStamp(DateTime.now()), dutId)}';
      await File('$stem.csv').writeAsString(csv);
      await File('$stem.pdf').writeAsBytes(await pdf());
      log('ok', 'rpt', '$name report saved to $stem.(csv|pdf)');
    } on Object catch (e) {
      log('warn', 'rpt', 'could not save the $name report automatically: $e');
    }
  }

  /// GUI-05: "Export CSV" on the Results view's Run history panel. Writes
  /// every recorded run (oldest history entries last touched runs first) to
  /// a CSV file at a location the operator picks. Returns false, with a log
  /// line explaining why, if there is nothing to export yet or the operator
  /// cancelled the save dialog — never throws for either of those.
  Future<bool> exportHistoryCsv() async {
    final entries = history.load();
    if (entries.isEmpty) {
      log('warn', 'hist', 'no run history to export yet');
      return false;
    }
    final path = await pickSavePath(
      dialogTitle: 'Export run history',
      fileName: 'run_history_${_csvStamp(DateTime.now())}.csv',
      allowedExtensions: ['csv'],
    );
    if (path == null) return false; // operator cancelled

    final buf = StringBuffer(
        'Timestamp,Kind,MTX netlist,HV netlist,Passed,Failed,Verdict\n');
    for (final e in entries.reversed) {
      buf.writeln([
        e.timestamp.toIso8601String(),
        e.kind,
        e.mtxNetlist ?? '',
        e.hvNetlist ?? '',
        e.passed,
        e.failed,
        e.pass ? 'Pass' : 'Fail',
      ].map(_csvField).join(','));
    }
    await File(path).writeAsString(buf.toString());
    log('ok', 'hist', 'run history exported to $path');
    return true;
  }

  /// "Export CSV" next to "Save as MTX netlist" (Continuity view, cross
  /// mode) - writes the pairs the last cross-continuity scan found,
  /// independent of whether they have also been pushed to the instrument.
  /// Same save-dialog/no-op-on-cancel pattern as [exportHistoryCsv].
  Future<bool> exportDiscoveredNetlistCsv() async {
    if (_discovered.isEmpty) {
      log('warn', 'nl', 'no discovered netlist to export yet');
      return false;
    }
    final path = await pickSavePath(
      dialogTitle: 'Export discovered netlist',
      fileName: 'discovered_netlist_${_csvStamp(DateTime.now())}.csv',
      allowedExtensions: ['csv'],
    );
    if (path == null) return false; // operator cancelled

    final buf = StringBuffer('HS pin,LS pin\n');
    for (final p in _discovered) {
      buf.writeln('${p.$1},${p.$2}');
    }
    await File(path).writeAsString(buf.toString());
    log('ok', 'nl', 'discovered netlist exported to $path');
    return true;
  }

  static String _csvStamp(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}${two(t.month)}${two(t.day)}-'
        '${two(t.hour)}${two(t.minute)}${two(t.second)}';
  }

  static String _csvField(Object? v) {
    final s = v.toString();
    if (s.contains(',') || s.contains('"') || s.contains('\n')) {
      return '"${s.replaceAll('"', '""')}"';
    }
    return s;
  }

  /// `required_format`-shaped test reports (`report.dart`) — one CSV/PDF
  /// pair per completed run, generated from `lastContReport`/`lastResReport`/
  /// `lastInsulReport`. Each stays available until the next run of the same
  /// kind starts (see `_beginRun`), not persisted across a restart.
  Future<String?> _pickReportPath(String kind, String ext) {
    final stamp = _csvStamp(DateTime.now());
    return pickSavePath(
      dialogTitle: 'Export $kind report',
      fileName: 'report_${stamp}_$kind.$ext',
      allowedExtensions: [ext],
    );
  }

  Future<bool> exportContReportCsv() async {
    final r = lastContReport;
    if (r == null) {
      log('warn', 'rpt', 'no continuity report to export yet');
      return false;
    }
    final path = await _pickReportPath('continuity', 'csv');
    if (path == null) return false;
    await File(path).writeAsString(reportFormat.contCsv(r));
    log('ok', 'rpt', 'continuity report exported to $path');
    return true;
  }

  Future<bool> exportContReportPdf() async {
    final r = lastContReport;
    if (r == null) {
      log('warn', 'rpt', 'no continuity report to export yet');
      return false;
    }
    final path = await _pickReportPath('continuity', 'pdf');
    if (path == null) return false;
    await File(path).writeAsBytes(await reportFormat.contPdf(r));
    log('ok', 'rpt', 'continuity report exported to $path');
    return true;
  }

  Future<bool> exportResReportCsv() async {
    final r = lastResReport;
    if (r == null) {
      log('warn', 'rpt', 'no resistance report to export yet');
      return false;
    }
    final path = await _pickReportPath('resistance', 'csv');
    if (path == null) return false;
    await File(path).writeAsString(reportFormat.resCsv(r));
    log('ok', 'rpt', 'resistance report exported to $path');
    return true;
  }

  Future<bool> exportResReportPdf() async {
    final r = lastResReport;
    if (r == null) {
      log('warn', 'rpt', 'no resistance report to export yet');
      return false;
    }
    final path = await _pickReportPath('resistance', 'pdf');
    if (path == null) return false;
    await File(path).writeAsBytes(await reportFormat.resPdf(r));
    log('ok', 'rpt', 'resistance report exported to $path');
    return true;
  }

  Future<bool> exportInsulReportCsv() async {
    final r = lastInsulReport;
    if (r == null) {
      log('warn', 'rpt', 'no insulation report to export yet');
      return false;
    }
    final path = await _pickReportPath('insulation', 'csv');
    if (path == null) return false;
    await File(path).writeAsString(reportFormat.insulCsv(r));
    log('ok', 'rpt', 'insulation report exported to $path');
    return true;
  }

  Future<bool> exportInsulReportPdf() async {
    final r = lastInsulReport;
    if (r == null) {
      log('warn', 'rpt', 'no insulation report to export yet');
      return false;
    }
    final path = await _pickReportPath('insulation', 'pdf');
    if (path == null) return false;
    await File(path).writeAsBytes(await reportFormat.insulPdf(r));
    log('ok', 'rpt', 'insulation report exported to $path');
    return true;
  }

  /// Diagnostics — "Close path": `MANUAL PATH`, energising exactly the one
  /// HS/LS pair the operator picked. Diagnostics only (brief §3.2); nothing
  /// else about the harness or a run is implied.
  /// `hiPin`/`loPin` are wire pins, 1..256.
  Future<void> manualClosePath(int hiPin, int loPin) async {
    final res = await _cmd(proto.commands.manualPath(hiPin, loPin));
    if (_reportRefusal('manual path', res)) return;
    log('info', 'diag',
        'manual path closed: HS ${pad(hiPin, 3)} -> LS ${pad(loPin, 3)}');
  }

  /// Diagnostics — "Run self-cal" (Calibration panel): `CAL RUN <hi> <lo>`,
  /// a standalone `Kelvin_MeasurePair` on the given pair. Unblocked by
  /// HW-04 landing this session — surfaces whether the ratiometric R131
  /// reference actually worked for this one reading, not carried by `!RES`.
  Future<void> calRun(int hiPin, int loPin) async {
    if (calRunning) return;
    final res = await _cmd(proto.commands.calRun(hiPin, loPin));
    if (_reportRefusal('cal run', res)) return;
    calRunning = true;
    log('info', 'diag',
        'cal run started: HS ${pad(hiPin, 3)} -> LS ${pad(loPin, 3)}');
    notifyListeners();
  }

  /// Diagnostics — "Rescan" (Bus map panel): `BUS SCAN`, probing every
  /// device the firmware has a confirmed address for.
  Future<void> busScan() async {
    if (busScanning) return;
    busScanResults.clear();
    notifyListeners();
    final res = await _cmd(proto.commands.busScan());
    if (_reportRefusal('bus scan', res)) return;
    busScanning = true;
    log('info', 'diag', 'bus scan started');
    notifyListeners();
  }

  /// Diagnostics — "Sweep this HS": `MANUAL SWEEP <hi>`, one HS pin against
  /// all 256 LS. Whole-run gated on the firmware side (`ERR EBUSY` while a
  /// real test is active); refused client-side too if a sweep is already
  /// running, since nothing else locally prevents a second tap.
  Future<void> manualSweep(int hiPin) async {
    if (sweeping) return;
    sweepHi = hiPin;
    sweepFound.clear();
    notifyListeners();
    final res = await _cmd(proto.commands.manualSweep(hiPin));
    if (_reportRefusal('manual sweep', res)) {
      sweepHi = null;
      return;
    }
    sweeping = true;
    log('info', 'diag', 'sweep started: HS ${pad(hiPin, 3)}');
    notifyListeners();
  }

  /// Diagnostics — "Discharge": `MANUAL OFF`, opens the manually driven path
  /// and forces the rail safe.
  Future<void> manualOff() async {
    final res = await _cmd(proto.commands.manualOff());
    if (_reportRefusal('manual off', res)) return;
    manualAdcMv = null;
    manualAdcCode = null;
    log('info', 'diag', 'manual off — path opened, rail forced safe');
  }

  /// Diagnostics — "Read temperature": `TEMP READ`. `<OK started` just means
  /// the sequencer accepted it; the actual reading arrives later as a
  /// `!TEMP` event ([onEvent]'s `TempEvent` case) and updates [boardTempDeciC]
  /// then. A missing/unpowered sensor or a bad CRC produces no event at all
  /// (see `commands.tempRead()`), so a stale [boardTempAt] is the only signal
  /// of that — there is nothing to await or time out here.
  Future<void> readTemp() async {
    final res = await _cmd(proto.commands.tempRead());
    if (_reportRefusal('temperature read', res)) return;
    log('info', 'diag', 'temperature read requested');
  }

  /// `$("#actBtn")` click.
  void actButtonPressed() {
    if (running != null) {
      // Stop must STOP the instrument, not just forget the run: a GUI-only
      // reset left the firmware executing (and, in Mode 2, the rail up).
      unawaited(abort());
      return;
    }
    if (!link) {
      log('warn', 'link',
          'not connected: choose the port and press Connect first');
      notifyListeners();
      return;
    }
    if (onHv && R['hv'] == null && can('hv').$1) {
      requestHv();
      return;
    }
    if (!onHv && R['cont'] == null && can('cont').$1) {
      runCont();
      return;
    }
    if (!onHv && R['cont'] == null && cmode == 'net' && !nlMtx.loaded) {
      // Netlist-mode continuity cannot start without an MTX netlist. Falling
      // through to resetAll() made the big button look dead; offer the ways
      // to get a netlist instead.
      openMtxNlExplainer();
      return;
    }
    if (!onHv && R['cont'] == 'pass' && R['res'] == null && can('res').$1) {
      runRes();
      return;
    }
    resetAll();
  }

  /// The `[data-run]` handlers.
  void runTest(String t) {
    if (t == 'hv') {
      runInsulation();
      return;
    }
    if (!can(t).$1) return;
    if (t == 'cont') runCont();
    if (t == 'res') runRes();
  }

  /// `$("#saveNl")` — push what cross-continuity found to the instrument as
  /// the working MTX netlist.
  ///
  /// Until this has run once, the instrument's netlist is empty and it
  /// refuses `CONT RUN verify` / `RES RUN` outright with `ERR ERANGE no
  /// netlist` (3.2) — discovery finds what is really there, but finding it
  /// is not the same as the instrument knowing it.
  Future<void> saveDiscoveredNetlist() async {
    if (_discovered.isEmpty) return;
    final stamp = DateTime.now().millisecondsSinceEpoch.toString();
    final ok = await _uploadNetlistPairs(
      List<(int, int)>.from(_discovered),
      name: 'AV-880_cross_${stamp.substring(stamp.length - 4)}.hnl',
      origin: 'cross',
    );
    if (ok) saveNlEnabled = false;
  }

  /// Pushes `pairs` to the instrument via `NETLIST BEGIN/ADD/END` — the only
  /// place that ever sends it — then rebuilds the GUI's own net model from
  /// the same pairs so both sides agree. Shared by cross-continuity's "Save
  /// as MTX netlist" ([saveDiscoveredNetlist]) and a real netlist file's
  /// "Browse the file system…" ([browseMtxNetlist]): the wire sequence and
  /// the rebuild are identical, only where the pairs came from differs.
  /// Returns whether the instrument accepted it.
  Future<bool> _uploadNetlistPairs(
    List<(int, int)> pairs, {
    required String name,
    required String origin,
    List<ParsedNetPair>? rows,
  }) async {
    final begin = await _cmd(proto.commands.netlistBegin(pairs.length));
    if (_reportRefusal('netlist upload', begin)) return false;
    for (final p in pairs) {
      final add = await _cmd(proto.commands.netlistAdd(p.$1, p.$2));
      if (_reportRefusal('netlist upload', add)) return false;
    }
    final end = await _cmd(proto.commands.netlistEnd());
    if (_reportRefusal('netlist upload', end)) return false;

    // The instrument only stores (hi, lo); the net names, pin labels and
    // joint details come from the file, so keep them for the rebuild (and for
    // a later reconnect's NETLIST GET, which can only return the pairs).
    _rowMeta = {
      for (final r in rows ?? const <ParsedNetPair>[]) '${r.hi}:${r.lo}': r,
    };
    // This is now the instrument's netlist, and the one to put back after an
    // insulation run that borrowed it for the HV netlist.
    _mtxPairs = List.of(pairs);
    _hvNetlistOnInstrument = false;
    rebuildNets([for (final p in pairs) msg.NetEntry(hi: p.$1, lo: p.$2)]);
    loadMtx(name, origin);
    log(
      'ok',
      'nl',
      'netlist uploaded to the instrument — ${pairs.length} nets. '
      'Verify-mode continuity and resistance are now available.',
    );
    updateControls();
    return true;
  }

  /// Escape key.
  void escape() {
    if (mdFixtureOpen) {
      cancelFixtureGuess(); // same as Cancel - reverts the applied guess
      return;
    }
    if (mdNlOpen || mdVerifyOpen || mdMtxOpen || mdPreOpen) {
      mdPreOpen = false;
      mdNlOpen = false;
      mdVerifyOpen = false;
      mdMtxOpen = false;
      notifyListeners();
      return;
    }
    if (running != null) {
      unawaited(abort()); // Esc during a run = Stop = ABORT, never GUI-only
      return;
    }
    resetAll();
  }

  @override
  void dispose() {
    unawaited(cm.disconnect());
    super.dispose();
  }
}
