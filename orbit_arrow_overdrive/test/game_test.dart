import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;
// Retain compatibility with Flutter versions before Material's package split.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:orbit_arrow_overdrive/main.dart';

void advance(OrbitGame game, double seconds, {int fps = 60, double from = 0}) {
  game.tick(Duration(microseconds: (from * 1000000).round()));
  for (var i = 1; i <= (seconds * fps).round(); i++) {
    game.tick(Duration(microseconds: ((from + i / fps) * 1000000).round()));
  }
}

Future<Profile> profile() async {
  final p = Profile();
  await p.load();
  p.haptics = false;
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test('250 finite stage blueprints and all final-boss hazards', () {
    for (var n = 1; n <= 250; n++) {
      final s = Stage(n);
      expect(s.world, (n - 1) ~/ 50);
      expect(s.speed.isFinite, true);
      expect(s.arrows, inInclusiveRange(6, 13));
    }
    final boss = Stage(250);
    expect([
      boss.counter,
      boss.breath,
      boss.phantom,
      boss.drift,
      boss.overclock,
      boss.boss,
    ], everyElement(true));
    expect(boss.shields, 3);
    expect(Stage(101).phantom, true);
    expect(Stage(151).drift, true);
    expect(Stage(1000000, endless: true).speed, lessThanOrEqualTo(5.3));
  });
  test(
    'campaign stage three completes a full rotation without reversing',
    () async {
      final p = await profile();
      p.unlocked = 3;
      p.gems = 5;
      final game = OrbitGame(p)..startCampaign(3);
      expect(game.level, 3);
      advance(game, 4);
      expect(game.angle, closeTo(wrap(game.stage.speed * 4), .025));
      game.dispose();
      await p.save();
    },
  );

  test(
    'campaign backup merges progress from older saves without a wallet',
    () async {
      final original = await profile();
      original.unlocked = 11;
      original.enteredThrough = 10;
      original.stars = {3: 2, 5: 1, 10: 3};
      original.vip = true;
      final legacy = original.exportCampaign();
      final restored = Profile()..stars[3] = 3;
      expect(await restored.restoreCampaign(legacy), isTrue);
      expect(restored.canSelectStage(11), isTrue);
      expect(restored.canSelectStage(12), isFalse);
      expect(restored.stagePrice(10), 0);
      expect(restored.stars, {3: 3, 5: 1, 10: 3});
      expect(restored.owned, containsAll(['saw', 'chrono']));
      expect(restored.vip, isFalse);
      expect(restored.gems, 0);
      await expectLater(restored.restoreCampaign('{}'), throwsFormatException);
      expect((await profile()).unlocked, 11);
    },
  );

  test(
    'wallet restores the latest balance including a spend to zero',
    () async {
      final original = await profile();
      original.gems = 35;
      await original.save();
      final beforeSpend = original.exportCampaign();
      final wiped = Profile();
      expect(await wiped.restoreCampaign(beforeSpend), isTrue);
      expect(wiped.gems, 35);

      original.gems = 0;
      await original.save();
      final afterSpend = original.exportCampaign();
      expect(await wiped.restoreCampaign(afterSpend), isTrue);
      expect(await wiped.restoreCampaign(beforeSpend), isTrue);
      expect(wiped.gems, 0);
      expect((await profile()).exportCampaign(), afterSpend);
    },
  );

  test('late cloud restore resumes a wiped campaign before play', () async {
    final p = await profile();
    final game = OrbitGame(p);
    addTearDown(game.dispose);
    expect(game.level, 1);

    final backup = Profile()
      ..unlocked = 11
      ..enteredThrough = 10
      ..stars = {10: 3};
    expect(await p.restoreCampaign(backup.exportCampaign()), isTrue);
    expect(game.level, 11);
    expect(p.stars[10], 3);
    expect(p.canSelectStage(11), isTrue);
    expect((await profile()).lastCampaign, 11);
  });

  test('a restored Stage 1 win resumes Stage 2 without gems', () async {
    final p = await profile();
    final game = OrbitGame(p);
    addTearDown(game.dispose);
    final backup = Profile()
      ..unlocked = 2
      ..stars = {1: 3};
    expect(await p.restoreCampaign(backup.exportCampaign()), isTrue);
    expect(p.gems, 0);
    expect(p.stagePrice(2), 0);
    expect(game.level, 2);
  });

  test('motion is consistent at 30/60/120 Hz', () async {
    final p = await profile();
    p.unlocked = 250;
    p.vip = true;
    for (final n in [1, 2, 3, 4, 201, 250]) {
      final angles = <double>[];
      for (final fps in [30, 60, 120]) {
        final game = OrbitGame(p)..startCampaign(n);
        advance(game, 4, fps: fps);
        angles.add(game.angle);
        game.dispose();
      }
      expect(angles[0], closeTo(angles[1], .025));
      expect(angles[1], closeTo(angles[2], .025));
    }
  });
  test(
    'startup selects the highest unlocked stage without spending gems',
    () async {
      final p = await profile();
      p.unlocked = 20;
      p.enteredThrough = 19;
      p.lastCampaign = 18;
      p.gems = 5;
      final game = OrbitGame(p);
      expect(game.level, 20);
      expect(p.gems, 5);
      game.dispose();
    },
  );

  test('stage entry charges once and preserves existing access', () async {
    final p = await profile();
    p.unlocked = 2;
    expect(p.enterStage(3), isFalse);
    expect(p.enterStage(2), isFalse);
    p.gems = 15;
    expect(p.enterStage(2), isTrue);
    expect(p.gems, 10);
    expect(p.enterStage(2), isTrue);
    expect(p.gems, 10);
    await p.save();
    final loaded = await profile();
    expect(loaded.stagePrice(2), 0);
    expect(loaded.lastCampaign, 2);
    p.pack1 = true;
    expect(p.stagePrice(101), 0);
  });

  test('arena free, gem and VIP unlocks apply and persist correctly', () async {
    final p = await profile();
    expect(p.selectArenaTheme(ArenaTheme.tide), isTrue);
    expect(p.selectArenaEffect(ArenaEffect.drift), isTrue);
    expect(p.selectArenaEffect(ArenaEffect.sweep, buy: true), isFalse);
    expect(p.selectArenaTheme(ArenaTheme.nebula, buy: true), isFalse);
    p.gems = 2800;
    expect(p.selectArenaTheme(ArenaTheme.nebula), isFalse);
    expect(p.selectArenaTheme(ArenaTheme.nebula, buy: true), isTrue);
    expect(p.selectArenaEffect(ArenaEffect.comets, buy: true), isTrue);
    expect(p.selectArenaEffect(ArenaEffect.comets, buy: true), isTrue);
    expect(p.gems, 0);
    await p.save();
    final saved = await profile();
    expect(saved.activeArenaTheme, ArenaTheme.nebula);
    expect(saved.activeArenaEffect, ArenaEffect.comets);
    await saved.applyProducts({vipProduct});
    expect(saved.selectArenaEffect(ArenaEffect.sweep), isTrue);
    expect(saved.activeArenaEffect, ArenaEffect.sweep);
    await saved.applyProducts({});
    expect(saved.activeArenaEffect, ArenaEffect.stars);
    expect(saved.ownsArenaEffect(ArenaEffect.comets), isTrue);
  });

  test(
    'two first clears qualify for an ad, while VIP and test skip it',
    () async {
      final p = await profile();
      p.recordCampaignClear(1);
      p.stars[1] = 1;
      p.recordCampaignClear(1);
      expect(p.campaignAdDue, isFalse);
      p.recordCampaignClear(2);
      expect(p.campaignAdDue, isTrue);
      p.applyProducts({vipProduct});
      expect(p.campaignAdDue, isFalse);
      expect(p.enterStage(250), isFalse);
      p.unlocked = 3;
      expect(p.enterStage(3), isTrue);
      expect(p.equipArrow(skins.last), isTrue);
      expect(p.equipWheel(WheelSkin.prism), isTrue);
      expect(p.gems, 0);

      final sandbox = Profile(testEdition: true)..clearsTowardAd = 2;
      expect(sandbox.enterStage(250), isTrue);
      expect(sandbox.equipWheel(WheelSkin.prism), isTrue);
      expect(sandbox.equipArrow(skins.last), isTrue);
      expect(sandbox.campaignAdDue, isFalse);
      expect(sandbox.gems, 0);
      await sandbox.save();
    },
  );

  test('geometry detects crossing pins and wrapped laser arcs', () {
    expect(
      segmentDistance(
        const Offset(0, 0),
        const Offset(10, 0),
        const Offset(5, -5),
        const Offset(5, 5),
      ),
      0,
    );
    expect(
      pointSegment(const Offset(5, 4), Offset.zero, const Offset(10, 0)),
      4,
    );
    expect(
      hitsArc(
        const Offset(0, 80),
        const Offset(0, 120),
        Offset.zero,
        100,
        1.4,
        .4,
      ),
      true,
    );
    expect(
      hitsArc(
        const Offset(0, 80),
        const Offset(0, 120),
        Offset.zero,
        100,
        3,
        .4,
      ),
      false,
    );
    expect(
      hitsArc(
        const Offset(80, 0),
        const Offset(120, 0),
        Offset.zero,
        100,
        tau - .2,
        .4,
      ),
      true,
    );
  });
  test(
    'arrow embeds, awards stars, unlocks stage, saves and freezes on win',
    () async {
      final p = await profile();
      final game = OrbitGame(p);
      game.pins.clear();
      game.remaining = 1;
      game.cooldown = 0;
      game.shoot();
      advance(game, .6);
      expect(game.phase, Phase.won);
      expect(p.unlocked, 2);
      expect(p.stars[1], 3);
      expect(p.gems, greaterThan(0));
      final before = game.angle;
      advance(game, 1, from: .6);
      expect(game.angle, before);
      await p.save();
      final reloaded = await profile();
      expect(reloaded.unlocked, 2);
      expect(reloaded.stars[1], 3);
      game.dispose();
    },
  );
  test(
    'laser shields cause a loss instead of silently allowing an embed',
    () async {
      final game = OrbitGame(await profile());
      game.stage = Stage(4);
      game.pins.clear();
      // Shaft already crossing a shield centered on the lower radial lane.
      game.shieldAngle = math.pi / 2 - .5;
      game.angle = game.shieldAngle;
      game.bolt = Bolt(210, game.center.dy + game.shieldRadius - 2);
      advance(game, .02);
      expect(game.phase, Phase.lost);
      expect(game.failure, contains('shield'));
      game.dispose();
    },
  );
  test('phantom pins stay solid at 12 percent opacity', () async {
    final p = await profile();
    p.vip = true;
    p.unlocked = 250;
    final game = OrbitGame(p)..startCampaign(101);
    game.time = 2;
    game.angle = 0;
    game.pins.clear();
    game.pins.add(Pin(math.pi / 2, skins.first));
    game.bolt = Bolt(game.center.dx, game.center.dy + game.radius + 35);
    expect(game.phantomAlpha, .12);
    advance(game, .02);
    expect(game.phase, Phase.lost);
    game.dispose();
  });
  test('endless advances without modal, retains hearts and charge', () async {
    final game = OrbitGame(await profile())..startEndless();
    game.pins.clear();
    game.remaining = 1;
    game.cooldown = 0;
    game.shoot();
    advance(game, 1.5);
    expect(game.wave, 2);
    expect(game.phase, Phase.playing);
    expect(game.hearts, 3);
    expect(game.profile.bestWave, 2);
    game.dispose();
  });
  test(
    'three crashes end survival; one earned continue restores 3 hearts',
    () async {
      final game = OrbitGame(await profile())..startEndless();
      for (var i = 0; i < 3; i++) {
        game.stage = Stage(1);
        game.angle = 0;
        game.pins.clear();
        game.freeze = 0;
        game.pins.add(Pin(math.pi / 2, skins.first));
        game.bolt = Bolt(210, game.center.dy + game.radius + 35);
        game.resetClock();
        advance(game, .02);
        expect(game.hearts, 2 - i);
      }
      expect(game.phase, Phase.lost);
      game.continueEndless();
      expect(game.hearts, 3);
      expect(game.continued, true);
      expect(game.phase, Phase.playing);
      game.phase = Phase.lost;
      game.hearts = 0;
      game.continueEndless();
      expect(game.hearts, 0);
      game.dispose();
    },
  );
  test('rapid shots trigger fever; world slows and fever pays twice', () async {
    final game = OrbitGame(await profile());
    for (var i = 0; i < 5; i++) {
      game.cooldown = 0;
      game.bolt = null;
      game.shoot();
      game.clock += .4;
    }
    expect(game.fever, greaterThan(0));
    game.pins.clear();
    game.bolt = null;
    game.cooldown = 0;
    game.remaining = 1;
    game.shoot();
    game.resetClock();
    advance(game, 1);
    expect(game.phase, Phase.won);
    expect(game.reward, 30);
    expect(game.profile.gems, greaterThanOrEqualTo(30));
    game.dispose();
  });
  test('pause and suspension never advance simulation', () async {
    final game = OrbitGame(await profile());
    advance(game, 1);
    final before = game.angle;
    game.paused = true;
    advance(game, 30, from: 1);
    expect(game.angle, before);
    game.paused = false;
    game.resetClock();
    game.tick(const Duration(hours: 2));
    expect(game.angle, before);
    game.dispose();
  });
  test('progression gates, boss skins and billing defaults', () async {
    final p = await profile();
    final game = OrbitGame(p);
    game.startCampaign(200);
    expect(game.level, 1);
    p.unlocked = 250;
    game.startCampaign(101);
    expect(game.level, 1);
    p.pack1 = true;
    game.startCampaign(101);
    expect(game.level, 101);
    game.startCampaign(5);
    game.pins.clear();
    game.stage = Stage(1);
    game.remaining = 1;
    game.cooldown = 0;
    game.shoot();
    advance(game, .6);
    expect(p.owned, contains('saw'));
    expect(await const CommerceHooks().purchase(vipProduct), false);
    expect(await const CommerceHooks().rewardedContinue(), false);
    game.dispose();
  });
  test(
    'snapshot roundtrip, invalid save recovery and serialized writes',
    () async {
      final p = await profile();
      p.gems = 350;
      p.unlocked = 105;
      p.vip = true;
      p.stars[104] = 2;
      p.owned.add('midas');
      p.equipped = 'midas';
      final first = p.save();
      p.gems = 360;
      final last = p.save();
      await Future.wait([first, last]);
      final saved = await profile();
      expect(saved.gems, 360);
      expect(saved.vip, true);
      expect(saved.ownsArrow(skins.last), isTrue);
      expect(saved.equipped, 'midas');
      expect(saved.stars[104], 2);
      SharedPreferences.setMockInitialValues({Profile.key: '{broken'});
      final broken = await profile();
      expect(broken.unlocked, 1);
      expect(broken.storageError, isNotNull);
      SharedPreferences.setMockInitialValues({
        Profile.key: jsonEncode({
          'unlocked': 9999,
          'gems': -20,
          'owned': ['nonexistent'],
        }),
      });
      final sanitized = await profile();
      expect(sanitized.unlocked, 250);
      expect(sanitized.gems, 0);
      expect(sanitized.owned, {'cyber'});
    },
  );
  test(
    'arrows left counts targets still to hit, including the flying arrow',
    () async {
      final game = OrbitGame(await profile());
      addTearDown(game.dispose);
      game.pins.clear();
      game.cooldown = 0;
      expect(game.arrowsToHit, 6);
      game.shoot();
      expect(game.remaining, 5);
      expect(game.arrowsToHit, 6);
      advance(game, .6);
      expect(game.arrowsToHit, 5);
    },
  );

  testWidgets('splash waits for the saved profile before opening the game', (
    tester,
  ) async {
    final p = Profile();
    final ready = Completer<void>();
    await tester.pumpWidget(OrbitApp(profile: p, startup: ready.future));
    expect(find.byType(OrbitSplash), findsOneWidget);
    expect(find.byType(GameScreen), findsNothing);
    p.unlocked = 3;
    p.enteredThrough = 3;
    p.lastCampaign = 3;
    ready.complete();
    await tester.pump();
    expect(find.byType(GameScreen), findsNothing);
    await tester.pump(const Duration(milliseconds: 1100));
    expect(find.text('OVERDRIVE'), findsNothing);
    expect(find.text('CAMPAIGN MAP'), findsOneWidget);
    expect(find.text('Stages 1–10'), findsOneWidget);
    final locked = find.widgetWithText(OutlinedButton, '4');
    expect(tester.widget<OutlinedButton>(locked).onPressed, isNull);
    await tester.tap(find.byTooltip('Next sector'));
    await tester.pump();
    expect(find.text('Stages 11–20'), findsOneWidget);
    await tester.tap(find.byTooltip('Previous sector'));
    await tester.pump();
    expect(find.text('Stages 1–10'), findsOneWidget);
    expect(find.text('CONTINUE STAGE 3'), findsOneWidget);
    final game = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<OrbitPainter>()
        .single
        .game;
    await tester.pump(const Duration(milliseconds: 500));
    expect(game.angle, 0);
    await tester.tap(find.widgetWithText(OutlinedButton, '3'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(game.angle, greaterThan(0));
    expect(find.text('CONTINUE STAGE 3'), findsNothing);
    game.phase = Phase.won;
    game.updateHud();
    await tester.pump();
    expect(find.text('STAGE CLEARED'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final soundEnabled in [true, false]) {
    testWidgets('splash impact sound respects sound=$soundEnabled', (
      tester,
    ) async {
      const channel = MethodChannel('orbit_arrow/sound');
      final calls = <MethodCall>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final p = Profile()..sound = soundEnabled;
      final startup = Completer<void>();
      await tester.pumpWidget(OrbitApp(profile: p, startup: startup.future));
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        calls.map((call) => call.method),
        soundEnabled ? ['preload'] : isEmpty,
      );
      await tester.pump(const Duration(milliseconds: 100));
      if (soundEnabled) {
        expect(calls.map((call) => call.method), ['preload', 'play']);
        expect(calls.last.arguments, 'hit');
      } else {
        expect(calls, isEmpty);
      }
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(GameScreen), findsNothing);
      expect(
        calls.where((call) => call.method == 'play'),
        hasLength(soundEnabled ? 1 : 0),
      );
      startup.complete();
      await tester.pump();
      expect(find.byType(GameScreen), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });
  }

  test(
    'wheel purchases persist and equipping twice charges only once',
    () async {
      final p = await profile();
      expect(p.equipWheel(WheelSkin.solar), isFalse);
      p.gems = 125;
      expect(p.equipWheel(WheelSkin.solar), isTrue);
      expect(p.gems, 25);
      expect(p.equipWheel(WheelSkin.classic), isTrue);
      expect(p.equipWheel(WheelSkin.solar), isTrue);
      expect(p.gems, 25);
      await p.save();
      final reloaded = await profile();
      expect(reloaded.equippedWheel, WheelSkin.solar);
      expect(reloaded.ownedWheels, {WheelSkin.classic, WheelSkin.solar});
    },
  );

  testWidgets('stage selection shows the due promotion before charging entry', (
    tester,
  ) async {
    final p = Profile()
      ..gems = 10
      ..unlocked = 2
      ..clearsTowardAd = 2;
    await tester.pumpWidget(OrbitApp(profile: p));
    await tester.tap(find.text('STAGES'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(
      find.descendant(of: find.byType(AlertDialog), matching: find.text('2')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('CONTINUE TO STAGE'), findsOneWidget);
    expect(p.gems, 10);
    await tester.tap(find.text('CONTINUE TO STAGE'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('STAGE 002'), findsOneWidget);
    expect(p.gems, 5);
    expect(p.clearsTowardAd, 0);
    await tester.pumpWidget(const SizedBox());
    await p.save();
  });

  testWidgets('cold start highlights Stage 20 and only charges when played', (
    tester,
  ) async {
    final p = Profile()
      ..unlocked = 20
      ..enteredThrough = 19
      ..lastCampaign = 18
      ..gems = 10;
    await tester.pumpWidget(OrbitApp(profile: p));
    expect(find.text('Stages 11–20'), findsOneWidget);
    final play = find.text('CONTINUE STAGE 20 · 5 💎');
    expect(play, findsOneWidget);
    expect(p.gems, 10);
    await tester.tap(play);
    await tester.pump();
    expect(find.text('STAGE 020'), findsOneWidget);
    expect(p.gems, 5);
    expect(p.lastCampaign, 20);
    await tester.pumpWidget(const SizedBox());
    await p.save();
  });

  testWidgets('the fourth same-stage retry opens the ad placement', (
    tester,
  ) async {
    final p = Profile();
    await tester.pumpWidget(OrbitApp(profile: p));
    final game = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<OrbitPainter>()
        .single
        .game;
    for (var retry = 1; retry <= 4; retry++) {
      game.phase = Phase.lost;
      game.updateHud();
      await tester.pump();
      await tester.tap(
        find.text(retry <= 3 ? 'RETRY STAGE' : 'RETRY · AD BREAK'),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      if (retry <= 3) {
        expect(find.text('CONTINUE TO RETRY'), findsNothing);
        expect(game.phase, Phase.playing);
      } else {
        expect(find.text('CONTINUE TO RETRY'), findsOneWidget);
        expect(game.phase, Phase.lost);
        await tester.tap(find.text('CONTINUE TO RETRY'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(game.phase, Phase.playing);
      }
      expect(p.gems, 0);
      expect(game.campaignRetries, retry);
    }
    game.phase = Phase.lost;
    for (var retry = 5; retry <= 16; retry++) {
      game.campaignRetries = retry - 1;
      expect(game.retryAdDue(1), retry % 4 == 0, reason: 'Retry $retry');
    }
    p.vip = true;
    expect(game.retryAdDue(1), isFalse);
    expect(game.startCampaign(2), isFalse);
    p.unlocked = 2;
    expect(game.startCampaign(2), isTrue);
    expect(game.campaignRetries, 0);
    await tester.pumpWidget(const SizedBox());
    await p.save();
  });

  testWidgets('campaign map cannot open during a pending retry ad', (
    tester,
  ) async {
    final p = Profile();
    final ad = Completer<bool>();
    await tester.pumpWidget(
      OrbitApp(
        profile: p,
        commerce: CommerceHooks(campaignAd: () => ad.future),
      ),
    );
    final game = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<OrbitPainter>()
        .single
        .game;
    game.phase = Phase.lost;
    game.campaignRetries = 3;
    game.updateHud();
    await tester.pump();

    await tester.tap(find.text('RETRY · AD BREAK'));
    await tester.tap(find.text('BACK TO MAP'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsNothing);

    ad.complete(true);
    await tester.pump();
    expect(game.phase, Phase.playing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump();
    await tester.tap(find.text('BACK TO MAP'));
    await tester.pump();
    await tester.tap(find.text('ARMORY'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('CLOSE'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AlertDialog), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await p.save();
  });

  for (final callbackBeforeResume in [true, false]) {
    testWidgets(
      'retry wheel rotates after ad, callback before resume=$callbackBeforeResume',
      (tester) async {
        final p = Profile();
        final ad = Completer<bool>();
        await tester.pumpWidget(
          OrbitApp(
            profile: p,
            commerce: CommerceHooks(campaignAd: () => ad.future),
          ),
        );
        await tester.tap(find.text('PLAY STAGE 1'));
        await tester.pump();
        final game = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((paint) => paint.painter)
            .whereType<OrbitPainter>()
            .single
            .game;
        game.phase = Phase.lost;
        game.campaignRetries = 3;
        game.updateHud();
        await tester.pump();
        await tester.tap(find.text('RETRY · AD BREAK'));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        if (callbackBeforeResume) {
          ad.complete(true);
          await tester.pump();
          expect(game.active, isFalse);
          expect(game.angle, 0);
        }
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        if (!callbackBeforeResume) ad.complete(true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        expect(game.phase, Phase.playing);
        expect(game.active, isTrue);
        expect(game.angle, greaterThan(0));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(find.text('PAUSED'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await p.save();
      },
    );
  }

  testWidgets('eighth failure offers a skip that requires an earned reward', (
    tester,
  ) async {
    final p = Profile();
    var earned = false;
    await tester.pumpWidget(
      OrbitApp(
        profile: p,
        commerce: CommerceHooks(rewardedStageSkip: () async => earned),
      ),
    );
    final game = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<OrbitPainter>()
        .single
        .game;
    game.phase = Phase.lost;
    game.campaignRetries = 6;
    game.updateHud();
    await tester.pump();
    final skip = find.text('WATCH AD · SKIP STAGE');
    expect(skip, findsNothing);
    game.campaignRetries = 7;
    game.updateHud();
    await tester.pump();
    expect(find.text('RETRY STAGE'), findsOneWidget);
    await tester.tap(skip);
    await tester.pump();
    expect(game.level, 1);
    expect(p.unlocked, 1);
    earned = true;
    await tester.tap(skip);
    await tester.pump();
    expect(game.level, 2);
    expect(game.phase, Phase.playing);
    expect(p.stars[1], isNull);
    await tester.pumpWidget(const SizedBox());
    await p.save();
  });

  test('stage skips persist for a UTC day and never count as clears', () async {
    final p = await profile();
    p.unlocked = 3;
    p.gems = 20;
    final day = DateTime.utc(2026, 11, 21);
    expect(p.skipStage(2, day), isFalse);
    expect(p.skipStage(3, day), isTrue);
    expect(p.unlocked, 4);
    expect(p.stagePrice(4), 0);
    expect(p.stars[3], isNull);
    expect(p.clearsTowardAd, 0);
    expect(p.gems, 20);
    await p.save();

    final reloaded = await profile();
    expect(reloaded.lastCampaign, 4);
    expect(reloaded.skipStage(4, day), isFalse);
    final nextDay = day.add(const Duration(days: 1));
    expect(reloaded.skipStage(4, nextDay), isTrue);
    expect(
      reloaded.canSkipStage(5, nextDay.add(const Duration(days: 1))),
      isFalse,
    );
  });

  test('reverse wheels complete a full turn before changing direction', () {
    final game = OrbitGame(Profile(testEdition: true))..startCampaign(7);
    addTearDown(game.dispose);
    expect(game.stage.motion, Motion.reverse);
    game.tick(Duration.zero);
    var previous = game.angle;
    var forwardTravel = 0.0;
    var backwardTravel = 0.0;
    for (var frame = 1; frame <= 750; frame++) {
      game.tick(Duration(milliseconds: 10 * frame));
      final travel = angleGap(game.angle, previous);
      previous = game.angle;
      if (travel < 0) {
        backwardTravel -= travel;
      } else if (backwardTravel > 0) {
        break;
      } else {
        forwardTravel += travel;
      }
    }
    expect(forwardTravel, closeTo(tau, .03));
    expect(backwardTravel, closeTo(tau, .03));
  });

  test(
    'VIP equips every cosmetic at zero gems and saves the arena theme',
    () async {
      final p = await profile();
      final nova = skins.firstWhere((skin) => skin.id == 'nova');
      final royal = skins.firstWhere((skin) => skin.id == 'royal');
      p.gems = 3000;
      expect(p.equipArrow(royal), isFalse);
      expect(p.equipArrow(nova), isTrue);
      expect(p.equipWheel(WheelSkin.singularity), isTrue);
      expect(p.gems, 0);
      await p.save();
      final reloaded = await profile();
      expect(reloaded.equipped, nova.id);
      expect(reloaded.equipArrow(nova), isTrue);
      expect(reloaded.equippedWheel, WheelSkin.singularity);
      expect(reloaded.equipWheel(WheelSkin.singularity), isTrue);
      await reloaded.applyProducts({vipProduct});
      expect(reloaded.equipArrow(royal), isTrue);
      for (final arrow in skins) {
        expect(reloaded.equipArrow(arrow), isTrue);
      }
      for (final wheel in WheelSkin.values) {
        expect(reloaded.equipWheel(wheel), isTrue);
      }
      expect(reloaded.gems, 0);
      reloaded.arenaTheme = ArenaTheme.ember;
      reloaded.arenaEffect = ArenaEffect.aurora;
      await reloaded.save();
      final vipReloaded = await profile();
      expect(vipReloaded.activeArenaTheme, ArenaTheme.ember);
      expect(vipReloaded.activeArenaEffect, ArenaEffect.aurora);
      expect(vipReloaded.equippedWheel, WheelSkin.royalOrbit);
      await reloaded.applyProducts({});
      expect(reloaded.equipped, 'cyber');
      expect(reloaded.equippedWheel, WheelSkin.classic);
      expect(reloaded.activeArenaTheme, ArenaTheme.deepSpace);
      expect(reloaded.activeArenaEffect, ArenaEffect.stars);
      expect(reloaded.equipWheel(WheelSkin.royalOrbit), isFalse);
      expect(reloaded.equipWheel(WheelSkin.solar), isFalse);
      await reloaded.save();
    },
  );

  testWidgets('main gem ad rewards only completed ads and caps daily claims', (
    tester,
  ) async {
    final p = Profile();
    var earned = false;
    var requests = 0;
    await tester.pumpWidget(
      OrbitApp(
        profile: p,
        commerce: CommerceHooks(
          rewardedGems: () async {
            requests++;
            return earned;
          },
        ),
      ),
    );
    final button = find.text('WATCH AD · +25 GEMS');
    expect(find.text('10 left today'), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    expect(p.gems, 0);
    earned = true;
    for (var claim = 1; claim <= 10; claim++) {
      await tester.tap(button);
      await tester.pump();
      expect(p.gems, claim * 25);
      expect(find.text('+25'), findsOneWidget);
      expect(find.text('${p.gems} 💎'), findsOneWidget);
    }
    expect(requests, 11);
    expect(button, findsNothing);
    expect(find.text('DAILY GEM LIMIT REACHED'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await p.save();
    final reloaded = await profile();
    expect(reloaded.gems, 250);
    expect(reloaded.gemClaimsLeft(DateTime.now()), 0);
  });

  testWidgets('stage 250 victory offers an optional sequel survey', (
    tester,
  ) async {
    final p = Profile(testEdition: true)
      ..lastCampaign = 250
      ..unlocked = 250;
    await tester.pumpWidget(OrbitApp(profile: p));
    await tester.tap(find.text('CONTINUE STAGE 250'));
    await tester.pump();
    final game = tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<OrbitPainter>()
        .single
        .game;
    game.phase = Phase.won;
    game.updateHud();
    await tester.pump();
    expect(find.text('You cleared all 250 stages.'), findsOneWidget);
    await tester.tap(find.text('GIVE FEEDBACK'));
    await tester.pump(const Duration(milliseconds: 400));
    final submit = find.widgetWithText(FilledButton, 'SHARE FEEDBACK');
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.tap(find.text('Maybe'));
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    await tester.enterText(find.byType(TextField), 'More shield patterns');
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('You cleared all 250 stages.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('VIP Preview grants session perks only in Ads Test', (
    tester,
  ) async {
    final p = Profile();
    await tester.pumpWidget(OrbitApp(profile: p));
    await tester.tap(find.byTooltip('Settings'));
    await tester.pump(const Duration(milliseconds: 400));
    final toggle = find.widgetWithText(SwitchListTile, 'VIP Preview');
    expect(toggle, orbitAdsTestApk ? findsOneWidget : findsNothing);
    if (orbitAdsTestApk) {
      await tester.tap(toggle);
      await tester.pump();
      expect(p.vipPreview, isTrue);
      expect(p.ownsArenaEffect(ArenaEffect.aurora), isTrue);
      expect(p.vip, isFalse);
      expect(p.equipWheel(WheelSkin.royalOrbit), isTrue);
      expect(p.gems, 0);
      await tester.tap(toggle);
      await tester.pump();
      expect(p.fullAccess, isFalse);
      expect(p.ownsArenaEffect(ArenaEffect.aurora), isFalse);
      expect(p.equippedWheel, WheelSkin.classic);
      await p.save();
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('arena fills compact, tall and landscape phone screens', (
    tester,
  ) async {
    final profile = Profile();
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(OrbitApp(profile: profile));
    await tester.tap(find.text('PLAY STAGE 1'));
    await tester.pump();
    final backdrop = find.byKey(const ValueKey('arena-backdrop'));
    final playfield = find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter is OrbitPainter,
    );
    final density = tester.view.devicePixelRatio;
    tester.view.padding = FakeViewPadding(
      top: 32 * density,
      bottom: 24 * density,
    );
    addTearDown(tester.view.resetPadding);
    for (final size in [
      const Size(320, 568),
      const Size(360, 800),
      const Size(430, 932),
      const Size(640, 360),
      const Size(800, 1024),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pump();
      expect(tester.getSize(backdrop), size);
      final board = tester.getRect(playfield);
      expect(board.width / board.height, closeTo(420 / 760, .001));
      final settings = tester.getRect(find.byTooltip('Settings'));
      expect(settings.top, greaterThanOrEqualTo(32));
      expect(settings.size, const Size.square(48));
      expect(tester.takeException(), isNull);
    }
    await tester.binding.setSurfaceSize(const Size(360, 800));
    await tester.pump();
    await tester.tap(find.byTooltip('Settings'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Arena background'), findsOneWidget);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('ARMORY'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('ARROW ARMORY'), findsOneWidget);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('STAGE 001'), findsOneWidget);
    await tester.tap(find.text('STAGE 001'));
    await tester.pump();
    expect(find.text('CAMPAIGN MAP'), findsOneWidget);
    expect(find.text('PAUSED'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test('premium cosmetics charge once for free players and persist', () async {
    final p = await profile();
    final arrow = skins.firstWhere((skin) => skin.id == 'astral');
    const wheel = WheelSkin.astralForge;
    expect(p.equipArrow(arrow), isFalse);
    expect(p.equipWheel(wheel), isFalse);
    p.gems = arrow.price + wheel.price;
    expect(p.equipArrow(arrow), isTrue);
    expect(p.equipWheel(wheel), isTrue);
    expect(p.gems, 0);
    await p.save();
    final reloaded = await profile();
    expect(reloaded.equipped, arrow.id);
    expect(reloaded.equippedWheel, wheel);
    expect(reloaded.equipArrow(arrow), isTrue);
    expect(reloaded.equipWheel(wheel), isTrue);
    expect(reloaded.gems, 0);
    await reloaded.save();
  });

  test('every Hunt puzzle can be cleared with perfect shots', () async {
    final p = Profile()
      ..sound = false
      ..haptics = false;
    final arrow = skins.firstWhere((skin) => skin.id == 'bullseye');
    expect(p.ownsArrow(arrow), isFalse);
    Duration at(int frame) => Duration(microseconds: frame * 12500);
    for (var puzzle = 1; puzzle <= huntPuzzles.length; puzzle++) {
      var game = OrbitGame(p)
        ..startHunt(puzzle)
        ..tick(Duration.zero);
      var frame = 0;
      while (game.phase == Phase.playing) {
        OrbitGame? hit;
        final limit = frame + 3200;
        while (frame < limit && hit == null) {
          if (game.cooldown <= 0 && game.freeze <= 0) {
            final trial = OrbitGame(p)
              ..startHunt(puzzle)
              ..angle = game.angle
              ..clock = game.clock
              ..time = game.time
              ..shieldAngle = game.shieldAngle
              ..reverseTravel = game.reverseTravel
              ..remaining = game.remaining
              ..cooldown = 0
              ..huntHits.addAll(game.huntHits)
              ..tick(at(frame))
              ..shoot();
            var end = frame;
            while (trial.bolt != null) {
              trial.tick(at(++end));
            }
            if (trial.huntHits.length > game.huntHits.length) {
              hit = trial;
              frame = end;
            } else {
              trial.dispose();
            }
          }
          if (hit == null) game.tick(at(++frame));
        }
        expect(
          hit,
          isNotNull,
          reason: 'Hunt $puzzle, targets hit ${game.huntHits.length}',
        );
        game.dispose();
        game = hit!;
      }
      expect(game.rating, 2);
      game.dispose();
    }
    expect(p.gems, 15 * huntPuzzles.length);
    expect(p.clearHunt(1, 1), 0);
    expect(p.huntMedals[1], 2);
    expect(p.equipArrow(arrow), isTrue);
    await p.save();
    final restored = await profile();
    expect(restored.huntMedals.length, 50);
    expect(restored.equipped, 'bullseye');
  });

  testWidgets(
    'Hunt opens from the campaign and VIP shows its own badge and menu',
    (tester) async {
      final p = Profile()..gems = 42;
      await p.applyProducts({vipProduct});
      await tester.pumpWidget(OrbitApp(profile: p));
      expect(find.text('∞ VIP'), findsOneWidget);
      await tester.tap(find.text('HUNT'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('TARGET HUNT'), findsOneWidget);
      for (var page = 1; page <= 4; page++) {
        await tester.tap(find.byTooltip('Next Hunts'));
        await tester.pump();
      }
      expect(find.text('Puzzles 41–50'), findsOneWidget);
      expect(find.text('HUNT 50'), findsOneWidget);
      for (var page = 4; page > 0; page--) {
        await tester.tap(find.byTooltip('Previous Hunts'));
        await tester.pump();
      }
      await tester.tap(find.text('HUNT 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('HUNT 1'), findsOneWidget);
      expect(find.text('CAMPAIGN'), findsOneWidget);
      await tester.tap(find.text('VIP'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('VIP PASS'), findsOneWidget);
      expect(find.text('RESTORE VIP'), findsOneWidget);
      expect(p.gems, 42);
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final (vip, viaMap) in [(false, false), (false, true), (true, false)]) {
    testWidgets(
      'Hunt runs its ad break between puzzles for VIP=$vip, map=$viaMap',
      (tester) async {
        final p = Profile()..vip = vip;
        var requests = 0;
        final retryFirst = !vip && !viaMap;
        final ad = Completer<bool>();
        await tester.pumpWidget(
          OrbitApp(
            profile: p,
            commerce: CommerceHooks(
              campaignAd: () {
                requests++;
                if (retryFirst && requests == 1) return Future.value(true);
                if (ad.isCompleted) return Future.value(false);
                return ad.future;
              },
            ),
          ),
        );
        await tester.tap(find.text('HUNT'));
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('HUNT 1'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(requests, 0);
        final game = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .map((widget) => widget.painter)
            .whereType<OrbitPainter>()
            .single
            .game;
        if (retryFirst) {
          game.huntRetries = 3;
          game.phase = Phase.lost;
          game.updateHud();
          await tester.pump();
          await tester.tap(find.text('REPLAY HUNT · AD BREAK'));
          await tester.pump();
          expect(requests, 1);
          expect(game.phase, Phase.playing);
        }
        p.clearHunt(1, 1);
        game.phase = Phase.won;
        game.updateHud();
        await tester.pump();
        if (viaMap) {
          await tester.tap(find.text('BACK TO MAP'));
          await tester.pump();
          await tester.tap(find.text('HUNT'));
          await tester.pump(const Duration(milliseconds: 400));
          await tester.tap(find.text('HUNT 2'));
        } else {
          await tester.tap(
            find.text(vip ? 'NEXT HUNT' : 'NEXT HUNT · AD BREAK'),
          );
        }
        await tester.pump();
        expect(
          requests,
          vip
              ? 0
              : retryFirst
              ? 2
              : 1,
        );
        if (!vip) {
          expect(game.huntNumber, 1);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          ad.complete(true);
          await tester.pump();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 120));
        expect(game.huntNumber, 2);
        expect(game.active, isTrue);
        expect(game.angle, greaterThan(0));
        final previousRequests = requests;
        p.clearHunt(2, 1);
        game.phase = Phase.won;
        game.updateHud();
        await tester.pump();
        await tester.tap(find.text(vip ? 'NEXT HUNT' : 'NEXT HUNT · AD BREAK'));
        await tester.pump();
        expect(requests, previousRequests + (vip ? 0 : 1));
        expect(game.huntNumber, 3);
        expect(game.active, isTrue);
        await tester.pumpWidget(const SizedBox());
        await p.save();
      },
    );
  }

  for (final vip in [false, true]) {
    testWidgets('Hunt retry ads run on retries 4 and 8, VIP=$vip', (
      tester,
    ) async {
      final p = Profile()..vip = vip;
      var adRequests = 0;
      await tester.pumpWidget(
        OrbitApp(
          profile: p,
          commerce: CommerceHooks(campaignAd: () async => ++adRequests != 1),
        ),
      );
      await tester.tap(find.text('HUNT'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('HUNT 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final game = tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((widget) => widget.painter)
          .whereType<OrbitPainter>()
          .single
          .game;
      for (var retry = 1; retry <= 8; retry++) {
        game.phase = Phase.lost;
        game.updateHud();
        await tester.pump();
        await tester.tap(
          find.text(
            !vip && retry % 4 == 0 ? 'REPLAY HUNT · AD BREAK' : 'REPLAY HUNT',
          ),
        );
        await tester.pump();
        expect(game.huntRetries, retry);
        expect(game.phase, Phase.playing);
        expect(game.active, isTrue);
        expect(adRequests, vip ? 0 : retry ~/ 4);
      }
      game.startHunt(2);
      expect(game.huntRetries, 0);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('every effect changes the rendered gameplay background', (
    tester,
  ) async {
    final p = Profile()
      ..vip = true
      ..arenaEffect = ArenaEffect.still;
    await tester.pumpWidget(OrbitApp(profile: p));
    await tester.tap(find.text('PLAY STAGE 1'));
    await tester.pump();
    final backdrop = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('arena-backdrop')),
    );
    Future<List<int>> pixels() async {
      final image = await backdrop.toImage(pixelRatio: .2);
      try {
        return (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!.buffer.asUint8List();
      } finally {
        image.dispose();
      }
    }

    final rendered = <int>{};
    for (final effect in ArenaEffect.values) {
      p.arenaEffect = effect;
      await p.save();
      await tester.pump();
      final frame = await tester.runAsync(pixels);
      expect(frame, isNotNull);
      expect(
        rendered.add(Object.hashAll(frame!)),
        isTrue,
        reason: effect.label,
      );
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('responsive UI, spacebar, pause, armory, stage grid and store', (
    tester,
  ) async {
    final p = await profile();
    await tester.binding.setSurfaceSize(const Size(320, 568));
    await tester.pumpWidget(OrbitApp(profile: p));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    expect(find.text('PLAY STAGE 1'), findsOneWidget);
    expect(find.text('ARMORY'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump(const Duration(milliseconds: 10));
    expect(find.text('ARMORY'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pump();
    expect(find.text('PAUSED'), findsOneWidget);
    expect(find.text('ARMORY'), findsNothing);
    await tester.tap(find.text('BACK TO MAP'));
    await tester.pump();
    expect(find.text('CAMPAIGN MAP'), findsOneWidget);
    await tester.tap(find.text('ARMORY'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('ARROW ARMORY'), findsOneWidget);
    expect(find.text('WATCH AD · +25 GEMS'), findsNothing);
    p.gems = 125;
    await p.save();
    await tester.tap(find.text('Wheels'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Solar Forge'), findsOneWidget);
    await tester.ensureVisible(find.text('100 💎'));
    await tester.pump();
    await tester.tap(find.text('100 💎'));
    await tester.pump();
    expect(p.equippedWheel, WheelSkin.solar);
    expect(p.gems, 25);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('VIP'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('VIP PASS'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byTooltip('Settings'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Appearance'), findsNothing);
    await tester.ensureVisible(find.text('Violet Nebula'));
    await tester.tap(find.text('Violet Nebula'));
    await tester.pump();
    expect(p.activeArenaTheme, ArenaTheme.deepSpace);
    expect(find.text('Unlock Violet Nebula · 1200 gems'), findsOneWidget);
    await p.applyProducts({vipProduct});
    await tester.pump();
    await tester.tap(find.text('Violet Nebula'));
    await tester.pump();
    expect(p.activeArenaTheme, ArenaTheme.nebula);
    await tester.ensureVisible(find.text('Orbit Rings'));
    await tester.tap(find.text('Orbit Rings'));
    await tester.pump();
    expect(p.activeArenaEffect, ArenaEffect.rings);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    final backup = Profile()
      ..unlocked = 2
      ..stars[1] = 3;
    p.syncCampaignWithPlayGames = () =>
        p.restoreCampaign(backup.exportCampaign());
    await tester.tap(find.text('STAGES'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('CAMPAIGN STAGES'), findsOneWidget);
    await tester.tap(find.text('RESTORE PROGRESS'));
    await tester.pump();
    expect(
      find.text('Campaign synced with Google Play Games.'),
      findsOneWidget,
    );
    expect(p.unlocked, 2);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('CLOSE'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.binding.setSurfaceSize(null);
  });
}
