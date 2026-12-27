import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:bilimusic/features/lan_sync/models/sync_message.dart';
import 'package:bilimusic/features/lan_sync/services/pairing_service.dart';
import 'package:bilimusic/features/lan_sync/services/sync_protocol.dart';

void main() {
  group('PairingService private topology', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test(
      'propagates a private edge and prunes it after direct unpair',
      () async {
        final pairing = PairingService();
        await pairing.load();
        await pairing.configureLocalId('A');
        await pairing.rememberDirectPeer('B', 'token-B');

        final changed = await pairing.mergeRoster([
          {'a': 'B', 'aToken': 'token-B', 'b': 'C', 'bToken': 'token-C'},
        ]);

        expect(changed, isTrue);
        expect(pairing.expectedTokenFor('C'), 'token-C');
        expect(pairing.rosterEdges, hasLength(2));

        await pairing.forgetPeer('B');

        expect(pairing.expectedTokenFor('B'), isNull);
        expect(pairing.expectedTokenFor('C'), isNull);
        expect(pairing.rosterEdges, isEmpty);
      },
    );

    test('does not retain a disconnected second group', () async {
      final pairing = PairingService();
      await pairing.load();
      await pairing.configureLocalId('A');
      await pairing.rememberDirectPeer('B', 'token-B');

      await pairing.mergeRoster([
        {'a': 'C', 'aToken': 'token-C', 'b': 'D', 'bToken': 'token-D'},
      ]);

      expect(pairing.expectedTokenFor('C'), isNull);
      expect(pairing.expectedTokenFor('D'), isNull);
      expect(pairing.rosterEdges, hasLength(1));
    });

    test('direct unpair removes token even when peer is still reachable via roster', () async {
      final pairing = PairingService();
      await pairing.load();
      await pairing.configureLocalId('A');
      await pairing.rememberDirectPeer('B', 'token-B');
      await pairing.rememberDirectPeer('C', 'token-C');
      // B-C 边由 roster 传播而来，取消 A-B 后 B 仍能经 A-C-B 到达。
      await pairing.mergeRoster([
        {'a': 'B', 'aToken': 'token-B', 'b': 'C', 'bToken': 'token-C'},
      ]);

      await pairing.forgetPeer('B');

      expect(pairing.expectedTokenFor('B'), isNull);
      expect(pairing.expectedTokenFor('C'), 'token-C');
      expect(
        pairing.rosterEdges.any((e) => e['a'] == 'B' || e['b'] == 'B'),
        isFalse,
      );

      // 其它设备转发的旧 roster 不能复活已取消的对端。
      await pairing.mergeRoster([
        {'a': 'B', 'aToken': 'token-B', 'b': 'C', 'bToken': 'token-C'},
      ]);
      expect(pairing.expectedTokenFor('B'), isNull);
      expect(pairing.expectedTokenFor('C'), 'token-C');

      // 重新走 PIN 配对后恢复。
      await pairing.rememberDirectPeer('B', 'token-B2');
      expect(pairing.expectedTokenFor('B'), 'token-B2');
    });

    test('drops legacy address-keyed pairing entries on load', () async {
      SharedPreferences.setMockInitialValues({
        'lan_pairing_self_token': 'self-A',
        'lan_pairing_peer_tokens': '{"10.0.0.5:54321":"self-A","B":"token-B"}',
        'lan_pairing_edges':
            '[{"a":"10.0.0.5:54321","aToken":"self-A","b":"B","bToken":"token-B"},'
            '{"a":"A","aToken":"self-A","b":"B","bToken":"token-B"}]',
      });
      final pairing = PairingService();
      await pairing.load();
      await pairing.configureLocalId('A');

      expect(pairing.expectedTokenFor('10.0.0.5:54321'), isNull);
      expect(pairing.expectedTokenFor('B'), 'token-B');
      expect(pairing.rosterEdges, hasLength(1));

      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString('lan_pairing_peer_tokens'),
        isNot(contains('10.0.0.5')),
      );
      expect(prefs.getString('lan_pairing_edges'), isNot(contains('10.0.0.5')));
    });
  });

  test('encodes and decodes private topology messages', () {
    final roster = RosterMessage(
      edges: const [
        {'a': 'A', 'aToken': 'token-A', 'b': 'B', 'bToken': 'token-B'},
      ],
    );
    final (decodedRoster, _) = SyncProtocol.tryDecode(
      SyncProtocol.encode(roster),
    );
    expect(decodedRoster, isA<RosterMessage>());
    expect((decodedRoster! as RosterMessage).edges.single['b'], 'B');

    final revoke = RevokeMessage(a: 'A', b: 'B');
    final (decodedRevoke, _) = SyncProtocol.tryDecode(
      SyncProtocol.encode(revoke),
    );
    expect(decodedRevoke, isA<RevokeMessage>());
    expect((decodedRevoke! as RevokeMessage).a, 'A');
  });
}
