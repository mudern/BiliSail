import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../../core/presentation/television_scope.dart';
import '../../../shared/ui/app_dialog.dart';
import '../../../shared/ui/app_notice.dart';
import '../../../shared/ui/television_form_field.dart';
import '../application/sync_room_controller.dart';
import '../domain/sync_room.dart';

/// Opens the watch-together dialog for [controller]. Resolves when it closes.
///
/// [onOpenVideo] is used when the user opens the shared video while no
/// playback page is attached, such as when the room was opened from the
/// account menu.
Future<void> showSyncRoomDialog(
  BuildContext context,
  SyncRoomController controller, {
  SyncOpenVideo? onOpenVideo,
}) => showAppDialog<void>(
  context: context,
  builder: (context) =>
      SyncRoomDialog(controller: controller, onOpenVideo: onOpenVideo),
);

/// Watch-together room: join or create one, then see and drive it.
///
/// One widget for phones and television. Text entry goes through
/// [adaptiveTextFormField], which is a plain field on a touch screen and a
/// D-pad editor on television; the first actionable control takes focus when
/// the dialog opens so the remote never starts on decoration.
class SyncRoomDialog extends StatefulWidget {
  const SyncRoomDialog({super.key, required this.controller, this.onOpenVideo});

  final SyncRoomController controller;
  final SyncOpenVideo? onOpenVideo;

  @override
  State<SyncRoomDialog> createState() => _SyncRoomDialogState();
}

class _SyncRoomDialogState extends State<SyncRoomDialog> {
  final _server = TextEditingController();
  final _invite = TextEditingController();
  final _closeFocus = FocusNode(debugLabel: 'sync-room-close');
  bool _focusRequested = false;

  @override
  void initState() {
    super.initState();
    final last = widget.controller.environment.lastServer;
    if (last != null) _server.text = last.toString();
    widget.controller.addListener(_changed);
    // Whether joining makes sense depends on what has been typed, so the
    // form has to be built again on every edit, not only when the room
    // changes.
    _server.addListener(_changed);
    _invite.addListener(_changed);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _server.removeListener(_changed);
    _invite.removeListener(_changed);
    _server.dispose();
    _invite.dispose();
    _closeFocus.dispose();
    super.dispose();
  }

  /// Hands focus to the first actionable control once the dialog is on
  /// screen. `autofocus` alone is not enough: a dialog route is built above
  /// the scope that marks television, so this is asked for explicitly and only
  /// on television, once the route is actually the current one.
  void _focusFirstControl(BuildContext context) {
    if (_focusRequested || !TelevisionScope.active(context)) return;
    if (ModalRoute.isCurrentOf(context) == false) return;
    _focusRequested = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _closeFocus.canRequestFocus) {
        _closeFocus.requestFocus();
      }
    });
  }

  Future<void> _copy(String text, String done) async {
    var message = done;
    try {
      await Clipboard.setData(ClipboardData(text: text))
          .timeout(const Duration(seconds: 3));
    } on PlatformException {
      message = '复制失败，请重试';
    } on MissingPluginException {
      message = '复制失败，请重试';
    } on TimeoutException {
      message = '复制失败，请重试';
    }
    if (mounted) showAppNotice(context, message);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      _focusFirstControl(context);
      final state = widget.controller.state;
      return Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480, maxHeight: 560),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _header(context, state),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                  child: state.isJoined
                      ? _room(context, state)
                      : _joinForm(context, state),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );

  Widget _header(BuildContext context, SyncRoomState state) {
    final colors = Theme.of(context).colorScheme;
    final connecting = state.phase == SyncRoomPhase.connecting;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.groups_rounded, color: colors.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  '一起看',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              IconButton(
                tooltip: '关闭',
                focusNode: _closeFocus,
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          if (connecting) const LinearProgressIndicator(minHeight: 2),
        ],
      ),
    );
  }

  /// Server address and invite, or a single button to create a room.
  Widget _joinForm(BuildContext context, SyncRoomState state) {
    final busy = state.phase == SyncRoomPhase.connecting;
    final colors = Theme.of(context).colorScheme;
    final invite = _invite.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '与其他设备使用同一个 Bili-SyncPlay 服务器地址。',
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        adaptiveTextFormField(
          context,
          controller: _server,
          enabled: !busy,
          televisionLabel: '服务器地址',
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: '服务器地址',
            hintText: 'wss://example.com',
            helperText: 'ws:// 仅限本机地址，其余请用 wss://',
            helperMaxLines: 2,
          ),
        ),
        const SizedBox(height: 12),
        adaptiveTextFormField(
          context,
          controller: _invite,
          enabled: !busy,
          televisionLabel: '房间邀请码',
          keyboardType: TextInputType.visiblePassword,
          textInputAction: TextInputAction.done,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: '房间邀请码',
            hintText: '房间码:加入令牌（创建房间可留空）',
          ),
          // Read the field when the key is pressed: a value captured while
          // building would still be empty and create a room instead.
          onFieldSubmitted: (_) =>
              _submit(state, join: _invite.text.trim().isNotEmpty),
        ),
        const SizedBox(height: 12),
        if (state.error case final error?) ...[
          Text(_errorText(error), style: TextStyle(color: colors.error)),
          const SizedBox(height: 12),
        ],
        OverflowBar(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: busy ? null : () => _submit(state, join: false),
              child: const Text('创建房间'),
            ),
            OutlinedButton(
              onPressed: busy || invite.isEmpty
                  ? null
                  : () => _submit(state, join: true),
              child: const Text('加入房间'),
            ),
          ],
        ),
      ],
    );
  }

  /// Room code, members, the shared video and what can be done about it.
  Widget _room(BuildContext context, SyncRoomState state) {
    final colors = Theme.of(context).colorScheme;
    final invite = state.invite ?? '';
    final shared = state.shared;
    final onShared = widget.controller.followsShared;
    // Sharing into an empty room is the main case, and sharing a different
    // video while one is already shared swaps it. Only sharing the very video
    // the room already shows would change nothing, so that is disabled.
    final canShare = widget.controller.currentVideo != null && !onShared;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '房间 ${state.roomCode} · ${state.memberCount} 人在线',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(
          state.sharedTitle ?? '房间还没有共享视频',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (state.sharedTitle != null && shared == null)
          Text(
            '当前共享的页面类型无法在此同步播放',
            style: TextStyle(color: colors.onSurfaceVariant),
          ),
        if (state.error case final error?) ...[
          const SizedBox(height: 8),
          Text(_errorText(error), style: TextStyle(color: colors.error)),
        ],
        const SizedBox(height: 12),
        Text('在线成员', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 4),
        for (final member in state.members)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Row(
              children: [
                Icon(
                  member.id == state.self
                      ? Icons.person_rounded
                      : Icons.person_outline_rounded,
                  size: 18,
                  color: colors.onSurfaceVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    member.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (member.id == state.self)
                  Text('我', style: TextStyle(color: colors.onSurfaceVariant)),
              ],
            ),
          ),
        const SizedBox(height: 16),
        OverflowBar(
          spacing: 8,
          children: [
            if (invite.isNotEmpty)
              OutlinedButton(
                onPressed: () => unawaited(_copy(invite, '邀请码已复制')),
                child: const Text('复制邀请码'),
              ),
            if (shared != null && !onShared)
              FilledButton(
                onPressed: () {
                  Navigator.pop(context);
                  widget.controller.openShared(fallback: widget.onOpenVideo);
                },
                child: const Text('打开共享视频'),
              ),
            FilledButton(
              onPressed: canShare ? widget.controller.shareCurrent : null,
              child: const Text('同步当前视频'),
            ),
            OutlinedButton(
              onPressed: () => unawaited(widget.controller.leave()),
              child: const Text('退出房间'),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _submit(SyncRoomState state, {required bool join}) async {
    if (state.phase == SyncRoomPhase.connecting) return;
    if (TelevisionScope.active(context)) {
      _closeFocus.requestFocus();
    } else {
      FocusScope.of(context).unfocus();
    }
    if (join) {
      await widget.controller.joinRoom(_server.text, _invite.text);
    } else {
      await widget.controller.createRoom(_server.text);
    }
  }

  static String _errorText(SyncRoomError error) => switch (error) {
    SyncRoomError.invalidServer => '请输入有效的 ws:// 或 wss:// 服务器地址',
    SyncRoomError.insecureServer => 'ws:// 只能连接本机地址，其他服务器请用 wss://',
    SyncRoomError.invalidInvite => '邀请码无效，格式为「房间码:加入令牌」',
    SyncRoomError.originNotAllowed => '服务器未允许 BiliSail 接入，需在服务端放行本应用',
    SyncRoomError.roomNotFound => '房间不存在或已失效',
    SyncRoomError.joinTokenInvalid => '加入令牌无效',
    SyncRoomError.disconnected => '连接已中断或超时，请重试',
  };
}
