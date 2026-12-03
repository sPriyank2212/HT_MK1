/// The **connector configuration**: which connector pin each tester channel is
/// wired to.
///
/// The instrument only ever talks in channel numbers (HI 1..256 on Side A, LO
/// 1..256 on Side B). What the operator reads on the harness is a connector:
/// `J1` pin 1..37 on a DB37. The mapping between the two is a property of how
/// the fixture is cabled, so it is not in the firmware: it comes from a small
/// spreadsheet, loaded on the Configuration tab (the same sheet the client's own
/// harness tester uses, `connector_config.xlsx`):
///
/// | Channel | Src Conn ID | Dst Conn ID | Connector Name | Src Pin | Dest Pin |
/// |---------|-------------|-------------|----------------|---------|----------|
/// | 10      | J1          | J2          | DB37           | 1       | 1        |
///
/// One row per channel. **Channel 10 of the tester is pin 1 of J1 on Side A and
/// pin 1 of J2 on Side B**; on screen, in the reports and in a netlist that is
/// all `J1 pin 1`, never "channel 10".
///
/// * `Src Conn ID` + `Src Pin` - where the Side-A (HI, source) end of the channel
///   lands. Required.
/// * `Dst Conn ID` - the connector on the Side-B (LO, destination) end. Blank =
///   the same name as `Src Conn ID`.
/// * `Dest Pin` - the pin on that Side-B connector. Blank = the same pin number
///   as `Src Pin`.
/// * `Connector Name` - free text (`J1 (DB37)`).
/// * `Src Part Number` / `Dst Part Number` - optional; a part number that states
///   its size (`DB37`) gives the connector its full pin count even when only some
///   of its pins are wired.
///
/// Pure Dart (the `excel` package only): importable from tests and `AppState`.
library;

import 'dart:typed_data';

import 'package:excel/excel.dart';

import 'netlist_file.dart';

/// Why a configuration sheet was refused: every problem found, one per line, so
/// the sheet can be fixed in one pass.
class PinMapException implements Exception {
  final String message;
  const PinMapException(this.message);

  @override
  String toString() => message;
}

/// One end of a channel: a pin on a named connector.
class PinEnd {
  final String conn;
  final int pin;

  /// The connector's part number, or ''.
  final String part;
  const PinEnd(this.conn, this.pin, [this.part = '']);

  @override
  String toString() => '$conn pin $pin';
}

/// One row of the sheet.
class PinChannel {
  final int channel;
  final String srcConn;
  final int? srcPin;
  final String dstConn;
  final int? dstPin;
  final String name;
  final String srcPart;
  final String dstPart;
  const PinChannel({
    required this.channel,
    this.srcConn = '',
    this.srcPin,
    this.dstConn = '',
    this.dstPin,
    this.name = '',
    this.srcPart = '',
    this.dstPart = '',
  });

  /// Where the Side-A (HI) end lands, or null when it has no connector pin.
  PinEnd? get endA => srcConn.isNotEmpty && srcPin != null
      ? PinEnd(srcConn, srcPin!, srcPart)
      : null;

  /// Where the Side-B (LO) end lands, or null when it has no connector pin.
  /// Without a `Dest Pin` it is the same pin number on the Dst (or, failing
  /// that, the Src) connector.
  PinEnd? get endB {
    final pin = dstPin ?? srcPin;
    final conn = dstConn.isNotEmpty ? dstConn : srcConn;
    if (pin == null || conn.isEmpty) return null;
    return PinEnd(conn, pin, dstPart.isNotEmpty ? dstPart : srcPart);
  }
}

/// One connector as the configuration describes it: a block of consecutive
/// tester channels, in pin order. `channel = base + pin`.
class MappedConnector {
  final String name;

  /// `L` = Side A (source, HI), `R` = Side B (destination, LO).
  final String side;
  final int base;
  final int pins;
  final String partNumber;
  final String connectorName;
  const MappedConnector({
    required this.name,
    required this.side,
    required this.base,
    required this.pins,
    required this.partNumber,
    required this.connectorName,
  });
}

class PinMap {
  /// The rows, by channel number.
  final List<PinChannel> channels;

  final Map<int, PinEnd> _a = {};
  final Map<int, PinEnd> _b = {};
  final Map<String, int> _chanA = {};
  final Map<String, int> _chanB = {};

  PinMap(List<PinChannel> rows)
      : channels = List.unmodifiable([...rows]
          ..sort((x, y) => x.channel.compareTo(y.channel))) {
    for (final c in channels) {
      final a = c.endA;
      if (a != null) {
        _a[c.channel] = a;
        _chanA[_key(a.conn, a.pin)] = c.channel;
      }
      final b = c.endB;
      if (b != null) {
        _b[c.channel] = b;
        _chanB[_key(b.conn, b.pin)] = c.channel;
        // Without a Dest Pin the Side-B connector is the same connector under
        // another name: a netlist may use either.
        if (c.dstPin == null && c.srcConn.isNotEmpty) {
          _chanB.putIfAbsent(_key(c.srcConn, b.pin), () => c.channel);
        }
      }
    }
  }

  static String _key(String conn, int pin) => '${conn.trim().toLowerCase()}|$pin';

  /// Where the Side-A (source, HI) pin [channel] is on a connector.
  PinEnd? endA(int channel) => _a[channel];

  /// Where the Side-B (destination, LO) pin [channel] is on a connector.
  PinEnd? endB(int channel) => _b[channel];

  /// The channel a Side-A connector pin is wired to (names compare ignoring case).
  int? channelA(String conn, int pin) => _chanA[_key(conn, pin)];

  /// The channel a Side-B connector pin is wired to.
  int? channelB(String conn, int pin) => _chanB[_key(conn, pin)];

  bool get isEmpty => channels.isEmpty;

  /// True when Side B has its own pin numbers (a `Dest Pin` is filled in).
  bool get hasDestPins => channels.any((c) => c.dstPin != null);

  /// The connectors the sheet describes: Side A's first (in channel order), then
  /// Side B's. Each is a block of consecutive channels (see [validate]).
  List<MappedConnector> get connectors => [
        ..._connectors('L'),
        ..._connectors('R'),
      ];

  List<MappedConnector> _connectors(String side) {
    final byName = <String, List<(int channel, PinEnd end, PinChannel row)>>{};
    final order = <String>[];
    for (final c in channels) {
      final e = side == 'L' ? c.endA : c.endB;
      if (e == null) continue;
      final k = e.conn.trim().toLowerCase();
      if (!byName.containsKey(k)) order.add(k);
      (byName[k] ??= []).add((c.channel, e, c));
    }
    final out = <MappedConnector>[];
    for (final k in order) {
      final rows = byName[k]!;
      final first = rows.first;
      var maxPin = 0;
      var part = '';
      var label = '';
      for (final (_, e, row) in rows) {
        if (e.pin > maxPin) maxPin = e.pin;
        if (part.isEmpty) part = e.part;
        if (label.isEmpty) label = row.name;
      }
      final stated = pinsFromPartNumber(part.isNotEmpty ? part : label) ?? 0;
      out.add(MappedConnector(
        name: first.$2.conn,
        side: side,
        base: first.$1 - first.$2.pin,
        pins: maxPin > stated ? maxPin : stated,
        partNumber: part,
        connectorName: label,
      ));
    }
    return out;
  }

  /// Every problem with the mapping, one line each (empty when it is usable).
  /// A connector's pins must sit on consecutive channels in pin order - that is
  /// what the Connector View and the wire resolver can express - and no channel
  /// or connector pin may be listed twice.
  List<String> validate() {
    final errors = <String>[];
    final seenA = <String, int>{};
    final seenB = <String, int>{};
    final seenCh = <int, int>{};
    for (final c in channels) {
      if (seenCh.containsKey(c.channel)) {
        errors.add('Channel ${c.channel} is listed twice');
      }
      seenCh[c.channel] = 1;
      if (c.channel < 1 || c.channel > kMaxNetlistPin) {
        errors.add('Channel ${c.channel} is outside 1..$kMaxNetlistPin');
      }
      final a = c.endA;
      if (a != null) {
        final k = _key(a.conn, a.pin);
        if (seenA.containsKey(k)) {
          errors.add('Side A ${a.conn} pin ${a.pin} is on channel '
              '${seenA[k]} and channel ${c.channel}');
        }
        seenA[k] = c.channel;
      }
      final b = c.endB;
      if (b != null) {
        final k = _key(b.conn, b.pin);
        if (seenB.containsKey(k)) {
          errors.add('Side B ${b.conn} pin ${b.pin} is on channel '
              '${seenB[k]} and channel ${c.channel}');
        }
        seenB[k] = c.channel;
      }
    }
    for (final side in const ['L', 'R']) {
      final label = side == 'L' ? 'Side A' : 'Side B';
      // each connector: channel - pin must be constant
      final offset = <String, (int off, int channel, int pin)>{};
      for (final c in channels) {
        final e = side == 'L' ? c.endA : c.endB;
        if (e == null) continue;
        final k = e.conn.trim().toLowerCase();
        final o = c.channel - e.pin;
        final f = offset[k];
        if (f == null) {
          offset[k] = (o, c.channel, e.pin);
        } else if (f.$1 != o) {
          errors.add('$label ${e.conn}: pin ${e.pin} is on channel ${c.channel} '
              'but pin ${f.$3} is on channel ${f.$2} - the pins of one connector '
              'must be on consecutive channels, in pin order');
        }
      }
      // connectors must not share channels
      final spans = _connectors(side);
      for (var i = 0; i < spans.length; i++) {
        for (var j = i + 1; j < spans.length; j++) {
          final x = spans[i], y = spans[j];
          if (x.base < y.base + y.pins && y.base < x.base + x.pins) {
            errors.add('$label ${x.name} (channels ${x.base + 1}..'
                '${x.base + x.pins}) overlaps ${y.name} (channels '
                '${y.base + 1}..${y.base + y.pins}) - a connector claims the '
                'channels of ALL its pins, wired or not, so its pin 1 must sit '
                'on the channel after the last pin of the previous connector');
          }
        }
      }
    }
    return errors;
  }

  // ---- reading ----------------------------------------------------------

  /// Reads a configuration sheet (`.xlsx`, `.xls` or `.csv`). Throws
  /// [PinMapException] listing every problem found.
  static PinMap parse(Uint8List bytes, {required String fileName}) {
    final List<List<String>> grid;
    try {
      grid = readSheetRows(bytes, fileName: fileName);
    } on NetlistFileFormatException catch (exc) {
      throw PinMapException(exc.message);
    }
    if (grid.isEmpty) {
      throw PinMapException('$fileName is empty');
    }
    final head = [for (final h in grid.first) _norm(h)];
    int? col(List<String> names) {
      for (final n in names) {
        final i = head.indexOf(n);
        if (i >= 0) return i;
      }
      return null;
    }

    final cChannel = col(_hChannel);
    final cSrcConn = col(_hSrcConn);
    final cSrcPin = col(_hSrcPin);
    final missing = [
      if (cChannel == null) 'Channel',
      if (cSrcConn == null) 'Src Conn ID',
      if (cSrcPin == null) 'Src Pin',
    ];
    if (missing.isNotEmpty) {
      throw PinMapException(
          "$fileName's header row is missing: ${missing.join(', ')}. Expected "
          'Channel, Src Conn ID, Dst Conn ID, Connector Name, Src Pin, Dest Pin.');
    }
    final cDstConn = col(_hDstConn);
    final cName = col(_hName);
    final cDstPin = col(_hDstPin);
    final cSrcPart = col(_hSrcPart);
    final cDstPart = col(_hDstPart);

    String at(List<String> r, int? c) =>
        c == null || c >= r.length ? '' : r[c].trim();
    int? num(String s) => s.isEmpty ? null : int.tryParse(s) ?? double.tryParse(s)?.toInt();

    final errors = <String>[];
    final rows = <PinChannel>[];
    for (var i = 1; i < grid.length; i++) {
      final r = grid[i];
      final n = i + 1; // the sheet's row number
      final ch = num(at(r, cChannel));
      if (ch == null || ch < 1) {
        errors.add('Row $n: Channel must be a whole number, 1 or greater');
        continue;
      }
      final srcConn = at(r, cSrcConn);
      final srcRaw = at(r, cSrcPin);
      final srcPin = num(srcRaw);
      final dstRaw = at(r, cDstPin);
      final dstPin = num(dstRaw);
      final dstConn = at(r, cDstConn);
      if (srcRaw.isNotEmpty && (srcPin == null || srcPin < 1)) {
        errors.add('Row $n: Src Pin must be a whole number, 1 or greater');
        continue;
      }
      if (dstRaw.isNotEmpty && (dstPin == null || dstPin < 1)) {
        errors.add('Row $n: Dest Pin must be a whole number, 1 or greater');
        continue;
      }
      if (srcConn.isNotEmpty != (srcPin != null)) {
        errors.add('Row $n: Src Conn ID and Src Pin must both be filled in');
        continue;
      }
      if (dstPin != null && dstConn.isEmpty && srcConn.isEmpty) {
        errors.add('Row $n: Dest Pin needs a Dst Conn ID');
        continue;
      }
      if (srcConn.isEmpty && dstConn.isEmpty) {
        errors.add('Row $n: channel $ch is wired to no connector');
        continue;
      }
      rows.add(PinChannel(
        channel: ch,
        srcConn: srcConn,
        srcPin: srcPin,
        dstConn: dstConn,
        dstPin: dstPin,
        name: at(r, cName),
        srcPart: at(r, cSrcPart),
        dstPart: at(r, cDstPart),
      ));
    }
    if (rows.isEmpty && errors.isEmpty) {
      errors.add('$fileName has a header row but no channels under it');
    }
    final map = PinMap(rows);
    errors.addAll(map.validate());
    if (errors.isNotEmpty) {
      const keep = 12;
      throw PinMapException([
        ...errors.take(keep),
        if (errors.length > keep) '... and ${errors.length - keep} more',
      ].join('\n'));
    }
    return map;
  }

  // ---- writing ----------------------------------------------------------

  static const List<String> header = [
    'Channel',
    'Src Conn ID',
    'Dst Conn ID',
    'Connector Name',
    'Src Pin',
    'Dest Pin',
    'Src Part Number',
    'Dst Part Number',
  ];

  /// The sheet as header + rows of numbers / text.
  List<List<Object?>> toRows() => [
        header,
        for (final c in channels)
          [
            c.channel,
            c.srcConn,
            c.dstConn,
            c.name,
            c.srcPin ?? '',
            c.dstPin ?? '',
            c.srcPart,
            c.dstPart,
          ],
      ];

  /// The configuration as an `.xlsx`: the sheet [parse] reads, then a `Notes`
  /// sheet that says how to fill it in (the loader reads only the first sheet).
  Uint8List toXlsx({bool notes = true}) {
    final book = Excel.createExcel();
    final first = book.getDefaultSheet()!;
    book.rename(first, 'Connector Config');
    final sheet = book['Connector Config'];
    CellValue cell(Object? v) {
      if (v is int) return IntCellValue(v);
      return TextCellValue(v == null ? '' : '$v');
    }

    for (final r in toRows()) {
      sheet.appendRow([for (final v in r) cell(v)]);
    }
    for (var c = 0; c < header.length; c++) {
      sheet
          .cell(CellIndex.indexByColumnRow(columnIndex: c, rowIndex: 0))
          .cellStyle = CellStyle(bold: true);
      sheet.setColumnWidth(c, c == 3 ? 20 : 15);
    }
    if (notes) {
      final n = book['Notes'];
      for (final line in kPinMapNotes) {
        n.appendRow([TextCellValue(line)]);
      }
      n.setColumnWidth(0, 110);
      n.cell(CellIndex.indexByColumnRow(columnIndex: 0, rowIndex: 0)).cellStyle =
          CellStyle(bold: true);
    }
    return Uint8List.fromList(book.encode()!);
  }

  /// An example of what the sheet is for: a DB37 on Side A wired to tester
  /// channels 10..46 reads `J1` pin 1..37 (and `J2` pin 1..37 on Side B), then a
  /// DB15 pair and a DB9 pair on the channels after it. Channels 1..9 and 71..256
  /// are simply not wired to a connector.
  factory PinMap.example() {
    final rows = <PinChannel>[];
    for (var p = 1; p <= 37; p++) {
      rows.add(PinChannel(
        channel: 9 + p,
        srcConn: 'J1',
        srcPin: p,
        dstConn: 'J2',
        dstPin: p,
        name: 'DB37',
        srcPart: 'DB37-M',
        dstPart: 'DB37-F',
      ));
    }
    for (var p = 1; p <= 15; p++) {
      rows.add(PinChannel(
        channel: 46 + p,
        srcConn: 'J3',
        srcPin: p,
        dstConn: 'J4',
        dstPin: p,
        name: 'DB15',
        srcPart: 'DB15-M',
        dstPart: 'DB15-F',
      ));
    }
    for (var p = 1; p <= 9; p++) {
      rows.add(PinChannel(
        channel: 61 + p,
        srcConn: 'J5',
        srcPin: p,
        dstConn: 'J6',
        dstPin: p,
        name: 'DB9',
        srcPart: 'DB9-M',
        dstPart: 'DB9-F',
      ));
    }
    return PinMap(rows);
  }

  // ---- header names -----------------------------------------------------

  static String _norm(String h) => h
      .toLowerCase()
      .replaceAll('#', '')
      .replaceAll('.', '')
      .trim()
      .replaceAll(RegExp(r'[\s\-]+'), '_');

  static const _hChannel = [
    'channel', 'ch', 'channel_no', 'channel_number', 'tester_channel', //
    'board_pin',
  ];
  static const _hSrcConn = [
    'src_conn_id', 'connector_id', 'conn_id', 'connector', 'src_connector', //
    'src_conn',
  ];
  static const _hDstConn = [
    'dst_conn_id', 'dest_conn_id', 'dest_connector_id', 'conn_id_b', //
    'connector_id_b', 'dst_connector', 'dst_conn',
  ];
  static const _hName = ['connector_name', 'conn_name', 'name'];
  static const _hSrcPin = [
    'src_pin', 'conn_pin', 'connector_pin', 'src_connector_pin', //
  ];
  static const _hDstPin = [
    'dest_pin', 'dst_pin', 'dest_conn_pin', 'side_b_pin', //
  ];
  static const _hSrcPart = [
    'src_part_number', 'part_number', 'part_no', 'connector_part_number', //
  ];
  static const _hDstPart = [
    'dst_part_number', 'dest_part_number', 'part_number_b', //
  ];
}

/// The `Notes` sheet of the example / exported configuration.
const List<String> kPinMapNotes = [
  'Connector configuration - how the tester\'s channels map to connector pins',
  '',
  'One row per tester channel. The tester only ever talks in channel numbers;',
  'this sheet turns a channel into "J1 pin 1" on screen, in the reports and in',
  'netlists. Netlists are then written in connector pins: Conn ID + Src Pin #',
  'on Side A, Conn ID B + Dst Pin # on Side B.',
  '',
  'Channel           The tester\'s channel number, 1..256 (HI n on Side A, LO n on',
  '                  Side B). Must be unique.',
  'Src Conn ID       The connector the Side-A (source) end of this channel is on',
  '                  (J1, J2 ...). Required.',
  'Dst Conn ID       The connector the Side-B (destination) end is on. Blank = the',
  '                  same connector name as Src Conn ID.',
  'Connector Name    Free text, e.g. DB37.',
  'Src Pin           The pin number on the Side-A connector (1, 2, 3 ...). Required.',
  'Dest Pin          The pin number on the Side-B connector. Blank = same as Src Pin.',
  'Src / Dst Part Number',
  '                  Optional. A part number that states its size (DB37, DB15-M)',
  '                  gives the connector its full pin count even if only some of',
  '                  its pins are wired.',
  '',
  'Rules checked when the file is loaded:',
  '  - a channel, or a connector pin on one side, listed twice',
  '  - the pins of one connector must be on consecutive channels in pin order',
  '    (J1 pin 1 = channel 10, pin 2 = channel 11, ...)',
  '  - two connectors on one side may not share channels. A connector claims the',
  '    channels of all its pins, wired or not, so the first pin of a connector belongs on',
  '    the channel right after the last pin of the previous connector',
  '',
  'Example: a DB37 on Side A wired to tester pins 10..46 is 37 rows, channel 10',
  '= J1 pin 1 ... channel 46 = J1 pin 37. The GUI then shows J1 pin 1..37, not 10..46.',
];
