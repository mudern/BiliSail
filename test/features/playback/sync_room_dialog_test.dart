import 'package:bilisail/features/playback/application/sync_room_controller.dart';
import 'package:bilisail/features/playback/data/io_sync_room_transport.dart';
import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:bilisail/features/playback/presentation/sync_room_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/sync_room_fakes.dart';
import '../../support/television_test_host.dart';

const _server = 'wss://sync.example.com';

/// A valid invite: room code, a colon, then the join token.
const _invite = 'ABC123:tokentokentokentokentokentok';

/// The first room state once a member is in.
const _state =
    '{"type":"room:state","payload":{"roomCode":"ABC123",'
    '"members":[{"id":"me","name":"BiliSail"},{"id":"peer","name":"Browser"}],'
    '"sharedVideo":null,"playback":null}}';

/// A room state where someone else shared a video.
const _sharedState =
    '{"type":"room:state","payload":{"roomCode":"ABC123",'
    '"members":[{"id":"me","name":"BiliSail"},{"id":"peer","name":"Browser"}],'
    '"sharedVideo":{"url":"https://www.bilibili.com/video/BV1ab411c7mD",'
    '"title":"共享视频"},"playback":null}}';

/// The server's answer to a create, then the first room state.
const _joined = [
  '{"type":"room:created","payload":{"roomCode":"ABC123",'
      '"memberId":"me","memberToken":"tokentokentokentokentokentok",'
      '"joinToken":"joinjoinjoinjoinjoinjoinjo"}}',
  _state,
];

/// The server's answer to a join, then the first room state.
const _joinedByInvite = [
  '{"type":"room:joined","payload":{"roomCode":"ABC123",'
      '"memberId":"me","memberToken":"tokentokentokentokentokentok"}}',
  _state,
];

/// A description of the control that holds focus.
///
/// A button's focus node sits inside the button, so its label is found among
/// the node's descendants, never its ancestors.
String? _focusedLabel() {
  final node = FocusManager.instance.primaryFocus;
  final context = node?.context;
  if (context == null) return null;
  final label = node?.debugLabel;
  if (label != null) return label;
  String? found;
  void visit(Element element) {
    final widget = element.widget;
    if (found == null && widget is Text && widget.data != null) {
      found = widget.data;
    }
    if (found == null && widget is IconButton) found = widget.tooltip;
    if (found == null) element.visitChildren(visit);
  }

  context.visitChildElements(visit);
  // The button itself is the node's own widget: its text is a child.
  return found ?? context.widget.runtimeType.toString();
}

void main() {
  late FakeSyncSession session;
  late FakeSyncTransport transport;
  late FakeSyncConnection connection;
  late SyncRoomController controller;

  setUp(() {
    session = FakeSyncSession();
    transport = FakeSyncTransport();
    connection = FakeSyncConnection();
    transport.next = connection;
    controller = SyncRoomController(environment: FakeSyncEnvironment(transport))
      ..attach(
        SyncRoomPage(session: session, isLive: () => true, openVideo: (_) {}),
      );
  });

  // `tearDown` runs after the framework checks for pending timers, so each
  // test closes the room itself. This is only a safety net for failures.
  tearDown(() => controller.dispose());

  /// Opens the dialog the way the player does: as a route pushed from a page.
  Future<void> mount(
    WidgetTester tester, {
    required bool television,
    SyncOpenVideo? onOpenVideo,
  }) async {
    await tester.pumpWidget(
      withTelevisionScope(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () => showSyncRoomDialog(
                    context,
                    controller,
                    onOpenVideo: onOpenVideo,
                  ),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
        enabled: television,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('一起看'), findsOneWidget);
  }

  /// Creates a room from the touch layout and waits until it is joined.
  Future<void> createRoom(WidgetTester tester) async {
    await tester.enterText(find.byType(TextFormField).first, _server);
    await tester.tap(find.text('创建房间'));
    await tester.pump();
    for (final frame in _joined) {
      connection.receive(frame);
    }
    await tester.pumpAndSettle();
    expect(controller.state.phase, SyncRoomPhase.joined);
  }

  /// Removes the dialog and stops the room, so no timer outlives the test.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pumpAndSettle();
  }

  testWidgets('creates a room from the server address and shows it', (
    tester,
  ) async {
    await mount(tester, television: false);
    expect(find.text('创建房间'), findsOneWidget);
    expect(find.text('加入房间'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField).first, _server);
    await tester.tap(find.text('创建房间'));
    await tester.pump();
    expect(transport.connects.single.toString(), _server);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    for (final frame in _joined) {
      connection.receive(frame);
    }
    await tester.pumpAndSettle();
    expect(find.text('房间 ABC123 · 2 人在线'), findsOneWidget);
    expect(find.text('BiliSail'), findsOneWidget);
    expect(find.text('Browser'), findsOneWidget);
    expect(find.text('房间还没有共享视频'), findsOneWidget);
    expect(find.text('复制邀请码'), findsOneWidget);
    expect(find.text('退出房间'), findsOneWidget);
    await close(tester);
  });

  testWidgets('shows why a server address was refused', (tester) async {
    await mount(tester, television: false);
    await tester.enterText(find.byType(TextFormField).first, 'https://x.com');
    await tester.tap(find.text('创建房间'));
    await tester.pumpAndSettle();
    expect(find.text('请输入有效的 ws:// 或 wss:// 服务器地址'), findsOneWidget);
    expect(transport.connects, isEmpty);
    await close(tester);
  });

  testWidgets('refuses a plaintext address that is not on this device', (
    tester,
  ) async {
    await mount(tester, television: false);
    transport.allowRule = const IoSyncRoomTransport().allows;
    await tester.enterText(
      find.byType(TextFormField).first,
      'ws://192.168.1.9:8787',
    );
    await tester.tap(find.text('创建房间'));
    await tester.pumpAndSettle();
    expect(find.text('ws:// 只能连接本机地址，其他服务器请用 wss://'), findsOneWidget);
    expect(transport.connects, isEmpty);
    await close(tester);
  });

  testWidgets('leaving the room returns to the join form', (tester) async {
    await mount(tester, television: false);
    await createRoom(tester);
    await tester.tap(find.text('退出房间'));
    await tester.pumpAndSettle();
    expect(find.text('创建房间'), findsOneWidget);
    expect(connection.sent.last, 'room:leave');
    // The server is remembered, so the form comes back prefilled.
    expect(
      tester
          .widget<TextFormField>(find.byType(TextFormField).first)
          .controller!
          .text,
      _server,
    );
    await close(tester);
  });

  testWidgets('shares the video being played', (tester) async {
    await mount(tester, television: false);
    await createRoom(tester);
    await tester.tap(find.text('同步当前视频'));
    await tester.pumpAndSettle();
    expect(connection.sent.last, 'video:share');
    await close(tester);
  });

  testWidgets('opens a shared video through the fallback without a page', (
    tester,
  ) async {
    controller.dispose();
    controller = SyncRoomController(
      environment: FakeSyncEnvironment(transport),
    );
    final opened = <SyncVideoRef>[];
    await mount(tester, television: false, onOpenVideo: opened.add);
    await createRoom(tester);
    connection.receive(_sharedState);
    await tester.pumpAndSettle();
    expect(find.text('共享视频'), findsOneWidget);
    await tester.tap(find.text('打开共享视频'));
    await tester.pumpAndSettle();
    expect(opened.single.bvid, 'BV1ab411c7mD');
    expect(find.text('一起看'), findsNothing);
    await close(tester);
  });

  // The join button follows what has been typed, so the form has to be built
  // again on every edit. Without that it stayed disabled for good, which left
  // joining another member's room impossible.
  group('joining by invite', () {
    OutlinedButton joinButton(WidgetTester tester) => tester
        .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '加入房间'));

    testWidgets('typing an invite unlocks join, which joins that room', (
      tester,
    ) async {
      await mount(tester, television: false);
      expect(joinButton(tester).onPressed, isNull);
      await tester.enterText(find.byType(TextFormField).first, _server);
      await tester.enterText(find.byType(TextFormField).last, _invite);
      await tester.pump();
      expect(joinButton(tester).onPressed, isNotNull);
      await tester.tap(find.text('加入房间'));
      await tester.pump();
      expect(transport.connects.single.toString(), _server);
      expect(connection.sent.first, 'room:join');
      expect(connection.payloads.first['roomCode'], 'ABC123');
      expect(
        connection.payloads.first['joinToken'],
        'tokentokentokentokentokentok',
      );
      for (final frame in _joinedByInvite) {
        connection.receive(frame);
      }
      await tester.pumpAndSettle();
      expect(find.text('房间 ABC123 · 2 人在线'), findsOneWidget);
      expect(find.text('Browser'), findsOneWidget);
      await close(tester);
    });

    testWidgets('clearing the invite locks join again', (tester) async {
      await mount(tester, television: false);
      await tester.enterText(find.byType(TextFormField).last, _invite);
      await tester.pump();
      expect(joinButton(tester).onPressed, isNotNull);
      await tester.enterText(find.byType(TextFormField).last, '  ');
      await tester.pump();
      expect(joinButton(tester).onPressed, isNull);
      await close(tester);
    });

    testWidgets(
      'the keyboard submit on the invite field joins, never creates',
      (tester) async {
        await mount(tester, television: false);
        await tester.enterText(find.byType(TextFormField).first, _server);
        await tester.enterText(find.byType(TextFormField).last, _invite);
        await tester.pump();
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(connection.sent.first, 'room:join');
        expect(connection.sent, isNot(contains('room:create')));
        await close(tester);
      },
    );

    testWidgets('on television an invite typed in the editor unlocks join', (
      tester,
    ) async {
      // With a system input method the editor takes typed text; without one
      // it offers its own on-screen keyboard.
      const ime = MethodChannel('dev.bilisail.bilisail/text_input');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(ime, (call) async => true);
      addTearDown(() => messenger.setMockMethodCallHandler(ime, null));
      await mount(tester, television: true);
      // Each entry opens the editor on confirm and takes the saved text back.
      Future<void> typeIntoEntry(String text) async {
        await pressRemote(tester);
        expect(find.byType(TextField), findsOneWidget);
        tester.testTextInput.enterText(text);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
      }

      // From the close button: the address entry, then the invite entry. Both
      // carry the same focus label, so what they accept below tells them apart.
      final down = LogicalKeyboardKey.arrowDown;
      await pressRemote(tester, down);
      await typeIntoEntry(_server);
      expect(joinButton(tester).onPressed, isNull);
      await pressRemote(tester, down);
      await typeIntoEntry(_invite);
      expect(joinButton(tester).onPressed, isNotNull);
      // Walk on with the remote to the join button and press it.
      var reached = false;
      for (var step = 0; step < 8 && !reached; step++) {
        await pressRemote(tester, down);
        reached = _focusedLabel() == '加入房间';
      }
      expect(reached, isTrue);
      await pressRemote(tester);
      await tester.pump();
      expect(transport.connects.single.toString(), _server);
      expect(connection.sent.first, 'room:join');
      expect(
        connection.payloads.first['joinToken'],
        'tokentokentokentokentokentok',
      );
      await close(tester);
    });
  });

  testWidgets('on television the close button takes focus and Back closes', (
    tester,
  ) async {
    await mount(tester, television: true);
    // On television the address is edited through the D-pad editor, so the
    // touch form fields are absent.
    expect(find.byType(TextFormField), findsNothing);
    // The dialog route is built above the scope that marks television, so
    // autofocus alone would leave the remote with nothing focused.
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'sync-room-close');
    await remoteBack(tester);
    await tester.pumpAndSettle();
    expect(find.text('创建房间'), findsNothing);
    await close(tester);
  });

  testWidgets('on television the D-pad reaches and presses the create button', (
    tester,
  ) async {
    await mount(tester, television: true);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'sync-room-close');
    // Walk down with the remote until the create button is focused. The two
    // D-pad editors sit in between.
    var reached = false;
    for (var step = 0; step < 8 && !reached; step++) {
      await pressRemote(tester, LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      reached = _focusedLabel() == '创建房间';
    }
    expect(reached, isTrue, reason: 'create button should be reachable');
    await pressRemote(tester);
    await tester.pumpAndSettle();
    // No server was entered, so the form explains that instead of dialing out.
    expect(transport.connects, isEmpty);
    expect(find.text('请输入有效的 ws:// 或 wss:// 服务器地址'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the tree can go away while a room is still joined', (
    tester,
  ) async {
    await mount(tester, television: false);
    await createRoom(tester);
    await close(tester);
    expect(tester.takeException(), isNull);
  });
}
