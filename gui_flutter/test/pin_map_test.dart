// The connector configuration sheet (htproto/pin_map.dart): reading, checking
// and writing it, and the example sheet the Configuration tab hands out.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ht_mk1_gui/htproto/pin_map.dart';

Uint8List csv(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  group('the example sheet', () {
    final ex = PinMap.example();

    test('maps a DB37 on tester channels 10..46 to J1 pin 1..37', () {
      expect(ex.endA(10)!.conn, 'J1');
      expect(ex.endA(10)!.pin, 1);
      expect(ex.endA(46)!.pin, 37);
      expect(ex.endA(9), isNull, reason: 'channel 9 is not wired to a connector');
      expect(ex.endA(47)!.conn, 'J3');
      expect(ex.endB(10)!.conn, 'J2');
      expect(ex.endB(46)!.pin, 37);
    });

    test('is a valid configuration', () {
      expect(ex.validate(), isEmpty);
      final c = ex.connectors;
      expect([for (final k in c) k.name], ['J1', 'J3', 'J5', 'J2', 'J4', 'J6']);
      final j1 = c.first;
      expect((j1.side, j1.base, j1.pins), ('L', 9, 37));
    });

    test('goes to .xlsx and back unchanged', () {
      final bytes = ex.toXlsx();
      final back = PinMap.parse(bytes, fileName: 'example.xlsx');
      expect(back.channels.length, ex.channels.length);
      for (var i = 0; i < ex.channels.length; i++) {
        final a = ex.channels[i], b = back.channels[i];
        expect((b.channel, b.srcConn, b.srcPin, b.dstConn, b.dstPin),
            (a.channel, a.srcConn, a.srcPin, a.dstConn, a.dstPin));
      }
      // the Notes sheet is a second sheet: the loader only reads the first
      expect(PinMap.parse(ex.toXlsx(notes: false), fileName: 'x.xlsx').channels.length,
          ex.channels.length);
    });
  });

  group('reading a sheet', () {
    test("takes the client's own header names and a CSV", () {
      final m = PinMap.parse(
          csv('Channel,Src Conn ID,Dst Conn ID,Connector Name,Src Pin,Dest Pin\n'
              '1,J1,X1,J1 cable,1,\n'
              '2,J1,X1,J1 cable,2,\n'
              '3,J2,,J2 cable,1,\n'),
          fileName: 'connector_config.csv');
      expect(m.channels.length, 3);
      // no Dest Pin: Side B is the same pin number under the Dst Conn ID
      expect(m.endB(2)!.conn, 'X1');
      expect(m.endB(2)!.pin, 2);
      // no Dst Conn ID either: the same connector name
      expect(m.endB(3)!.conn, 'J2');
      // lookups ignore case, and either name works on Side B
      expect(m.channelA('j1', 2), 2);
      expect(m.channelB('x1', 2), 2);
      expect(m.channelB('J1', 2), 2);
      expect(m.channelA('J9', 1), isNull);
    });

    test('Dest Pin gives Side B its own pin numbers', () {
      final m = PinMap.parse(
          csv('Channel,Src Conn ID,Dst Conn ID,Connector Name,Src Pin,Dest Pin\n'
              '1,J1,J2,,1,11\n'
              '2,J1,J2,,2,12\n'),
          fileName: 'c.csv');
      expect(m.hasDestPins, isTrue);
      expect(m.endA(1)!.pin, 1);
      expect(m.endB(1)!.pin, 11);
      expect(m.channelB('J2', 12), 2);
    });

    test('refuses a sheet without the required columns', () {
      expect(
          () => PinMap.parse(csv('Channel,Foo\n1,2\n'), fileName: 'c.csv'),
          throwsA(isA<PinMapException>().having(
              (e) => e.message, 'message', contains('Src Conn ID'))));
    });

    test('lists every problem, with row numbers', () {
      try {
        PinMap.parse(
            csv('Channel,Src Conn ID,Src Pin\n'
                '1,J1,1\n'
                '1,J1,2\n' // channel twice
                '3,J1,1\n' // J1 pin 1 twice
                'x,J1,4\n' // not a number
                '5,,\n' // wired to nothing
                '6,J1,\n'), // conn without pin
            fileName: 'c.csv');
        fail('should be refused');
      } on PinMapException catch (e) {
        expect(e.message, contains('Row 5: Channel must be a whole number'));
        expect(e.message, contains('Row 6: channel 5 is wired to no connector'));
        expect(e.message, contains('Row 7: Src Conn ID and Src Pin must both'));
        expect(e.message, contains('Channel 1 is listed twice'));
        expect(e.message, contains('J1 pin 1 is on channel'));
      }
    });

    test("a connector's pins must be on consecutive channels, in pin order", () {
      final m = PinMap.parse(
          csv('Channel,Src Conn ID,Src Pin\n1,J1,1\n2,J1,2\n'),
          fileName: 'c.csv');
      expect(m.validate(), isEmpty);
      expect(
          () => PinMap.parse(
              csv('Channel,Src Conn ID,Src Pin\n1,J1,1\n2,J1,3\n'),
              fileName: 'c.csv'),
          throwsA(isA<PinMapException>().having(
              (e) => e.message, 'message', contains('consecutive channels'))));
    });

    test('two connectors may not claim the same channels', () {
      expect(
          () => PinMap.parse(
              csv('Channel,Src Conn ID,Src Pin\n'
                  '1,J1,1\n2,J1,2\n3,J1,3\n'
                  '3,J2,1\n4,J2,2\n'),
              fileName: 'c.csv'),
          throwsA(isA<PinMapException>()));
      // a DB37 part number claims all 37 channels even if few pins are wired
      expect(
          () => PinMap.parse(
              csv('Channel,Src Conn ID,Src Pin,Src Part Number\n'
                  '1,J1,1,DB37\n2,J1,2,DB37\n'
                  '10,J2,1,\n11,J2,2,\n'),
              fileName: 'c.csv'),
          throwsA(isA<PinMapException>().having(
              (e) => e.message, 'message', contains('overlaps'))));
    });
  });
}
