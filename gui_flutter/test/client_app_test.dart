// The client-styled app against the built-in simulator: connect, load a
// netlist, run each mode, check the Results Table, the verdict, the summary
// chips, the two-stage HV prompts and the DUT ID auto-increment.
//
// Set CLIENT_SHOTS_OUT=<dir> to also write a PNG of each state.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ht_mk1_gui/app/app_state.dart';
import 'package:ht_mk1_gui/client/client_app.dart';
import 'package:ht_mk1_gui/client/client_controller.dart';
import 'package:ht_mk1_gui/client/client_dialogs.dart';
import 'package:ht_mk1_gui/client/client_output.dart';
import 'package:ht_mk1_gui/client/client_model.dart';
import 'package:ht_mk1_gui/design/model.dart';
import 'package:ht_mk1_gui/client/netlist_doc.dart';
import 'package:ht_mk1_gui/htproto/connection.dart';
import 'package:ht_mk1_gui/htproto/codec.dart' as proto;
import 'package:ht_mk1_gui/htproto/messages.dart' as msg;
import 'package:ht_mk1_gui/htproto/netlist_file.dart';
import 'package:ht_mk1_gui/htproto/pin_map.dart';
import 'package:ht_mk1_gui/htproto/simulator.dart';

const String kNetlistPath = 'required_format/example_netlist27072026.xlsx';

final String? kShots = Platform.environment['CLIENT_SHOTS_OUT'];
final GlobalKey _boundary = GlobalKey();

Future<void> _loadFonts() async {
  Future<void> load(String family, List<String> files) async {
    final l = FontLoader(family);
    for (final f in files) {
      final file = File('C:/Windows/Fonts/$f');
      if (file.existsSync()) {
        l.addFont(file.readAsBytes().then((b) => ByteData.sublistView(b)));
      }
    }
    await l.load();
  }

  await load('Segoe UI', ['segoeui.ttf', 'segoeuib.ttf', 'seguisb.ttf', 'segoeuii.ttf']);
  await load('Consolas', ['consola.ttf', 'consolab.ttf']);
}

class Rig {
  late SimulatorServer sim;
  late ConnectionManager cm;
  late AppState s;
}

Future<Rig> newRig(WidgetTester tester,
    {String scenario = 'pass',
    int nets = 22,
    bool connect = true,
    String? savePath,
    Directory? reportsDir}) async {
  final r = Rig();
  await tester.runAsync(() async {
    r.sim = await SimulatorServer.start(makeScenario(scenario, nets: nets),
        port: 0, interval: Duration.zero);
    r.cm = ConnectionManager(
      onEvent: (m) => r.s.onEvent(m),
      onLinkState: (st, d) => r.s.onLinkState(st, d),
      logDir: Directory.systemTemp,
    );
    r.s = AppState(
      cm: r.cm,
      host: '127.0.0.1',
      port: r.sim.port,
      serialLink: false,
      reportsDir: reportsDir,
      pickNetlistFile: () async =>
          ('example_netlist27072026.xlsx', File(kNetlistPath).readAsBytesSync()),
      pickSavePath: ({required dialogTitle, required fileName, required allowedExtensions}) async => savePath,
    );
    if (connect) await r.s.connect();
  });
  addTearDown(() async {
    await r.cm.disconnect();
    await r.sim.stop();
    setActiveFixture(buildDefaultFixture());
  });
  return r;
}

/// Waits for [cond], pumping as it goes: a run started from the test body
/// lives in the fake-async zone, and its continuations only advance when the
/// test pumps — socket I/O only advances in real time.
Future<void> waitUntil(WidgetTester tester, bool Function() cond,
    {int ms = 15000}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsedMilliseconds > ms) fail('timed out waiting');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump();
  }
}

Future<void> boot(WidgetTester tester, AppState s,
    {double w = 1600, double h = 900}) async {
  tester.view.physicalSize = Size(w, h);
  tester.view.devicePixelRatio = 1.0;
  await tester.pumpWidget(
      RepaintBoundary(key: _boundary, child: ClientApp(state: s)));
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> shot(WidgetTester tester, String name) async {
  await tester.pump(const Duration(milliseconds: 300));
  final out = kShots;
  if (out == null) return;
  await tester.runAsync(() async {
    final b = _boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final img = await b.toImage(pixelRatio: 1.0);
    final bd = await img.toByteData(format: ui.ImageByteFormat.png);
    Directory(out).createSync(recursive: true);
    File('$out/$name.png').writeAsBytesSync(bd!.buffer.asUint8List());
  });
}

ClientController ctlOf(WidgetTester tester) {
  final st = tester.state<State>(find.byType(ClientApp));
  // ignore: avoid_dynamic_calls
  return (st as dynamic).ctl as ClientController;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadFonts);
  tearDown(() => setActiveFixture(buildDefaultFixture()));

  testWidgets('starts disconnected with the client layout', (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, connect: false);
    await boot(tester, r.s);

    expect(find.text('Mode:'), findsOneWidget);
    expect(find.text('Continuity (one-to-one)'), findsOneWidget);
    expect(find.text('START TEST'), findsOneWidget);
    expect(find.text('STOP / ABORT'), findsOneWidget);
    for (final t in ['Connector View', 'Results Table', 'Log', 'Info', 'Configuration']) {
      expect(find.text(t), findsWidgets, reason: 'tab $t');
    }
    expect(find.text('CONNECTION'), findsOneWidget);
    expect(find.text('NETLIST / TEST MODE'), findsOneWidget);
    expect(find.text('TEST PROFILE'), findsOneWidget);
    expect(find.text('Not connected'), findsWidgets);
    expect(find.text('Designed and developed by Infinity Integrations Private Limited'),
        findsOneWidget);
    await shot(tester, '01_idle');
  });

  testWidgets('START is refused with a reason until connected and a netlist is loaded',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, connect: false);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    expect(ctl.startBlocked, 'Connect to the tester first');
    ctl.start();
    await tester.pump();
    expect(find.text('Connect to the tester first'), findsOneWidget);

    await tester.runAsync(() => r.s.connect());
    await tester.pump();
    expect(ctl.startBlocked, 'Load a netlist first (Browse…)');
    // Auto-Scan needs no netlist.
    ctl.setAutoScan(true);
    expect(ctl.startBlocked, isNull);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets('continuity: load netlist, run, table + verdict + chips + DUT++',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setDutId('HT-0007');

    await tester.runAsync(() => ctl.browseNetlist());
    await tester.pump();
    expect(r.s.nlMtx.loaded, isTrue);
    expect(find.text('CONNECTED — FW v${r.s.fwVersion}'), findsOneWidget);
    expect(ctl.startBlocked, isNull);
    await shot(tester, '02_netlist_loaded');

    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['cont'] != null);
    await tester.pump(const Duration(milliseconds: 100));

    expect(ctl.verdict, 'PASS');
    expect(ctl.rows, isNotEmpty);
    expect(ctl.rows.every((x) => x.status == RowStatus.connected), isTrue);
    expect(r.s.dutId, 'HT-0008', reason: 'DUT ID auto-increments after a test');
    await shot(tester, '03_continuity_pass');

    ctl.showTab(ClientTab.results);
    await tester.pump();
    expect(find.text('CONNECTED'), findsWidgets);
    expect(find.textContaining('Total: ${ctl.rows.length}'), findsOneWidget);
    await shot(tester, '04_results_table');

    // filter: only NOT CONNECTED → nothing
    ctl.setFilter(status: 'NOT CONNECTED');
    await tester.pump();
    expect(ctl.filteredRows, isEmpty);
    expect(find.text('No rows match the filters'), findsOneWidget);
    ctl.clearFilters();
  });

  testWidgets('faulty harness: FAIL verdict and NOT CONNECTED rows', (tester) async {
    addTearDown(tester.view.reset);
    // the simulator's net count must match the netlist's pair count (20)
    final r = await newRig(tester, scenario: 'opens_shorts', nets: 20);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['cont'] != null);
    await tester.pump(const Duration(milliseconds: 100));

    expect(ctl.verdict, 'FAIL');
    final sum = Summary.of(ctl.rows);
    expect(sum.open, greaterThan(0));
    expect(sum.pass + sum.open, sum.total);
    await shot(tester, '05_continuity_fail');
    ctl.showTab(ClientTab.results);
    await tester.pump();
    await shot(tester, '06_results_fail');
  });

  testWidgets('resistance runs after a netlist and fills the R column',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.setMode(ClientMode.resistance);
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['res'] != null);
    await tester.pump(const Duration(milliseconds: 100));
    expect(ctl.verdict, 'PASS');
    expect(ctl.rows.first.value, isNotEmpty);
    ctl.showTab(ClientTab.results);
    await tester.pump();
    expect(find.text('Resistance (mΩ)'), findsOneWidget);
    await shot(tester, '07_resistance');
    ctl.showTab(ClientTab.connector);
    await tester.pump();
    await shot(tester, '08_resistance_connector');
  });

  testWidgets('ui walkthrough: the sections changed in this round (screenshots)',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    await tester.pump();
    await shot(tester, 'a_netlist_panel_export_button');

    await tester.tap(find.text('File'));
    await tester.pump(const Duration(milliseconds: 300));
    await shot(tester, 'b_file_menu_open_result_folder');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 300));

    await tester.tap(find.text('Help'));
    await tester.pumpAndSettle();
    expect(find.text('About'), findsOneWidget);
    await tester.tap(find.text('About'));
    await tester.pumpAndSettle();
    expect(find.text('Integrated Harness Tester MKI'), findsWidgets);
    await shot(tester, 'c_about_integrated_mki');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    ctl.showTab(ClientTab.log);
    await tester.pump();
    await shot(tester, 'd_log_clear_log_moved_apart');

    ctl.setMode(ClientMode.resistance);
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['res'] != null);
    ctl.showTab(ClientTab.results);
    await tester.pump();
    await shot(tester, 'e_results_limit_mohm_header');

    ctl.setMode(ClientMode.multi);
    ctl.showTab(ClientTab.connector);
    await tester.pump();
    await shot(tester, 'f_mode_multi_test_run_selected');
  });

  testWidgets('Multi-Test Run pop-up: pick the tests, Confirm & Exit',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    expect(ctl.multiStages, kMultiOrder); // all four by default
    ctl.setMode(ClientMode.multi);
    showMultiTestDialog(tester.element(find.byType(ClientHome)), ctl);
    await tester.pumpAndSettle();
    expect(find.text('Confirm & Exit'), findsOneWidget);
    expect(find.text('Continuity (one-to-one)'), findsWidgets);
    expect(find.text('Cross Continuity (one-to-many)'), findsWidgets);
    expect(find.text('Resistance (4-wire Kelvin)'), findsWidgets);
    expect(find.text('HV Insulation (IR) Test (500 V DC)'), findsOneWidget);
    await shot(tester, 'g_multi_test_popup');
    // untick Cross Continuity inside the pop-up, then confirm
    await tester.tap(find.descendant(
        of: find.byType(Dialog),
        matching: find.text('Cross Continuity (one-to-many)')));
    await tester.pump();
    await tester.tap(find.text('Confirm & Exit'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm & Exit'), findsNothing);
    expect(ctl.multiStages, [
      ClientMode.continuity,
      ClientMode.resistance,
      ClientMode.insulation,
    ]);
    await shot(tester, 'h_control_bar_after_popup');
  });

  testWidgets('logs, results and netlists are copied into separate folders',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    final root = Directory.systemTemp.createTempSync('ht_out_');
    addTearDown(() => root.deleteSync(recursive: true));
    final out = ClientOutput(ctl, rootOf: () => root);
    final n = out.save();
    expect(n, greaterThanOrEqualTo(2));
    String at(String leaf) => '${root.path}${Platform.pathSeparator}$leaf';
    expect(Directory(at('Logs')).listSync().map((e) => e.path),
        contains(endsWith('.txt')));
    expect(Directory(at('Netlists')).listSync().map((e) => e.path),
        contains(endsWith('.xlsx')));
  });

  testWidgets('multi-test run chains continuity into resistance, in order',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.setMode(ClientMode.multi);
    // continuity -> resistance -> insulation (cross continuity has its own
    // test below: aborting a 256 x 256 sweep is not what this one is about)
    ctl.setMultiSelection({
      ClientMode.continuity,
      ClientMode.resistance,
      ClientMode.insulation,
    });
    expect(ctl.startBlocked, isNull);
    ctl.start();
    await tester.pump();
    // stage 1 on screen while it runs
    expect(ctl.viewMode, ClientMode.continuity);
    expect(ctl.verdict, '—');
    await waitUntil(tester, () => r.s.R['cont'] != null && r.s.running == null);
    // the next stage starts on its own after continuity ends. The simulator is
    // fast, so resistance may already be done: accept any stage after it.
    await waitUntil(tester, () => ctl.viewMode != ClientMode.continuity);
    expect(
        ctl.viewMode == ClientMode.resistance ||
            ctl.viewMode == ClientMode.insulation,
        isTrue);
    // stop before the HV stage: it needs the operator's safety prompts
    ctl.stop();
    await waitUntil(tester, () => r.s.running == null && !ctl.multiActive);
    expect(ctl.verdict, isNot('DONE'));
  });

  testWidgets('multi-test run with only Cross Continuity runs the sweep',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.setMode(ClientMode.multi);
    ctl.setMultiSelection({ClientMode.cross});
    expect(ctl.startBlocked, isNull);
    ctl.start();
    await tester.pump();
    expect(ctl.viewMode, ClientMode.cross);
    await waitUntil(tester, () => ctl.verdict != '—', ms: 60000);
    // the stage ran and was judged: DONE if the sweep matched the netlist
    expect(ctl.verdict, anyOf('DONE', 'FAIL'));
    expect(r.s.discoveredPairs, isNotEmpty);
  });

  testWidgets('Cross Continuity needs a netlist and tests only its pins',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setMode(ClientMode.cross);
    // limited to the netlist: nothing to test without one
    expect(ctl.startBlocked, contains('netlist'));

    await tester.runAsync(() => ctl.browseNetlist());
    expect(ctl.startBlocked, isNull);
    ctl.start();
    await tester.pump();
    await waitUntil(
        tester, () => r.s.running == null && r.s.discoveredPairs.isNotEmpty,
        ms: 60000);
    // the run sent CONT RUN cross (the netlist's pins), not the 256 x 256 scan
    // the fake harness has 22 nets of its own; a cross run answers only for
    // the 20 pairs of the loaded netlist (a full scan would report all 22)
    final listed = {
      for (final n in r.s.nets) for (final p in n.pairs) (p.hi, p.lo)
    };
    expect(r.s.discoveredPairs.toSet(), listed);
    final srcs = {for (final n in r.s.nets) for (final p in n.pairs) p.hi};
    final dsts = {for (final n in r.s.nets) for (final p in n.pairs) p.lo};
    for (final (hi, lo) in r.s.discoveredPairs) {
      expect(srcs.contains(hi) && dsts.contains(lo), isTrue,
          reason: 'found $hi-$lo, which is outside the netlist pins');
    }
  });

  testWidgets('insulation without pre-tests asks, then needs every box ticked',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setMode(ClientMode.insulation);
    expect(ctl.startBlocked, isNull);
    ctl.start();
    await tester.pump();
    expect(find.text('Run continuity and resistance first?'), findsOneWidget);
    await shot(tester, '09_prerequisite_prompt');

    await tester.runAsync(() => r.s.continueToInsulation(skipped: true));
    await tester.pump();
    // no HV netlist yet → asks for one
    expect(find.text('Select the HV netlist'), findsOneWidget);
    await shot(tester, '10_hv_netlist');
    r.s.loadHv('hv.xlsx', 3, 10);
    r.s.mdNlOpen = false;
    r.s.openVerify();
    await tester.pump();

    expect(find.text('HIGH VOLTAGE TEST — SAFETY WARNING'), findsOneWidget);
    // GUI-DLG-HV-003: CONFIRM is disabled until all three boxes are ticked.
    Finder confirm() => find.text('CONFIRM AND START');
    await tester.tap(confirm());
    await tester.pump();
    expect(r.s.running, isNull, reason: 'must not energise with no boxes ticked');
    await shot(tester, '11_hv_confirm_unticked');

    for (final label in [
      'Safety enclosure lid is fully closed and latched',
      'No personnel are in contact with the DUT or connectors',
    ]) {
      await tester.tap(find.text(label));
      await tester.pump();
    }
    await tester.tap(confirm());
    await tester.pump();
    expect(r.s.running, isNull, reason: 'two of three boxes is not enough');

    await tester.tap(find.text('DUT is fully isolated from external power supplies'));
    await tester.pump();
    await shot(tester, '12_hv_confirm_ticked');
    await tester.tap(confirm());
    await waitUntil(tester, () => r.s.running == null && r.s.R['hv'] != null);
    await tester.pump(const Duration(milliseconds: 100));
    expect(ctl.verdict, anyOf('PASS', 'FAIL'));
    expect(r.s.insulRowsLive, isNotEmpty);
    await shot(tester, '13_insulation_done');
    ctl.showTab(ClientTab.results);
    await tester.pump();
    expect(find.text('Insulation (MΩ)'), findsOneWidget);
    await shot(tester, '14_insulation_results');
  });

  testWidgets('auto-scan lists only present connections; Use as Netlist works',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, nets: 12);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setAutoScan(true);
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.discoveredPairs.isNotEmpty);
    await tester.pump(const Duration(milliseconds: 100));
    expect(ctl.verdict, 'DONE');
    expect(ctl.rows.length, r.s.discoveredPairs.length);
    await shot(tester, '15_autoscan');
    await tester.runAsync(() => ctl.useAutoScanAsNetlist());
    await tester.pump();
    expect(ctl.autoScan, isFalse);
    expect(r.s.nlMtx.loaded, isTrue);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  test('Auto-Scan netlist: real connector pins, channels kept for reload', () {
    // Side A connector J1 starts at channel 17, Side B connector J2 at 33.
    final conns = [
      ConnectorDef(
          id: 'J1',
          label: 'J1',
          type: ConnType.dsub,
          pins: 16,
          side: 'L',
          base: 16,
          partNumber: 'DB-A'),
      ConnectorDef(
          id: 'J2',
          label: 'J2',
          type: ConnType.dsub,
          pins: 16,
          side: 'R',
          base: 32,
          partNumber: 'DB-B'),
    ];
    final doc = NetlistDoc.fromDiscovered([(19, 37), (20, 40)],
        name: 'x.xlsx', connectors: conns);
    expect(doc.rows.length, 2);
    final r0 = doc.rows[0];
    expect(r0[NCol.connA], 'J1');
    expect(r0[NCol.partA], 'DB-A');
    expect(r0[NCol.labelA], 'Pin 3'); // channel 19 -> pin 3 of J1
    expect(r0[NCol.srcPin], '19'); // the channel stays for reload
    expect(r0[NCol.connB], 'J2');
    expect(r0[NCol.labelB], 'Pin 5'); // channel 37 -> pin 5 of J2
    expect(r0[NCol.dstPin], '37');
    // saved as .xlsx and read back by the netlist loader: same channels
    final back = parseNetlistWorkbook(doc.toBytes('xlsx'), fileName: 'x.xlsx');
    expect([for (final p in back.pairs) (p.hi, p.lo)], [(19, 37), (20, 40)]);
    expect(back.pairs.first.srcLabel, 'Pin 3');

    // no layout: nothing to convert, the label is the channel
    final bare = NetlistDoc.fromDiscovered([(19, 37)],
        name: 'y.xlsx', connector: 'X1');
    expect(bare.rows.single[NCol.labelA], 'Pin 19');
    expect(bare.rows.single[NCol.connA], 'X1');
  });

  testWidgets('Auto-Scan Export saves an .xlsx without a dialog; HV netlist is in the left pane',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, nets: 12);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    final tmp = Directory.systemTemp.createTempSync('autoscan_export_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    ctl.netlistsDir = () => tmp;

    // the HV netlist controls live in the left pane, not the Configuration tab
    expect(find.text('HV NETLIST'), findsOneWidget);
    ctl.showTab(ClientTab.config);
    await tester.pump();
    expect(find.text('HV NETLIST'), findsOneWidget); // still just the left pane's
    expect(find.textContaining('has its own netlist'), findsNothing);
    expect(find.text('HV CARD STACK'), findsOneWidget);
    ctl.showTab(ClientTab.connector);

    // nothing scanned yet: Export has nothing to save
    ctl.setAutoScan(true);
    await tester.pump();
    expect(await tester.runAsync(() => ctl.exportAutoScanNetlist()), isNull);

    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.discoveredPairs.isNotEmpty);
    await tester.pump(const Duration(milliseconds: 100));
    final path = await tester.runAsync(() => ctl.exportAutoScanNetlist());
    expect(path, isNotNull);
    expect(path, endsWith('.xlsx'));
    expect(File(path!).existsSync(), isTrue);
    final back = parseNetlistWorkbook(File(path).readAsBytesSync(),
        fileName: path.split(RegExp(r'[\/]')).last);
    expect([for (final p in back.pairs) (p.hi, p.lo)], r.s.discoveredPairs);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets('light theme and the other tabs render', (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    for (final t in [ClientTab.log, ClientTab.info, ClientTab.config]) {
      ctl.showTab(t);
      await tester.pump();
      await shot(tester, '20_tab_${t.name}');
    }
    ctl.setTheme(false);
    ctl.showTab(ClientTab.connector);
    await tester.pump();
    await shot(tester, '21_light');
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });


  testWidgets('Info and About name the model IHT_MK1', (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, connect: false);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.showTab(ClientTab.info);
    await tester.pump();
    expect(find.text('IHT_MK1'), findsOneWidget);
    expect(find.text('HT_MK1'), findsNothing);
  });

  testWidgets(
      'Cross Continuity lists every source pin against every destination pin',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setMode(ClientMode.cross);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.start();
    await tester.pump();
    await waitUntil(tester, () => r.s.running == null && r.s.crossSweepDone,
        ms: 60000);

    final srcs = {for (final n in r.s.nets) for (final p in n.pairs) p.hi}.toList()
      ..sort();
    final dsts = {for (final n in r.s.nets) for (final p in n.pairs) p.lo}.toList()
      ..sort();
    final listed = {
      for (final n in r.s.nets) for (final p in n.pairs) p.key
    };
    final rows = ctl.rows;
    expect(rows.length, srcs.length * dsts.length,
        reason: 'one row per source pin x destination pin');
    // source 1 against destination 1..n, then the next source against 1..n
    var i = 0;
    for (final hi in srcs) {
      for (final lo in dsts) {
        final row = rows[i++];
        expect((row.pinA, row.pinB), (hi, lo));
        expect(row.test, i);
        expect(
            row.status,
            listed.contains('$hi:$lo')
                ? RowStatus.connected
                : RowStatus.isolated);
        // the table reads like the client's: "Side A of J1 pin 4"
        expect(row.source, startsWith('Side A'));
        expect(row.destination, startsWith('Side B'));
      }
    }
    // not-listed + open is as it should be: PASS, not a pile of OPEN faults
    expect(ctl.verdict, 'PASS');
    final sum = Summary.of(rows);
    expect(sum.open, 0);
    expect(sum.miswire, 0);
    expect(sum.pass, sum.total);
    // and it is the report's matrix too
    expect(ctl.sweepReport()!.rows.length, rows.length);
    expect(ctl.sweepReport()!.meta.pass, isTrue);
  });

  testWidgets(
      'Cross Continuity: the automatic report is the whole matrix, as on screen',
      (tester) async {
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('ht_autosave_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final r = await newRig(tester, reportsDir: dir);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setMode(ClientMode.cross);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.start();
    await tester.pump();
    await waitUntil(tester, () => r.s.running == null && r.s.crossSweepDone,
        ms: 60000);
    // the run's report and the Connector View PDF are both written after it
    bool has(String tail) =>
        dir.existsSync() &&
        dir.listSync().whereType<File>().any(
            (f) => f.path.endsWith(tail) && f.lengthSync() > 0);
    await waitUntil(tester, () => has('.csv') && has('_connector.pdf'),
        ms: 30000);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)));
    final csv = dir
        .listSync()
        .whereType<File>()
        .singleWhere((f) => f.path.endsWith('.csv'));
    expect(
        dir.listSync().whereType<File>().where((f) => f.path.endsWith('.pdf')).length,
        2,
        reason: 'the report PDF and the Connector View PDF');
    final lines = csv.readAsLinesSync().where((l) => l.isNotEmpty).toList();
    final data = lines.where((l) => !l.startsWith('#')).length - 1; // - header
    expect(data, ctl.rows.length,
        reason: 'the automatic report must not be the partial list shown '
            'while the sweep ran');
    expect(data, greaterThan(r.s.nets.length));
  });

  testWidgets('the Connector View is saved as a PDF after a run, and on demand',
      (tester) async {
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('ht_cvpdf_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final out = '${dir.path}/manual_connector_view.pdf';
    final reports = Directory('${dir.path}/reports');
    final r = await newRig(tester, reportsDir: reports, savePath: out);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.start();
    await tester.pump();
    await waitUntil(tester, () => r.s.running == null && r.s.R['cont'] != null,
        ms: 60000);
    List<File> saved() => reports.existsSync()
        ? reports
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('_connector.pdf'))
            .toList()
        : [];
    await waitUntil(tester, () => saved().isNotEmpty && saved().first.lengthSync() > 0,
        ms: 30000);
    expect(saved().length, 1, reason: 'one connector view per run');
    // named like the run's own reports, for the DUT that was tested
    expect(saved().first.uri.pathSegments.last,
        matches(RegExp(r'^report_\d{8}_\d{6}_HT-0001_connector\.pdf$')));
    expect(String.fromCharCodes(saved().first.readAsBytesSync().take(5)), '%PDF-');
    // the tab's own button / File menu entry
    await tester.runAsync(() => ctl.exportConnectorViewPdf());
    expect(File(out).existsSync(), isTrue);
    expect(File(out).lengthSync(), greaterThan(2000));
  });

  testWidgets(
      'the test pair (Test_Netlist + Test_Connector_Config) loads together and passes',
      (tester) async {
    addTearDown(tester.view.reset);
    // The test netlist is a harness on the example configuration's connectors:
    // J1 -> J2 (DB37), J3 -> J4 (DB15), J5 -> J6 (DB9), written in connector pins.
    final colours = ['RED', 'BLK', 'WHT', 'BLU', 'GRN', 'YEL'];
    final doc = NetlistDoc(NetlistKind.mtx, name: 'Test_Netlist.xlsx');
    void harness(String a, String b, int wires, String prefix) {
      for (var pin = 1; pin <= wires; pin++) {
        final row = doc.addRow(connA: a, connB: b);
        // addRow carries the previous row's connectors on: say them
        row[NCol.connA] = a;
        row[NCol.connB] = b;
        row[NCol.net] = '${prefix}_${pin.toString().padLeft(2, '0')}';
        row[NCol.source] = 'Side A';
        row[NCol.destination] = 'Side B';
        row[NCol.srcPin] = '$pin';
        row[NCol.dstPin] = '$pin';
        row[NCol.colour] = colours[(pin - 1) % colours.length];
        row[NCol.awg] = '22';
        row[NCol.length] = '1.5';
        row[NCol.harnessNo] = 'TEST-001';
      }
    }

    harness('J1', 'J2', 20, 'SIG');
    harness('J3', 'J4', 10, 'PWR');
    harness('J5', 'J6', 6, 'CTRL');
    final netlist = doc.toXlsx();
    final config = PinMap.example().toXlsx();

    // `WRITE_TEST_PAIR=<folder> flutter test ...` writes the two files shipped
    // to the client (test_netlists/ in the repository)
    final outDir = Platform.environment['WRITE_TEST_PAIR'];
    if (outDir != null) {
      Directory(outDir).createSync(recursive: true);
      File('$outDir/Test_Netlist.xlsx').writeAsBytesSync(netlist);
      File('$outDir/Test_Connector_Config.xlsx').writeAsBytesSync(config);
    }
    // the files in the repository are what this test builds
    for (final (name, bytes) in [
      ('Test_Netlist.xlsx', netlist),
      ('Test_Connector_Config.xlsx', config),
    ]) {
      final f = File('../test_netlists/$name');
      expect(f.existsSync(), isTrue, reason: '$name is in test_netlists/');
      final onDisk = readSheetRows(f.readAsBytesSync(), fileName: name);
      final built = readSheetRows(bytes, fileName: name);
      expect(onDisk, built, reason: '$name is out of date: run with WRITE_TEST_PAIR');
    }

    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    expect(
        ctl.loadConnectorConfigBytes('Test_Connector_Config.xlsx',
            File('../test_netlists/Test_Connector_Config.xlsx').readAsBytesSync()),
        isTrue);
    expect(
        await tester.runAsync(() => r.s.loadMtxNetlistBytes('Test_Netlist.xlsx',
            File('../test_netlists/Test_Netlist.xlsx').readAsBytesSync())),
        isTrue);
    expect(r.s.mtxRows.length, 36);
    // J1 pin 1 is tester channel 10; J3 pin 1 is channel 47; J5 pin 1 is 62
    expect(r.s.mtxRows.first.hi, 10);
    expect(r.s.mtxRows[20].hi, 47);
    expect(r.s.mtxRows[30].hi, 62);
    ctl.setMode(ClientMode.continuity);
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['cont'] != null);
    expect(ctl.verdict, 'PASS');
    expect(ctl.rows.length, 36);
    expect(ctl.rows[20].connA, 'J3');
    expect(ctl.rows[20].pinA, 1);
    ctl.showTab(ClientTab.results);
    await tester.pump();
    await shot(tester, '25_test_pair_results');
    ctl.showTab(ClientTab.config);
    await tester.pump();
    await shot(tester, '26_test_pair_configuration');
    // the same pin number on two connectors is fine; the same WIRE twice is not
    final twice = NetlistDoc(NetlistKind.mtx, name: 'twice.xlsx');
    for (var i = 0; i < 2; i++) {
      final row = twice.addRow(connA: 'J1', connB: 'J2');
      row[NCol.srcPin] = '3';
      row[NCol.dstPin] = '3';
    }
    expect(
        await tester.runAsync(
            () => r.s.loadMtxNetlistBytes('twice.xlsx', twice.toXlsx())),
        isFalse);
    expect(r.s.logs.any((l) => l.message.contains('the same wire as netlist row 2')),
        isTrue);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets('Cross Continuity: an open wire and a miswire fail the matrix',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester, scenario: 'opens_shorts', nets: 20);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);
    ctl.setMode(ClientMode.cross);
    await tester.runAsync(() => ctl.browseNetlist());
    ctl.start();
    await tester.pump();
    await waitUntil(tester, () => r.s.running == null && r.s.crossSweepDone,
        ms: 60000);
    var rows = ctl.rows;
    final open = rows.where((x) => x.status == RowStatus.notConnected).toList();
    expect(open, isNotEmpty, reason: 'a listed wire the sweep did not find');
    expect(ctl.verdict, 'FAIL');
    expect(ctl.sweepReport()!.meta.pass, isFalse);

    // a connection between two netlist pins that the netlist does not list
    final listed = {
      for (final n in r.s.nets) for (final p in n.pairs) p.key
    };
    final srcs = {for (final n in r.s.nets) for (final p in n.pairs) p.hi};
    final dsts = {for (final n in r.s.nets) for (final p in n.pairs) p.lo};
    (int, int)? odd;
    for (final hi in srcs) {
      for (final lo in dsts) {
        if (!listed.contains('$hi:$lo')) odd ??= (hi, lo);
      }
    }
    r.s.cmode = 'cross';
    r.s.runKind = 'cont';
    r.s.onEvent(msg.ContResult(
        hi: odd!.$1, lo: odd.$2, status: proto.ContStatus.pass));
    r.s.runKind = null;
    rows = ctl.rows;
    expect(
        rows
            .where((x) => x.status == RowStatus.miswire)
            .map((x) => (x.pinA, x.pinB)),
        [odd]);
    expect(Summary.of(rows).miswire, 1);
  });

  testWidgets(
      'connector configuration: netlists in connector pins, shown as connector pins',
      (tester) async {
    addTearDown(tester.view.reset);
    final r = await newRig(tester);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);

    // Configuration tab: nothing loaded yet
    ctl.showTab(ClientTab.config);
    await tester.pump();
    expect(find.text('No connector configuration loaded - pins are tester channels.'),
        findsOneWidget);

    expect(
        ctl.loadConnectorConfigBytes(
            'connector_config_example.xlsx', PinMap.example().toXlsx()),
        isTrue);
    await tester.pump();
    expect(r.s.pinMap, isNotNull);
    expect(find.textContaining('connector_config_example.xlsx: 61 channels on 6 connectors'),
        findsOneWidget);
    expect(find.text('J1'), findsWidgets);
    await shot(tester, '22_config_connector_configuration');

    // a netlist written in J1 / J2 pins, as the harness drawing has it
    // (20 wires, J1 pins 10 and 12 crossed on the way to J2: a run this long
    // outlasts the zero-delay simulator's command round trip)
    final pairs = [
      for (var a = 1; a <= 20; a++) (a, a == 10 ? 12 : (a == 12 ? 10 : a)),
    ];
    final doc = NetlistDoc(NetlistKind.mtx, name: 'harness.xlsx');
    for (final (a, b) in pairs) {
      final row = doc.addRow(connA: 'J1', connB: 'J2');
      row[NCol.srcPin] = '$a';
      row[NCol.dstPin] = '$b';
    }
    expect(
        await tester.runAsync(
            () => r.s.loadMtxNetlistBytes('harness.xlsx', doc.toXlsx())),
        isTrue);
    // the instrument is given channels: J1 pin 1 is tester channel 10
    expect([for (final p in r.s.mtxRows) (p.hi, p.lo)],
        [for (final (a, b) in pairs) (9 + a, 9 + b)]);
    // the netlist list in the left panel reads connector pins too: NET_2 is
    // J1 pin 2 (tester channel 11)
    await tester.pump();
    expect(find.text('Pin 2'), findsWidgets);
    expect(find.text('Pin 11'), findsNothing);

    // ...and every table shows the connector's pins
    ctl.setMode(ClientMode.continuity);
    ctl.start();
    await waitUntil(tester, () => r.s.running == null && r.s.R['cont'] != null);
    await tester.pump(const Duration(milliseconds: 100));
    final rows = ctl.rows;
    expect([for (final x in rows) (x.connA, x.pinA, x.connB, x.pinB)],
        [for (final (a, b) in pairs) ('J1', a, 'J2', b)]);
    expect(rows.first.labelA, 'Pin 1');
    expect(rows[9].labelA, 'Pin 10');
    expect(rows[9].labelB, 'Pin 12');
    ctl.showTab(ClientTab.connector);
    await tester.pump();
    await shot(tester, '24_connector_view_connector_pins');

    // the editor opens the same connector pins, so Apply loads it back unchanged
    final back = ctl.loadedNetlistDoc(NetlistKind.mtx)!;
    expect([for (final x in back.rows) (x[NCol.srcPin], x[NCol.connA])],
        [for (final (a, _) in pairs) ('$a', 'J1')]);

    // Cross Continuity: the matrix is in connector pins as well
    ctl.setMode(ClientMode.cross);
    ctl.start();
    await tester.pump();
    await waitUntil(tester, () => r.s.crossSweepDone, ms: 20000);
    final cross = ctl.rows;
    expect(cross.length, 20 * 20);
    expect(cross.first.source, 'Side A of J1 pin 1');
    expect(cross.first.destination, 'Side B of J2 pin 1');
    expect(cross.last.source, 'Side A of J1 pin 20');
    expect(cross.last.destination, 'Side B of J2 pin 20');
    expect(ctl.verdict, 'PASS');
    ctl.showTab(ClientTab.results);
    await tester.pump();
    await shot(tester, '23_cross_matrix_connector_pins');

    // a pin that is not on a configured connector refuses the netlist
    final bad = NetlistDoc(NetlistKind.mtx, name: 'bad.xlsx');
    final row = bad.addRow(connA: 'J1', connB: 'J2');
    row[NCol.srcPin] = '38'; // J1 is a DB37
    row[NCol.dstPin] = '1';
    expect(
        await tester.runAsync(
            () => r.s.loadMtxNetlistBytes('bad.xlsx', bad.toXlsx())),
        isFalse);
    expect(r.s.nlMtx.name, 'harness.xlsx', reason: 'the loaded netlist stays');
    expect(r.s.logs.any((l) => l.message.contains('J1 pin 38')), isTrue);

    // Clear puts the channels back
    ctl.clearConnectorConfig();
    expect(r.s.pinMap, isNull);
    expect(ctl.rows.first.pinA, 10);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets('connector configuration: refused sheets say why; it is kept across restarts',
      (tester) async {
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('ht_cfg_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final r = await newRig(tester, connect: false);
    await boot(tester, r.s);
    final ctl = ClientController(r.s, dataDir: dir);

    // a sheet with a duplicate channel is refused, the reason is kept
    final bad = Uint8List.fromList(utf8.encode(
        'Channel,Src Conn ID,Src Pin\n1,J1,1\n1,J1,2\n'));
    expect(ctl.loadConnectorConfigBytes('bad.csv', bad), isFalse);
    expect(ctl.configProblem, contains('Channel 1 is listed twice'));
    expect(r.s.pinMap, isNull);

    expect(
        ctl.loadConnectorConfigBytes(
            'my_config.xlsx', PinMap.example().toXlsx()),
        isTrue);
    expect(ctl.configProblem, isNull);

    // a new controller on the same folder picks it up
    final r2 = await newRig(tester, connect: false);
    final ctl2 = ClientController(r2.s, dataDir: dir);
    expect(r2.s.pinMap, isNotNull);
    expect(r2.s.pinMapName, 'my_config.xlsx');
    expect(r2.s.pinMap!.channels.length, 61);

    ctl2.clearConnectorConfig();
    final r3 = await newRig(tester, connect: false);
    final ctl3 = ClientController(r3.s, dataDir: dir);
    expect(r3.s.pinMap, isNull, reason: 'Clear is kept too');
    for (final c in [ctl, ctl2, ctl3]) {
      c.dispose(); // cancels the toasts' timers
    }
  });

  testWidgets('connector configuration: Export and Example write a sheet that loads back',
      (tester) async {
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('ht_cfg_out_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final out = '${dir.path}/connector_config_example.xlsx';
    final r = await newRig(tester, connect: false, savePath: out);
    await boot(tester, r.s);
    final ctl = ctlOf(tester);

    expect(await tester.runAsync(() => ctl.saveConnectorConfigExample()), out);
    final example = PinMap.parse(File(out).readAsBytesSync(), fileName: 'x.xlsx');
    expect(example.channels.length, 61);
    expect(example.endA(10)!.toString(), 'J1 pin 1');

    // Export needs a configuration to export
    File(out).deleteSync();
    expect(await tester.runAsync(() => ctl.exportConnectorConfig()), isNull);
    ctl.loadConnectorConfigBytes('c.xlsx', PinMap.example().toXlsx());
    expect(await tester.runAsync(() => ctl.exportConnectorConfig()), out);
    expect(PinMap.parse(File(out).readAsBytesSync(), fileName: 'x.xlsx').channels.length,
        61);
  });

  test('DUT id increments its trailing number like the client', () {
    expect(ClientController.nextDutId('HT-0001'), 'HT-0002');
    expect(ClientController.nextDutId('HT-0099'), 'HT-0100');
    expect(ClientController.nextDutId('HRN9'), 'HRN10');
    expect(ClientController.nextDutId('ABC'), 'ABC-2');
    expect(ClientController.nextDutId(''), '');
  });
}
