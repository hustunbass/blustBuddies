import 'dart:async';

import 'package:blast_buddies/core/audio/audio_service.dart';
import 'package:blast_buddies/core/rank/rank.dart';
import 'package:blast_buddies/core/settings/stats.dart';
import 'package:blast_buddies/core/ui/toast.dart';
import 'package:blast_buddies/features/game/logic/game_world.dart';
import 'package:blast_buddies/features/menu/achievement_toast.dart';
import 'package:blast_buddies/features/rank/league_badge.dart';
import 'package:blast_buddies/features/game/ui/blast_game.dart';
import 'package:blast_buddies/features/game/ui/game_stage.dart';
import 'package:blast_buddies/l10n/app_localizations.dart';
import 'package:blast_buddies/net/online_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum _Overlay { none, menu, finished }

/// Plays an [OnlineMatch]: input goes to the server, the world mirrors it.
/// The match cannot be paused; the menu only offers to leave.
class OnlineGameView extends ConsumerStatefulWidget {
  /// Creates the view.
  const OnlineGameView({super.key, required this.client, required this.match});

  /// Connection.
  final OnlineClient client;

  /// Match to show.
  final OnlineMatch match;

  @override
  ConsumerState<OnlineGameView> createState() => _OnlineGameViewState();
}

class _OnlineGameViewState extends ConsumerState<OnlineGameView> {
  BlastGame? _game;
  late final AudioService _audio;
  final ValueNotifier<_Overlay> _overlay = ValueNotifier(_Overlay.none);
  final Map<String, int> _delta = {};
  StreamSubscription<int>? _left;
  StreamSubscription<(int, bool)>? _away;
  final ValueNotifier<int> _pingMs = ValueNotifier(0);
  Timer? _pingTimer;

  @override
  void initState() {
    super.initState();
    _pingMs.value = (widget.client.rtt * 1000).round();
    _pingTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _pingMs.value = (widget.client.rtt * 1000).round();
    });
    _audio = ref.read(audioProvider);
    _audio.startMusic();
    _left = widget.match.leftSlots.listen((slot) {
      if (!mounted || slot == widget.match.localId || slot >= widget.match.names.length) return;
      final l = AppLocalizations.of(context);
      showToast(l.playerLeftMatch(widget.match.names[slot]), kind: ToastKind.info);
    });
    _away = widget.match.awaySlots.listen((e) {
      final (slot, away) = e;
      if (!mounted || slot == widget.match.localId || slot >= widget.match.names.length) return;
      final l = AppLocalizations.of(context);
      final name = widget.match.names[slot];
      showToast(away ? l.playerAway(name) : l.playerBack(name), kind: ToastKind.info);
    });
  }

  void _bump(String k) => _delta[k] = (_delta[k] ?? 0) + 1;

  void _onEvent(GameEvent e) {
    _audio.onGameEvent(e);
    final me = widget.match.localId;
    switch (e.type) {
      case GameEventType.bombPlaced when e.id == me:
        _bump('bombs');
      case GameEventType.blockDestroyed when e.id == me:
        _bump('blocks');
      default:
        break;
    }
  }

  Future<void> _flushStats() async {
    if (_delta.isEmpty) return;
    final delta = Map<String, int>.of(_delta);
    _delta.clear();
    final fresh = await ref.read(statsProvider.notifier).add(delta);
    if (!mounted) return;
    toastAchievements(AppLocalizations.of(context), fresh);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _game ??= BlastGame(
      sim: widget.match.world,
      humans: 1,
      remote: widget.match,
      onEvent: _onEvent,
      onFinished: (_) {
        final w = widget.match.world;
        final me = widget.match.localId;
        _bump('games');
        _bump('onlineGames');
        if (w.winnerTeam != null && me < w.players.length && w.winnerTeam == w.players[me].teamId) {
          _bump('onlineWins');
        }
        _flushStats();
        Future<void>.delayed(const Duration(milliseconds: 900), () {
        if (!mounted) return;
        _audio.stopMusic();
        _overlay.value = _Overlay.finished;
      });
      },
      reducedMotion: MediaQuery.of(context).disableAnimations,
    )..painter.warning = AppLocalizations.of(context).arenaClosing;
  }

  @override
  void dispose() {
    _pingTimer?.cancel();
    _pingMs.dispose();
    _audio.stopMusic();
    unawaited(_left?.cancel());
    unawaited(_away?.cancel());
    _overlay.dispose();
    super.dispose();
  }

  String _resultTitle(AppLocalizations l) {
    final w = widget.match.world;
    final team = w.winnerTeam;
    if (team == null) return l.draw;
    if (w.teams) return l.teamWins(team + 1);
    return l.nameWins(widget.match.names[w.winnerId!]);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final game = _game!;
    final match = widget.match;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _overlay.value == _Overlay.none) _overlay.value = _Overlay.menu;
      },
      child: Scaffold(
        body: SafeArea(
          child: Stack(
            children: [
              GameStage(
                game: game,
                battle: true,
                names: match.names,
                teams: match.world.teams,
                onPause: () => _overlay.value = _Overlay.menu,
              ),
              Positioned(
                top: 2,
                right: 6,
                child: IgnorePointer(
                  child: ValueListenableBuilder<int>(
                    valueListenable: _pingMs,
                    builder: (_, ms, _) => Text(
                      '$ms ms',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: ms < 80
                            ? Colors.greenAccent
                            : ms < 150
                                ? Colors.amberAccent
                                : Colors.redAccent,
                        shadows: const [Shadow(blurRadius: 2, color: Colors.black87)],
                      ),
                    ),
                  ),
                ),
              ),
              ValueListenableBuilder<_Overlay>(
                valueListenable: _overlay,
                builder: (_, o, _) {
                  if (match.disconnected && widget.client.reconnecting) {
                    return ResultPanel(
                      title: l.reconnecting,
                      actions: [
                        FilledButton.tonal(
                          onPressed: () async {
                            await widget.client.disconnect();
                            widget.client.closeMatch();
                          },
                          child: Text(l.leaveMatch),
                        ),
                      ],
                    );
                  }
                  if (match.disconnected) {
                    return ResultPanel(
                      title: l.connectionLost,
                      actions: [FilledButton(onPressed: widget.client.closeMatch, child: Text(l.back))],
                    );
                  }
                  return switch (o) {
                    _Overlay.none => const SizedBox.shrink(),
                    _Overlay.menu => ResultPanel(
                        title: l.leaveMatchQuestion,
                        actions: [
                          FilledButton(
                            onPressed: () => _overlay.value = _Overlay.none,
                            child: Text(l.resume),
                          ),
                          FilledButton.tonal(onPressed: widget.client.leaveRoom, child: Text(l.leaveMatch)),
                        ],
                      ),
                    _Overlay.finished when widget.client.rankResult != null => ResultPanel(
                        title: switch (widget.client.rankResult!.outcome) {
                          Outcome.win => l.rankedResultWin,
                          Outcome.loss => l.rankedResultLoss,
                          Outcome.draw => l.rankedResultDraw,
                        },
                        header: RankChangeView(result: widget.client.rankResult!),
                        actions: [
                          // No rematch in ranked: the room is gone.
                          FilledButton(onPressed: widget.client.leaveRoom, child: Text(l.continueLabel)),
                        ],
                      ),
                    _Overlay.finished => ResultPanel(
                        title: _resultTitle(l),
                        actions: [
                          FilledButton(
                            onPressed: () {
                              widget.client
                                ..closeMatch()
                                ..setReady(true);
                            },
                            child: Text(l.rematch),
                          ),
                          FilledButton.tonal(onPressed: widget.client.closeMatch, child: Text(l.backToRoom)),
                          FilledButton.tonal(onPressed: widget.client.leaveRoom, child: Text(l.leaveRoom)),
                        ],
                      ),
                  };
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
