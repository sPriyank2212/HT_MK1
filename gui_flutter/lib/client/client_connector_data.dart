/// What the Connector View draws, as plain data: the wires of the loaded
/// netlist grouped by their two connectors, each with the state the last run
/// left it in. The tab paints it (`client_connector_view.dart`) and the
/// Connector View PDF prints it (`client_report.dart`), so the two cannot
/// disagree.
library;

import '../app/app_state.dart';
import '../design/model.dart';
import 'client_model.dart';

enum ConnState { untested, running, pass, fail, miswire }

class ConnWire {
  int index;

  /// The pin numbers in the circles at the two ends: the connector's pins when a
  /// connector configuration is loaded, the tester's channels otherwise.
  final int hi, lo;
  final String labelA, labelB;
  final ConnState state;
  final String text;
  ConnWire(this.index, this.hi, this.lo, this.labelA, this.labelB, this.state,
      this.text);
}

class ConnGroup {
  final String left, right;
  final List<ConnWire> wires = [];
  ConnGroup(this.left, this.right);
}

List<ConnGroup> connGroups(AppState s,
    {required ClientMode viewMode, required bool autoScan}) {
  final out = <String, ConnGroup>{};
  ConnGroup grp(String l, String r) => out.putIfAbsent('$l|$r', () => ConnGroup(l, r));

  final resByKey = {
    for (final r in s.resRowsLive) '${r.srcPin}:${r.dstPin}': r,
  };
  final found = {for (final (hi, lo) in s.discoveredPairs) '$hi:$lo'};
  final sweepDone = s.running == null && found.isNotEmpty;
  var idx = 0;

  ConnWire wire(Net n, NetPair p) {
    idx++;
    final la = p.srcLabel ?? pinTextA(s, p.hi);
    final lb = p.dstLabel ?? pinTextB(s, p.lo);
    final ha = s.pinMap?.endA(p.hi)?.pin ?? p.hi;
    final hb = s.pinMap?.endB(p.lo)?.pin ?? p.lo;
    final key = p.key;
    if (viewMode == ClientMode.resistance && !autoScan) {
      final r = resByKey[key];
      if (r == null) return ConnWire(idx, ha, hb, la, lb, ConnState.untested, 'UNTESTED');
      final ok = r.status == 'PASS';
      return ConnWire(idx, ha, hb, la, lb, ok ? ConnState.pass : ConnState.fail,
          '${r.resistanceMohm.toStringAsFixed(1)} mΩ');
    }
    if (viewMode == ClientMode.cross || autoScan) {
      if (found.contains(key)) return ConnWire(idx, ha, hb, la, lb, ConnState.pass, 'PASS');
      if (sweepDone) return ConnWire(idx, ha, hb, la, lb, ConnState.fail, 'NOT CONNECTED');
      return ConnWire(idx, ha, hb, la, lb, ConnState.untested, 'UNTESTED');
    }
    if (n.reportedPairs.contains(key)) {
      final bad = n.openPairs.contains(key);
      return ConnWire(idx, ha, hb, la, lb, bad ? ConnState.fail : ConnState.pass,
          bad ? 'NOT CONNECTED' : 'PASS');
    }
    return ConnWire(idx, ha, hb, la, lb, ConnState.untested, 'UNTESTED');
  }

  if (autoScan) {
    final g = grp('Side A', 'Side B');
    for (final (hi, lo) in s.discoveredPairs) {
      idx++;
      g.wires.add(ConnWire(idx, s.pinMap?.endA(hi)?.pin ?? hi,
          s.pinMap?.endB(lo)?.pin ?? lo, pinTextA(s, hi, withConn: true),
          pinTextB(s, lo, withConn: true), ConnState.pass, 'PASS'));
    }
    return _numbered(out.values.where((g) => g.wires.isNotEmpty).toList());
  }

  for (final n in s.nets) {
    for (final p in n.pairs) {
      final g = grp(connName(p.src.c), connName(p.dst.c));
      g.wires.add(wire(n, p));
    }
  }

  // Cross Continuity: a connection found that the netlist does not list.
  if (viewMode == ClientMode.cross && sweepDone) {
    final listed = {
      for (final n in s.nets) for (final p in n.pairs) p.key,
    };
    for (final (hi, lo) in s.discoveredPairs) {
      if (listed.contains('$hi:$lo')) continue;
      idx++;
      grp('Unlisted', 'Unlisted')
          .wires
          .add(ConnWire(idx, s.pinMap?.endA(hi)?.pin ?? hi,
              s.pinMap?.endB(lo)?.pin ?? lo, pinTextA(s, hi, withConn: true),
              pinTextB(s, lo, withConn: true), ConnState.miswire, 'MISWIRE'));
    }
  }
  return _numbered(out.values.toList());
}

/// W1, W2, … in the order the wires are drawn. The netlist's own order would
/// number one connector's rows 1, 2, 3, 18 whenever a later net lands back on
/// it.
List<ConnGroup> _numbered(List<ConnGroup> groups) {
  var i = 0;
  for (final g in groups) {
    for (final w in g.wires) {
      w.index = ++i;
    }
  }
  return groups;
}


/// The blue band over the wires, as the tab titles it.
String connBandText(ClientMode m) =>
    '${m == ClientMode.resistance ? 'RESISTANCE' : 'CONTINUITY / RESISTANCE'}'
    '  —  Source Pins  ↔  Destination Pins';

const String connHvBandText = 'HV INSULATION  500 V DC  —  Net  ↔  Insulation';

/// One HV insulation row of the view: the net, where it was measured, the
/// measured insulation and its status.
class ConnHv {
  final String net, card, pin, status;
  final double mohm;
  const ConnHv(this.net, this.card, this.pin, this.mohm, this.status);
}

/// Everything the Connector View shows right now.
class ConnViewData {
  final ClientMode mode;
  final List<ConnGroup> groups;

  /// null when the view shows no HV band
  final List<ConnHv>? hv;
  const ConnViewData(this.mode, this.groups, this.hv);

  int get wires => groups.fold(0, (a, g) => a + g.wires.length);

  bool _any(bool Function(ConnState) t) =>
      groups.any((g) => g.wires.any((w) => t(w.state)));

  /// FAIL when any wire is a fault (or HV row fails), PASS when everything the
  /// view lists was tested and is good, NOT RUN when nothing was tested yet.
  String get verdict {
    final hvFail = hv?.any((h) => h.status != 'PASS') ?? false;
    if (_any((s) => s == ConnState.fail || s == ConnState.miswire) || hvFail) {
      return 'FAIL';
    }
    final tested = _any((s) => s == ConnState.pass) || (hv?.isNotEmpty ?? false);
    if (!tested || _any((s) => s == ConnState.untested || s == ConnState.running)) {
      return 'NOT RUN';
    }
    return 'PASS';
  }

  int count(ConnState st) =>
      groups.fold(0, (a, g) => a + g.wires.where((w) => w.state == st).length);
}

/// The Connector View as it is on screen now.
ConnViewData connViewData(AppState s,
    {required ClientMode viewMode, required bool autoScan}) {
  final showHv = viewMode == ClientMode.insulation ||
      s.insulRowsLive.isNotEmpty ||
      s.R['hv'] != null;
  return ConnViewData(
    viewMode,
    connGroups(s, viewMode: viewMode, autoScan: autoScan),
    showHv
        ? [
            for (final r in s.insulRowsLive)
              ConnHv(r.net == '—' ? '(net)' : r.net, r.hvCard, r.hsPin,
                  r.insulationMohm, r.status),
          ]
        : null,
  );
}
