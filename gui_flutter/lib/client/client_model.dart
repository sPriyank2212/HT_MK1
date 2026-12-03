/// The client app's view of a run: the test modes, the rows the Results Table
/// shows for each, the verdict and the summary chips. Everything here is a
/// pure function of [AppState] (and the loaded netlist), so it is testable
/// without a widget tree.
///
/// Terminology is the client's: *Continuity (one-to-one)*, *Cross Continuity
/// (one-to-many)*, *Auto-Scan*, status `CONNECTED` / `NOT CONNECTED` /
/// `MISWIRE`, summary chips `Total / PASS / FAIL / OPEN / MISWIRE`. The MK1
/// tests — *Resistance (4-wire Kelvin)* and *HV Insulation* — are added to the
/// same Mode list and use the same table, chips and verdict box.
library;

import '../app/app_state.dart';
import '../app/report.dart';
import '../design/model.dart';
import '../htproto/netlist_file.dart' show WireMeta;
import '../htproto/pin_map.dart';

/// The Mode combo of the control bar.
enum ClientMode {
  continuity('Continuity (one-to-one)', 'cont'),
  cross('Cross Continuity (one-to-many)', 'cross'),
  resistance('Resistance (4-wire Kelvin)', 'res'),
  insulation('HV Insulation (500 V DC)', 'hv'),
  multi('Multi-Test Run', 'multi');

  final String label;
  final String key;
  const ClientMode(this.label, this.key);
}

/// The tests a Multi-Test Run can perform, in the order they run.
const List<ClientMode> kMultiOrder = [
  ClientMode.continuity,
  ClientMode.cross,
  ClientMode.resistance,
  ClientMode.insulation,
];

/// A row's outcome, in the client's words.
enum RowStatus {
  connected('CONNECTED'),
  notConnected('NOT CONNECTED'),
  miswire('MISWIRE'),

  /// Cross Continuity: a combination the netlist does not list, and which the
  /// sweep found open - exactly as it should be. Reads `NOT CONNECTED` like the
  /// client's matrix, but it is a PASS, not an OPEN fault.
  isolated('NOT CONNECTED'),
  pass('PASS'),
  failHigh('FAIL HIGH'),
  failLow('FAIL LOW'),
  fail('FAIL');

  final String label;
  const RowStatus(this.label);

  bool get good => this == connected || this == pass || this == isolated;
}

/// One line of the Results Table. Only the fields a mode uses are filled.
class CRow {
  final int test;
  final String source, connA, labelA, destination, connB, labelB;
  final String partA, partB, colour, awg, length, harnessNo;
  final int pinA, pinB;
  final RowStatus status;

  /// Resistance (mΩ) / insulation (MΩ) and the limit it was judged against.
  final String value, limit;

  /// Insulation rows: net name, HV card, HS pin, leakage voltage.
  final String net, card, hsPin, leakV;

  const CRow({
    required this.test,
    required this.status,
    this.source = '',
    this.connA = '',
    this.labelA = '',
    this.pinA = 0,
    this.pinB = 0,
    this.labelB = '',
    this.connB = '',
    this.destination = '',
    this.partA = '',
    this.partB = '',
    this.colour = '',
    this.awg = '',
    this.length = '',
    this.harnessNo = '',
    this.value = '',
    this.limit = '',
    this.net = '',
    this.card = '',
    this.hsPin = '',
    this.leakV = '',
  });

  /// This row with its connector / pin / source / destination text replaced.
  CRow copyWith({
    String? source,
    String? connA,
    String? labelA,
    int? pinA,
    String? partA,
    int? pinB,
    String? labelB,
    String? connB,
    String? partB,
    String? destination,
  }) =>
      CRow(
        test: test,
        status: status,
        source: source ?? this.source,
        connA: connA ?? this.connA,
        labelA: labelA ?? this.labelA,
        pinA: pinA ?? this.pinA,
        pinB: pinB ?? this.pinB,
        labelB: labelB ?? this.labelB,
        connB: connB ?? this.connB,
        destination: destination ?? this.destination,
        partA: partA ?? this.partA,
        partB: partB ?? this.partB,
        colour: colour,
        awg: awg,
        length: length,
        harnessNo: harnessNo,
        value: value,
        limit: limit,
        net: net,
        card: card,
        hsPin: hsPin,
        leakV: leakV,
      );

  CRow withTest(int n) => CRow(
        test: n,
        status: status,
        source: source,
        connA: connA,
        labelA: labelA,
        pinA: pinA,
        pinB: pinB,
        labelB: labelB,
        connB: connB,
        destination: destination,
        partA: partA,
        partB: partB,
        colour: colour,
        awg: awg,
        length: length,
        harnessNo: harnessNo,
        value: value,
        limit: limit,
        net: net,
        card: card,
        hsPin: hsPin,
        leakV: leakV,
      );
}

String _dash(String s) => s == '—' ? '' : s;

CRow _fromWire({
  required int test,
  required RowStatus status,
  required int hi,
  required int lo,
  required String connA,
  required String labelA,
  required String partA,
  required String connB,
  required String labelB,
  required String partB,
  WireMeta? w,
  String value = '',
  String limit = '',
}) =>
    CRow(
      test: test,
      status: status,
      pinA: hi,
      pinB: lo,
      source: w?.source ?? '',
      connA: _dash(connA).isNotEmpty ? connA : (w?.srcConnId ?? ''),
      labelA: labelA,
      partA: partA.isNotEmpty ? partA : (w?.srcPart ?? ''),
      connB: _dash(connB).isNotEmpty ? connB : (w?.dstConnId ?? ''),
      labelB: labelB,
      partB: partB.isNotEmpty ? partB : (w?.dstPart ?? ''),
      destination: w?.destination ?? '',
      colour: w?.colour ?? '',
      awg: w?.awg ?? '',
      length: w?.length ?? '',
      harnessNo: w?.harnessNo ?? '',
      value: value,
      limit: limit,
    );

/// A pair that is (or is not) in the loaded netlist, as the table shows it.
class _Expected {
  final NetPair p;
  final Net net;
  const _Expected(this.p, this.net);
}

List<_Expected> _expected(AppState s) => [
      for (final n in s.nets)
        for (final p in n.pairs) _Expected(p, n),
    ];

/// "Pin N" for Side-A channel [ch] - N is the connector's pin when a connector
/// configuration is loaded, the tester channel otherwise. With [withConn] the
/// connector comes first (`J1 pin 4`).
String pinTextA(AppState s, int ch, {bool withConn = false}) =>
    _pinText(s.pinMap?.endA(ch), ch, withConn);

/// [pinTextA] for Side-B channel [ch].
String pinTextB(AppState s, int ch, {bool withConn = false}) =>
    _pinText(s.pinMap?.endB(ch), ch, withConn);

String _pinText(PinEnd? e, int ch, bool withConn) => e == null
    ? 'Pin $ch'
    : (withConn ? '${e.conn} pin ${e.pin}' : 'Pin ${e.pin}');

/// The rows the Results Table shows for [mode] right now.
///
/// Pins are shown as the CONNECTOR's pins when a connector configuration is
/// loaded (Configuration tab): `J1 pin 10`, not tester channel 19.
List<CRow> rowsFor(AppState s, ClientMode mode, {required bool autoScan}) {
  final rows = _rowsFor(s, mode, autoScan: autoScan);
  final map = s.pinMap;
  final cross = !autoScan && mode == ClientMode.cross;
  if (map == null && !cross) return rows;
  return [for (final r in rows) _present(s, r, map, cross: cross)];
}

/// [r] as the operator reads it: connector + connector pin from the
/// configuration ([map]), and in Cross Continuity the client's verbose
/// `Side A of J1 pin 10` Source / Destination text.
CRow _present(AppState s, CRow r, PinMap? map, {required bool cross}) {
  var connA = r.connA, labelA = r.labelA, partA = r.partA, pinA = r.pinA;
  var connB = r.connB, labelB = r.labelB, partB = r.partB, pinB = r.pinB;
  if (map != null) {
    final a = map.endA(r.pinA);
    if (a != null) {
      connA = a.conn;
      pinA = a.pin;
      if (partA.isEmpty) partA = a.part;
      if (labelA.isEmpty || labelA == 'Pin ${r.pinA}') labelA = 'Pin ${a.pin}';
    }
    final b = map.endB(r.pinB);
    if (b != null) {
      connB = b.conn;
      pinB = b.pin;
      if (partB.isEmpty) partB = b.part;
      if (labelB.isEmpty || labelB == 'Pin ${r.pinB}') labelB = 'Pin ${b.pin}';
    }
  }
  var source = r.source, destination = r.destination;
  if (cross) {
    String verbose(String side, String conn, int pin) =>
        conn.isEmpty ? '$side pin $pin' : '$side of $conn pin $pin';
    final sideA = r.source.isNotEmpty
        ? r.source
        : (s.wireDefaults.source.isEmpty ? 'Side A' : s.wireDefaults.source);
    final sideB = r.destination.isNotEmpty
        ? r.destination
        : (s.wireDefaults.destination.isEmpty
            ? 'Side B'
            : s.wireDefaults.destination);
    source = verbose(sideA, connA, pinA);
    destination = verbose(sideB, connB, pinB);
  }
  return r.copyWith(
    source: source,
    connA: connA,
    labelA: labelA,
    pinA: pinA,
    partA: partA,
    destination: destination,
    connB: connB,
    labelB: labelB,
    pinB: pinB,
    partB: partB,
  );
}

List<CRow> _rowsFor(AppState s, ClientMode mode, {required bool autoScan}) {
  if (autoScan) return _discoveredRows(s);
  switch (mode) {
    case ClientMode.continuity:
      return [
        for (final r in s.contRowsLive)
          _fromWire(
            test: r.testNum,
            status: r.status == 'CONNECTED'
                ? RowStatus.connected
                : RowStatus.notConnected,
            hi: r.srcPin,
            lo: r.dstPin,
            connA: r.srcConnId,
            labelA: r.srcPinLabel,
            partA: r.srcPartNumber,
            connB: r.dstConnId,
            labelB: r.dstPinLabel,
            partB: r.dstPartNumber,
            w: r.wire,
          ),
      ];
    case ClientMode.cross:
      return _crossRows(s);
    case ClientMode.resistance:
      final limit = s.limits == null ? '' : '${s.limits!.rMaxMohm}';
      return [
        for (final r in s.resRowsLive)
          _fromWire(
            test: r.testNum,
            status: switch (r.status) {
              'PASS' => RowStatus.pass,
              'FAIL_HIGH' => RowStatus.failHigh,
              'FAIL_LOW' => RowStatus.failLow,
              _ => RowStatus.fail,
            },
            hi: r.srcPin,
            lo: r.dstPin,
            connA: r.srcConnId,
            labelA: r.srcPinLabel,
            partA: r.srcPartNumber,
            connB: r.dstConnId,
            labelB: r.dstPinLabel,
            partB: r.dstPartNumber,
            w: r.wire,
            value: r.resistanceMohm.toStringAsFixed(1),
            limit: limit,
          ),
      ];
    case ClientMode.multi:
      // The controller resolves a Multi-Test Run to the stage on screen; this
      // is only a safe fallback.
      return _rowsFor(s, ClientMode.continuity, autoScan: false);
    case ClientMode.insulation:
      final limit = s.limits == null
          ? ''
          : (s.limits!.insMinMohm / 1.0e9).toStringAsFixed(1);
      return [
        for (final r in s.insulRowsLive)
          CRow(
            test: r.testNum,
            status: r.status == 'PASS' ? RowStatus.pass : RowStatus.fail,
            net: _dash(r.net),
            card: _dash(r.hvCard),
            hsPin: _dash(r.hsPin),
            leakV: r.leakV.toStringAsFixed(3),
            value: r.insulationMohm.toStringAsFixed(1),
            limit: limit,
          ),
      ];
  }
}

/// Auto-Scan: only the connections that are present, as the client shows them.
List<CRow> _discoveredRows(AppState s) {
  var i = 0;
  return [
    for (final (hi, lo) in s.discoveredPairs)
      CRow(
        test: ++i,
        status: RowStatus.connected,
        pinA: hi,
        pinB: lo,
        labelA: 'Pin $hi',
        labelB: 'Pin $lo',
      ),
  ];
}

/// Cross Continuity (one-to-many), as the client's results matrix: every source
/// pin of the netlist against every destination pin of the netlist - source 1
/// to destination 1..n, then source 2 to 1..n, and so on - one row per
/// combination, in source / destination pin order.
///
/// The instrument sweeps those combinations and reports the ones that conduct;
/// the PC judges each against the netlist:
///
/// * listed and found      - `CONNECTED`
/// * listed, not found     - `NOT CONNECTED` (an open wire: a FAIL)
/// * not listed, found     - `MISWIRE` (a FAIL)
/// * not listed, not found - `NOT CONNECTED`, as it should be (not a fault)
///
/// While the sweep is still running only the connections found so far are
/// shown; the full matrix appears when it finishes.
List<CRow> _crossRows(AppState s) {
  final exp = _expected(s);
  if (s.nets.isEmpty || exp.isEmpty) return _discoveredRows(s);

  // The netlist's own source and destination pins - the instrument scans just
  // those (an older firmware scans everything and the rest is dropped here).
  final srcInfo = <int, (PinRef, String?)>{};
  final dstInfo = <int, (PinRef, String?)>{};
  for (final e in exp) {
    srcInfo.putIfAbsent(e.p.hi, () => (e.p.src, e.p.srcLabel));
    dstInfo.putIfAbsent(e.p.lo, () => (e.p.dst, e.p.dstLabel));
  }
  final srcPins = srcInfo.keys.toList()..sort();
  final dstPins = dstInfo.keys.toList()..sort();
  final found = {
    for (final (hi, lo) in s.discoveredPairs)
      if (srcInfo.containsKey(hi) && dstInfo.containsKey(lo)) '$hi:$lo',
  };
  final listed = {for (final e in exp) e.p.key};

  CRow row(int n, int hi, int lo, RowStatus st) {
    final (sr, sl) = srcInfo[hi]!;
    final (dr, dl) = dstInfo[lo]!;
    return CRow(
      test: n,
      status: st,
      pinA: hi,
      pinB: lo,
      connA: connName(sr.c),
      connB: connName(dr.c),
      labelA: sl ?? 'Pin $hi',
      labelB: dl ?? 'Pin $lo',
    );
  }

  final rows = <CRow>[];
  var i = 0;
  if (!s.crossSweepDone) {
    // Still sweeping (or aborted): just what has been found.
    for (final hi in srcPins) {
      for (final lo in dstPins) {
        final key = '$hi:$lo';
        if (!found.contains(key)) continue;
        rows.add(row(++i, hi, lo,
            listed.contains(key) ? RowStatus.connected : RowStatus.miswire));
      }
    }
    return rows;
  }
  for (final hi in srcPins) {
    for (final lo in dstPins) {
      final key = '$hi:$lo';
      final isFound = found.contains(key);
      final isListed = listed.contains(key);
      rows.add(row(
          ++i,
          hi,
          lo,
          isFound
              ? (isListed ? RowStatus.connected : RowStatus.miswire)
              : (isListed ? RowStatus.notConnected : RowStatus.isolated)));
    }
  }
  return rows;
}

/// The verdict box: `—`, `PASS`, `FAIL`, `FAULT`, or `DONE` for a discovery.
String verdictFor(AppState s, ClientMode mode, {required bool autoScan}) {
  if (s.inFault) return 'FAULT';
  if (s.running != null) return '—';
  if (autoScan) return s.discoveredPairs.isEmpty ? '—' : 'DONE';
  switch (mode) {
    case ClientMode.continuity:
      return _verdict(s.R['cont']);
    case ClientMode.resistance:
      return _verdict(s.R['res']);
    case ClientMode.insulation:
      return _verdict(s.R['hv']);
    case ClientMode.cross:
      if (!s.crossSweepDone) return '—';
      final rows = _crossRows(s);
      if (rows.isEmpty) return '—';
      return rows.every((r) => r.status.good) ? 'PASS' : 'FAIL';
    case ClientMode.multi:
      // Resolved by ClientController (the verdict of a whole sequence).
      return '—';
  }
}

String _verdict(String? r) => switch (r) {
      'pass' => 'PASS',
      'fail' => 'FAIL',
      _ => '—',
    };

/// The summary chips under the table.
class Summary {
  final int total, pass, fail, open, miswire;
  const Summary(this.total, this.pass, this.fail, this.open, this.miswire);

  factory Summary.of(List<CRow> rows) {
    var pass = 0, fail = 0, open = 0, mis = 0;
    for (final r in rows) {
      switch (r.status) {
        case RowStatus.connected:
        case RowStatus.pass:
        case RowStatus.isolated:
          pass++;
        case RowStatus.notConnected:
          open++;
        case RowStatus.miswire:
          mis++;
        case RowStatus.failHigh:
        case RowStatus.failLow:
        case RowStatus.fail:
          fail++;
      }
    }
    return Summary(rows.length, pass, fail, open, mis);
  }
}

/// The columns each mode's table has, in the client's order.
enum Col {
  test('Test #'),
  source('Source'),
  partA('Part Number'),
  connA('Conn ID'),
  labelA('Src Pin Label'),
  pinA('Src Pin #'),
  value('Resistance (mΩ)'),
  limit('Limit (mΩ)'),
  limitIns('Limit (MΩ)'),
  status('Status'),
  pinB('Dst Pin #'),
  labelB('Dst Pin Label'),
  connB('Conn ID'),
  partB('Part Number'),
  destination('Destination'),
  net('Net'),
  card('HV Card'),
  hsPin('HS Pin'),
  leakV('Leak V'),
  insulation('Insulation (MΩ)');

  final String title;
  const Col(this.title);
}

List<Col> columnsFor(ClientMode mode, {required bool autoScan}) {
  if (autoScan) {
    return const [Col.test, Col.pinA, Col.labelA, Col.status, Col.pinB, Col.labelB];
  }
  switch (mode) {
    case ClientMode.continuity:
      return const [
        Col.test, Col.source, Col.connA, Col.labelA, Col.pinA, Col.status,
        Col.pinB, Col.labelB, Col.connB, Col.destination, //
      ];
    case ClientMode.cross:
      // The client hides the redundant pin/connector columns in cross mode.
      return const [Col.test, Col.source, Col.status, Col.destination];
    case ClientMode.resistance:
      return const [
        Col.test, Col.source, Col.connA, Col.labelA, Col.pinA, Col.value,
        Col.limit, Col.status, Col.pinB, Col.labelB, Col.connB,
        Col.destination, //
      ];
    case ClientMode.multi:
      return columnsFor(ClientMode.continuity, autoScan: false);
    case ClientMode.insulation:
      return const [
        Col.test, Col.net, Col.card, Col.hsPin, Col.leakV, Col.insulation,
        Col.limitIns, Col.status, //
      ];
  }
}

String cell(CRow r, Col c) => switch (c) {
      Col.test => '${r.test}',
      Col.source => r.source,
      Col.partA => r.partA,
      Col.connA => r.connA,
      Col.labelA => r.labelA,
      Col.pinA => '${r.pinA}',
      Col.value || Col.insulation => r.value,
      Col.limit || Col.limitIns => r.limit,
      Col.status => r.status.label,
      Col.pinB => '${r.pinB}',
      Col.labelB => r.labelB,
      Col.connB => r.connB,
      Col.partB => r.partB,
      Col.destination => r.destination,
      Col.net => r.net,
      Col.card => r.card,
      Col.hsPin => r.hsPin,
      Col.leakV => r.leakV,
    };

/// `ReportMeta` for a client-format report of the rows currently on screen.
ReportMeta metaFor(AppState s, {required bool pass, Duration? duration}) =>
    ReportMeta(
      dutId: s.dutId,
      operatorName: s.operatorName,
      netlistName: s.nlMtx.loaded ? s.nlMtx.name : null,
      pass: pass,
      when: DateTime.now(),
      testDuration: duration,
      profile: s.profileName,
    );
