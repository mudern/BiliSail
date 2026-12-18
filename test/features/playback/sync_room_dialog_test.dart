import 'package:bilisail/features/playback/application/sync_room_controller.dart';
import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/presentation/sync_room_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/sync_room_fakes.dart';
import '../../support/television_test_host.dart';

const _server = 'wss://sync.example.com';

/// The server's answer to a create or join, then the first room state.
const _joined = [
  '{"type":"room:created","payload":{"roomCode":"ABC123",'
      '"memberId":"me","memberToken":"tokentokentokentokentokentok",'
      '"joinToken":"joinjoinjoinjoinjoinjoinjo"}}',
  '{"type":"room:state","payload":{"roomCode":"ABC123",'
      '"members":[{"id":"me","name":"BiliSail"},{"id":"peer","name":"Browser"}],'
      '"sharedVideo":null,"playback":null}}',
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
    controller = SyncRoomController(
      environment: FakeSyncEnvironment(transport),
      session: session,
      isCurrent: () => true,
      openVideo: (_) {},
    );
  });

  // `tearDown` runs after the framework checks for pending timers, so each
  // test closes the room itself. This is only a safety net for failures.
  tearDown(() => controller.dispose());

  /// Opens the dialog the way the player does: as a route pushed from a page.
  Future<void> mount(WidgetTester tester, {required bool television}) async {
    await tester.pumpWidget(
      withTelevisionScope(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: TextButton(
                  onPressed: () => showSyncRoomDialog(context, controller),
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
