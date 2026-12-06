// Orbit Arrow: Overdrive — all application and game code in one file.
// Requires: flutter pub add shared_preferences
// Run on Android, iOS, Windows or Web with a recent stable Flutter SDK.
// No assets, dart:io, platform channels, fonts or audio packages are required.
// Payment/ad callbacks below must be connected to real platform providers.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui show Shader;
// Retain compatibility with Flutter versions before Material's package split.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:google_mobile_ads/google_mobile_ads.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'play_vip_billing.dart';

const tau = math.pi * 2;
const ink = Color(0xFF080D1B);
const cyan = Color(0xFF49ECFF);
const gold = Color(0xFFFFD166);
const red = Color(0xFFFF4D73);
const worldNames = [
  'Neon Orbit',
  'Twin Vortex',
  'Phantom Pulse',
  'Gravity Drift',
  'Omega Overdrive',
];
const worldColors = [
  cyan,
  Color(0xFF9C8BFF),
  Color(0xFFE27DFF),
  Color(0xFF63F5B1),
  gold,
];
double wrap(double a) => (a % tau + tau) % tau;
double angleGap(double a, double b) => (wrap(a - b) + math.pi) % tau - math.pi;
Offset radial(double angle, double radius) =>
    Offset(math.cos(angle), math.sin(angle)) * radius;

const orbitTestEdition = bool.fromEnvironment('ORBIT_TEST_EDITION');
const orbitClosedTestAds = bool.fromEnvironment('ORBIT_CLOSED_TEST_ADS');
const orbitAdsTestApk = bool.fromEnvironment('ORBIT_ADS_TEST_APK');
const orbitFeedbackEmail = String.fromEnvironment('ORBIT_FEEDBACK_EMAIL');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final profile = Profile(testEdition: orbitTestEdition);
  final loaded = profile.load();
  final standardAndroid =
      !kIsWeb &&
      !orbitTestEdition &&
      defaultTargetPlatform == TargetPlatform.android;
  final cloudStartup = standardAndroid && !orbitAdsTestApk
      ? loaded.then((_) => CampaignCloudSync(profile).start())
      : Future<void>.value();
  final billing = standardAndroid && !orbitAdsTestApk
      ? PlayVipBilling(vipProduct, (owned) async {
          await loaded;
          if (profile.vip != owned) {
            await profile.applyProducts(owned ? {vipProduct} : {});
          }
        })
      : null;
  if (billing != null) {
    unawaited(
      loaded.then((_) async {
        try {
          await billing.restore();
        } catch (_) {
          // Keep cached ownership when Play is temporarily unavailable.
        }
      }),
    );
  }
  final startup = Future.wait<void>([
    loaded,
    cloudStartup.timeout(const Duration(seconds: 2), onTimeout: () {}),
  ]);
  final useAndroidQaAds =
      (kDebugMode || orbitClosedTestAds || orbitAdsTestApk) && standardAndroid;
  runApp(
    OrbitApp(
      profile: profile,
      startup: startup,
      soundReady: loaded,
      commerce: CommerceHooks(
        purchase: billing?.purchase ?? CommerceHooks.unavailablePurchase,
        restore: billing?.restore ?? CommerceHooks.unavailableRestore,
        vipPrice: billing?.price,
        campaignAd: useAndroidQaAds ? showInterstitial : null,
        rewardedGems: useAndroidQaAds
            ? () => showRewardedAd(gemRewardAdUnitId)
            : null,
        rewardedContinue: useAndroidQaAds
            ? () => showRewardedAd(endlessRewardedAdUnitId)
            : CommerceHooks.unavailableAd,
        rewardedStageSkip: useAndroidQaAds
            ? () => showRewardedAd(stageSkipRewardedAdUnitId)
            : null,
      ),
    ),
  );
}

class CampaignCloudSync {
  CampaignCloudSync(this.profile);

  static const _channel = MethodChannel('orbit_arrow/cloud_save');
  final Profile profile;
  String? _lastSynced;
  Future<bool>? _inFlight;

  Future<void> start() {
    profile.syncCampaignWithPlayGames = () async {
      while (_inFlight != null) {
        if (await _inFlight!) return true;
      }
      return _sync(force: true, signIn: true);
    };
    profile.addListener(_onProgressChanged);
    AppLifecycleListener(onResume: () => unawaited(_sync(force: true)));
    Timer.periodic(const Duration(minutes: 1), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(_sync(force: true));
      }
    });
    return _sync(force: true).then((_) {});
  }

  void _onProgressChanged() => unawaited(_sync());

  Future<bool> _sync({bool force = false, bool signIn = false}) async {
    if (_inFlight != null) return false;
    final snapshot = profile.exportCampaign();
    if (!force && snapshot == _lastSynced) return true;
    final completion = Completer<bool>();
    _inFlight = completion.future;
    var synced = false;
    var followUp = false;
    try {
      final cloud = await _channel.invokeMethod<String>(
        signIn ? 'signInAndSync' : 'sync',
        snapshot,
      );
      if (cloud == null) return false;
      final beforeMerge = profile.exportCampaign();
      if (await profile.restoreCampaign(cloud)) {
        _lastSynced = profile.exportCampaign();
        followUp = beforeMerge != snapshot || _lastSynced != cloud;
        synced = true;
        return true;
      }
    } on PlatformException catch (error) {
      debugPrint('Play Games campaign sync: ${error.code}');
    } on FormatException {
      debugPrint('Play Games returned invalid campaign progress.');
    } finally {
      _inFlight = null;
      completion.complete(synced);
      if (followUp) unawaited(_sync(force: true));
    }
    return false;
  }
}

Future<bool> showInterstitial() async {
  final result = Completer<bool>();
  final loadTimeout = Timer(const Duration(seconds: 6), () {
    if (!result.isCompleted) result.complete(false);
  });

  void fail(Object error) {
    if (result.isCompleted) return;
    debugPrint('Interstitial ad: $error');
    result.complete(false);
  }

  try {
    await MobileAds.instance.initialize().timeout(const Duration(seconds: 6));
    if (result.isCompleted) return false;
    unawaited(
      InterstitialAd.load(
        adUnitId: 'ca-app-pub-3940256099942544/1033173712',
        request: const AdRequest(),
        adLoadCallback: InterstitialAdLoadCallback(
          onAdLoaded: (ad) async {
            if (result.isCompleted) {
              unawaited(ad.dispose());
              return;
            }
            loadTimeout.cancel();
            ad.fullScreenContentCallback = FullScreenContentCallback(
              onAdDismissedFullScreenContent: (ad) {
                unawaited(ad.dispose());
                if (!result.isCompleted) result.complete(true);
              },
              onAdFailedToShowFullScreenContent: (ad, error) {
                unawaited(ad.dispose());
                fail(error);
              },
            );
            try {
              await ad.show();
            } catch (error) {
              unawaited(ad.dispose());
              fail(error);
            }
          },
          onAdFailedToLoad: fail,
        ),
      ).catchError(fail),
    );
  } catch (error) {
    fail(error);
  }
  return result.future.whenComplete(loadTimeout.cancel);
}

const androidRewardedTestUnit = 'ca-app-pub-3940256099942544/5224354917';
const gemRewardAdUnitId = String.fromEnvironment(
  'ORBIT_ANDROID_GEM_REWARD_AD_UNIT_ID',
  defaultValue: androidRewardedTestUnit,
);
const rewardedGemAmount = 25;
const dailyGemRewardLimit = 10;
const endlessRewardedAdUnitId = String.fromEnvironment(
  'ORBIT_ANDROID_ENDLESS_REWARDED_AD_UNIT_ID',
  defaultValue: androidRewardedTestUnit,
);
const stageSkipRewardedAdUnitId = String.fromEnvironment(
  'ORBIT_ANDROID_STAGE_SKIP_REWARDED_AD_UNIT_ID',
  defaultValue: androidRewardedTestUnit,
);

Future<bool> showRewardedAd(String adUnitId) async {
  final result = Completer<bool>();

  void fail(Object error) {
    debugPrint('Rewarded ad: $error');
    if (!result.isCompleted) result.complete(false);
  }

  try {
    await MobileAds.instance.initialize();
    await RewardedAd.load(
      adUnitId: adUnitId,
      request: const AdRequest(),
      rewardedAdLoadCallback: RewardedAdLoadCallback(
        onAdLoaded: (ad) async {
          var earned = false;
          ad.fullScreenContentCallback = FullScreenContentCallback(
            onAdDismissedFullScreenContent: (ad) {
              unawaited(ad.dispose());
              if (!result.isCompleted) result.complete(earned);
            },
            onAdFailedToShowFullScreenContent: (ad, error) {
              unawaited(ad.dispose());
              fail(error);
            },
          );
          try {
            await ad.show(onUserEarnedReward: (_, _) => earned = true);
          } catch (error) {
            unawaited(ad.dispose());
            fail(error);
          }
        },
        onAdFailedToLoad: fail,
      ),
    );
  } catch (error) {
    fail(error);
  }
  return result.future;
}

// Verified entitlements only: the default callbacks cannot charge or grant items.
// Implement purchase with your IAP adapter and server/store receipt validation.
// Restore should return the COMPLETE set of currently verified nonconsumables.
// A rewarded-ad adapter must return true ONLY after its earned-reward callback.
class CommerceHooks {
  final Future<bool> Function(String productId) purchase;
  final Future<Set<String>> Function() restore;
  final Future<String?> Function()? vipPrice;
  final Future<bool> Function() rewardedContinue;
  final Future<bool> Function()? rewardedGems;
  final Future<bool> Function()? rewardedStageSkip;
  final Future<bool> Function()? campaignAd;
  const CommerceHooks({
    this.purchase = unavailablePurchase,
    this.restore = unavailableRestore,
    this.vipPrice,
    this.rewardedContinue = unavailableAd,
    this.rewardedGems,
    this.rewardedStageSkip,
    this.campaignAd,
  });
  static Future<bool> unavailablePurchase(String _) async => false;
  static Future<Set<String>> unavailableRestore() async => <String>{};
  static Future<bool> unavailableAd() async => false;
}

const vipProduct = 'orbit_all_access_vip';

// One versioned snapshot avoids inconsistent cross-key saves. A failed load
// preserves the corrupt data until the next explicit change and uses defaults.
class Profile extends ChangeNotifier {
  Profile({this.testEdition = false});
  final bool testEdition;
  bool _vipPreview = false;
  bool get vipPreview => orbitAdsTestApk && _vipPreview;
  bool get fullAccess => vip || testEdition || vipPreview;
  void setVipPreview(bool enabled) {
    if (!orbitAdsTestApk) return;
    _vipPreview = enabled;
    if (!ownsArrow(skin)) equipped = 'cyber';
    if (!ownsWheel(equippedWheel)) equippedWheel = WheelSkin.classic;
    notifyListeners();
  }

  int enteredThrough = 1;
  int lastCampaign = 1;
  Future<bool> Function()? syncCampaignWithPlayGames;
  int clearsTowardAd = 0;

  bool canSelectStage(int stage) =>
      stage >= 1 && stage <= 250 && (testEdition || stage <= unlocked);
  int stagePrice(int stage) {
    if (fullAccess || stage <= enteredThrough) return 0;
    // Preserve free entry in ranges already bought before the VIP update.
    if ((pack1 && stage >= 101 && stage <= 200) || (pack2 && stage >= 201)) {
      return 0;
    }
    return 5;
  }

  bool enterStage(int stage) {
    if (!canSelectStage(stage)) return false;
    final price = stagePrice(stage);
    if (gems < price) return false;
    gems -= price;
    if (!fullAccess) enteredThrough = math.max(enteredThrough, stage);
    lastCampaign = stage;
    unawaited(save());
    return true;
  }

  final Map<int, int> huntMedals = {};
  int? _huntClearBeforeAd;
  bool ownsArrow(Skin skin) =>
      fullAccess ||
      owned.contains(skin.id) ||
      (skin.id == 'bullseye' &&
          huntMedals.values.where((medal) => medal == 2).length >= 10);

  int clearHunt(int puzzle, int medal) {
    final previous = huntMedals[puzzle] ?? 0;
    huntMedals[puzzle] = math.max(previous, medal);
    final reward = previous == 0 ? 15 : 0;
    if (!fullAccess) _huntClearBeforeAd = puzzle;
    gems += reward;
    unawaited(save());
    return reward;
  }

  bool ownsWheel(WheelSkin wheel) =>
      fullAccess || (!wheel.vipOnly && ownedWheels.contains(wheel));
  ArenaTheme arenaTheme = ArenaTheme.deepSpace;
  ArenaEffect arenaEffect = ArenaEffect.stars;
  final Set<ArenaTheme> ownedArenaThemes = {};
  final Set<ArenaEffect> ownedArenaEffects = {};
  bool ownsArenaTheme(ArenaTheme theme) =>
      fullAccess || theme.gemPrice == 0 || ownedArenaThemes.contains(theme);
  bool ownsArenaEffect(ArenaEffect effect) =>
      fullAccess || effect.gemPrice == 0 || ownedArenaEffects.contains(effect);
  ArenaTheme get activeArenaTheme =>
      ownsArenaTheme(arenaTheme) ? arenaTheme : ArenaTheme.deepSpace;
  ArenaEffect get activeArenaEffect =>
      ownsArenaEffect(arenaEffect) ? arenaEffect : ArenaEffect.stars;

  bool selectArenaTheme(ArenaTheme theme, {bool buy = false}) {
    if (!ownsArenaTheme(theme)) {
      final price = theme.gemPrice;
      if (!buy || price == null || gems < price) return false;
      gems -= price;
      ownedArenaThemes.add(theme);
    }
    arenaTheme = theme;
    unawaited(save());
    return true;
  }

  bool selectArenaEffect(ArenaEffect effect, {bool buy = false}) {
    if (!ownsArenaEffect(effect)) {
      final price = effect.gemPrice;
      if (!buy || price == null || gems < price) return false;
      gems -= price;
      ownedArenaEffects.add(effect);
    }
    arenaEffect = effect;
    unawaited(save());
    return true;
  }

  bool equipArrow(Skin skin) {
    if (!ownsArrow(skin)) {
      if (skin.price == 0 || gems < skin.price) return false;
      gems -= skin.price;
      owned.add(skin.id);
    }
    equipped = skin.id;
    unawaited(save());
    return true;
  }

  String _stageSkipDay = '';

  bool canSkipStage(int level, DateTime now) =>
      !fullAccess &&
      level == unlocked &&
      level >= 1 &&
      level < 250 &&
      level % 5 != 0 &&
      _stageSkipDay != now.toUtc().toIso8601String().substring(0, 10);

  bool skipStage(int level, DateTime now) {
    if (!canSkipStage(level, now)) return false;
    _stageSkipDay = now.toUtc().toIso8601String().substring(0, 10);
    unlocked = level + 1;
    enteredThrough = math.max(enteredThrough, unlocked);
    lastCampaign = unlocked;
    unawaited(save());
    return true;
  }

  bool get campaignAdDue => !fullAccess && clearsTowardAd >= 2;

  void recordCampaignClear(int level) {
    if (!fullAccess && (stars[level] ?? 0) == 0) {
      clearsTowardAd = math.min(2, clearsTowardAd + 1);
    }
  }

  void recordCampaignAd() {
    clearsTowardAd = 0;
    unawaited(save());
  }

  SharedPreferences? _prefs;
  int unlocked = 1, gems = 0, bestWave = 0, bestScore = 0;
  bool vip = false, pack1 = false, pack2 = false, haptics = true, sound = true;
  String equipped = 'cyber';
  Set<String> owned = {'cyber'};
  WheelSkin equippedWheel = WheelSkin.classic;
  final Set<WheelSkin> ownedWheels = {WheelSkin.classic};
  String _gemDay = '';
  int _gemClaims = 0;

  bool equipWheel(WheelSkin wheel) {
    if (wheel.vipOnly && !fullAccess) return false;
    if (!ownsWheel(wheel)) {
      if (gems < wheel.price) return false;
      gems -= wheel.price;
      ownedWheels.add(wheel);
    }
    equippedWheel = wheel;
    unawaited(save());
    return true;
  }

  int gemClaimsLeft(DateTime now) =>
      _gemDay == now.toUtc().toIso8601String().substring(0, 10)
      ? dailyGemRewardLimit - _gemClaims
      : dailyGemRewardLimit;

  bool grantRewardedGems(DateTime now) {
    if (gemClaimsLeft(now) <= 0) return false;
    final day = now.toUtc().toIso8601String().substring(0, 10);
    if (_gemDay != day) {
      _gemDay = day;
      _gemClaims = 0;
    }
    _gemClaims++;
    gems += rewardedGemAmount;
    unawaited(save());
    return true;
  }

  Map<int, int> stars = {};
  int _walletUpdatedAt = 0;
  int _savedGemBalance = 0;
  String? storageError;
  Future<void> _writes = Future<void>.value();
  static const key = 'orbit.overdrive.profile.v1';

  String exportCampaign() => jsonEncode({
    'format': 'orbit.campaign.v1',
    'unlocked': unlocked,
    'enteredThrough': enteredThrough,
    'stars': {
      for (final stage in stars.keys.toList()..sort())
        if (stars[stage]! > 0) '$stage': stars[stage],
    },
    if (_walletUpdatedAt > 0)
      'wallet': {'updatedAt': _walletUpdatedAt, 'gems': _savedGemBalance},
  });

  Future<bool> restoreCampaign(String json) async {
    final data = jsonDecode(json);
    if (data is! Map || data['format'] != 'orbit.campaign.v1') {
      throw const FormatException('Unknown campaign backup format');
    }
    final frontier = data['unlocked'];
    final paidThrough = data['enteredThrough'];
    final ratings = data['stars'];
    final wallet = data['wallet'];
    final walletUpdatedAt = wallet is Map ? wallet['updatedAt'] : null;
    final walletGems = wallet is Map ? wallet['gems'] : null;
    if (frontier is! int ||
        frontier < 1 ||
        frontier > 250 ||
        paidThrough is! int ||
        paidThrough < 1 ||
        paidThrough > frontier ||
        ratings is! Map) {
      throw const FormatException('Invalid campaign backup');
    }
    if (wallet != null &&
        (walletUpdatedAt is! int ||
            walletUpdatedAt <= 0 ||
            walletUpdatedAt > 9007199254740991 ||
            walletGems is! int ||
            walletGems < 0 ||
            walletGems > 1000000000)) {
      throw const FormatException('Invalid gem wallet backup');
    }
    final restored = <int, int>{};
    for (final entry in ratings.entries) {
      final stage = int.tryParse(entry.key.toString());
      final rating = entry.value;
      if (stage == null ||
          stage < 1 ||
          stage > 250 ||
          rating is! int ||
          rating < 0 ||
          rating > 3) {
        throw const FormatException('Invalid stage rating');
      }
      restored[stage] = rating;
    }
    final beforeMerge = exportCampaign();
    if (walletUpdatedAt is int &&
        walletGems is int &&
        (walletUpdatedAt > _walletUpdatedAt ||
            (walletUpdatedAt == _walletUpdatedAt && walletGems < gems))) {
      _walletUpdatedAt = walletUpdatedAt;
      gems = _savedGemBalance = walletGems;
    }
    final freshCampaign = unlocked == 1 && stars.isEmpty;
    unlocked = math.max(unlocked, frontier);
    enteredThrough = math.max(enteredThrough, paidThrough);
    for (final entry in restored.entries) {
      stars[entry.key] = math.max(stars[entry.key] ?? 0, entry.value);
    }
    if (freshCampaign) {
      // A wiped profile has no gems to pay for the next campaign stage.
      for (final entry in restored.entries) {
        if (entry.value > 0) {
          enteredThrough = math.max(
            enteredThrough,
            math.min(unlocked, entry.key + 1),
          );
        }
      }
      lastCampaign = enteredThrough;
    }
    var changed = exportCampaign() != beforeMerge;
    if ((stars[5] ?? 0) > 0) changed = owned.add('saw') || changed;
    if ((stars[10] ?? 0) > 0) changed = owned.add('chrono') || changed;
    if ((stars[250] ?? 0) > 0) changed = owned.add('omega') || changed;
    if (!changed && storageError == null) return true;
    await save();
    return storageError == null;
  }

  Future<void> load() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      final raw = _prefs!.getString(key);
      if (raw == null) return;
      final d = jsonDecode(raw) as Map<String, dynamic>;
      int integer(String k, int fallback, int max) =>
          d[k] is int ? (d[k] as int).clamp(0, max) : fallback;
      unlocked = integer('unlocked', 1, 250).clamp(1, 250);
      enteredThrough = integer(
        'enteredThrough',
        unlocked - 1,
        250,
      ).clamp(1, 250);
      lastCampaign = integer('lastCampaign', enteredThrough, 250).clamp(1, 250);
      clearsTowardAd = integer('clearsTowardAd', 0, 2);
      _stageSkipDay = d['stageSkipDay'] is String
          ? d['stageSkipDay'] as String
          : '';
      gems = integer('gems', 0, 1000000000);
      _savedGemBalance = gems;
      _walletUpdatedAt = integer(
        'walletUpdatedAt',
        gems > 0 ? 1 : 0,
        9007199254740991,
      );
      bestWave = integer('bestWave', 0, 1000000000);
      bestScore = integer('bestScore', 0, 1000000000);
      vip = d['vip'] == true;
      final huntClearBeforeAd = integer(
        'huntClearBeforeAd',
        0,
        huntPuzzles.length,
      );
      _huntClearBeforeAd = huntClearBeforeAd == 0 ? null : huntClearBeforeAd;
      if (d['huntMedals'] case final Map medals) {
        for (var puzzle = 1; puzzle <= huntPuzzles.length; puzzle++) {
          final medal = medals['$puzzle'];
          if (medal is int && (medal == 1 || medal == 2)) {
            huntMedals[puzzle] = medal;
          }
        }
      }
      for (final theme in ArenaTheme.values) {
        if (theme.name == d['arenaTheme']) arenaTheme = theme;
        if (d['arenaThemes'] case final List saved
            when saved.contains(theme.name)) {
          ownedArenaThemes.add(theme);
        }
      }
      for (final effect in ArenaEffect.values) {
        if (effect.name == d['arenaEffect']) arenaEffect = effect;
        if (d['arenaEffects'] case final List saved
            when saved.contains(effect.name)) {
          ownedArenaEffects.add(effect);
        }
      }
      final savedWheels = d['ownedWheels'];
      if (savedWheels is List) {
        ownedWheels.addAll(
          WheelSkin.values.where((wheel) => savedWheels.contains(wheel.name)),
        );
      }
      if (vip && d['version'] == 1) {
        ownedWheels.addAll(
          WheelSkin.values.where((wheel) => wheel.name == d['equippedWheel']),
        );
      }
      for (final wheel in WheelSkin.values.where(ownsWheel)) {
        if (wheel.name == d['equippedWheel']) equippedWheel = wheel;
      }
      _gemDay = d['gemRewardDay'] is String ? d['gemRewardDay'] as String : '';
      _gemClaims = integer('gemRewardClaims', 0, dailyGemRewardLimit);
      pack1 = d['pack1'] == true;
      pack2 = d['pack2'] == true;
      haptics = d['haptics'] != false;
      sound = d['sound'] != false;
      final known = skins.map((s) => s.id).toSet();
      if (d['owned'] is List) {
        owned.addAll(
          (d['owned'] as List).whereType<String>().where(known.contains),
        );
      }
      if (vip && d['version'] == 1) {
        owned.addAll(
          skins
              .where((skin) => skin.price > 0 && skin.id == d['equipped'])
              .map((skin) => skin.id),
        );
      }
      if (skins.any((skin) => skin.id == d['equipped'] && ownsArrow(skin))) {
        equipped = d['equipped'] as String;
      }
      if (d['stars'] is Map) {
        for (final e in (d['stars'] as Map).entries) {
          final level = int.tryParse(e.key.toString());
          if (level != null && level >= 1 && level <= 250 && e.value is int) {
            stars[level] = (e.value as int).clamp(0, 3);
          }
        }
      }
    } catch (_) {
      storageError =
          'Local save could not be loaded. Check browser/device storage.';
    }
  }

  Skin get skin =>
      skins.firstWhere((s) => s.id == equipped, orElse: () => skins.first);
  Future<void> save() {
    if (gems != _savedGemBalance) {
      _walletUpdatedAt = math.max(
        DateTime.now().millisecondsSinceEpoch,
        _walletUpdatedAt + 1,
      );
      _savedGemBalance = gems;
    }
    notifyListeners();
    final snapshot = jsonEncode({
      'version': 2,
      'unlocked': unlocked,
      'enteredThrough': enteredThrough,
      'lastCampaign': lastCampaign,
      'clearsTowardAd': clearsTowardAd,
      'stageSkipDay': _stageSkipDay,
      'gems': gems,
      'walletUpdatedAt': _walletUpdatedAt,
      'ownedWheels': ownedWheels.map((wheel) => wheel.name).toList(),
      'equippedWheel': equippedWheel.name,
      'gemRewardDay': _gemDay,
      'gemRewardClaims': _gemClaims,
      'bestWave': bestWave,
      'bestScore': bestScore,
      'vip': vip,
      'huntMedals': huntMedals.map(
        (puzzle, medal) => MapEntry('$puzzle', medal),
      ),
      'arenaTheme': arenaTheme.name,
      'arenaEffect': arenaEffect.name,
      'arenaThemes': ownedArenaThemes.map((theme) => theme.name).toList(),
      'arenaEffects': ownedArenaEffects.map((effect) => effect.name).toList(),
      'huntClearBeforeAd': _huntClearBeforeAd,
      'pack1': pack1,
      'pack2': pack2,
      'haptics': haptics,
      'sound': sound,
      'equipped': equipped,
      'owned': owned.toList(),
      'stars': stars.map((k, v) => MapEntry('$k', v)),
    });
    _writes = _writes.then((_) async {
      try {
        _prefs ??= await SharedPreferences.getInstance();
        if (!await _prefs!.setString(key, snapshot)) {
          throw StateError('Write rejected');
        }
        storageError = null;
      } catch (_) {
        storageError = 'Progress is in memory; local storage write failed.';
      }
      notifyListeners();
    });
    return _writes;
  }

  Future<void> applyProducts(Set<String> products) {
    vip = products.contains(vipProduct);
    if (!ownsArrow(skin)) equipped = 'cyber';
    if (!ownsWheel(equippedWheel)) equippedWheel = WheelSkin.classic;
    return save();
  }
}

enum WheelSkin {
  classic('Classic Orbit', 0, cyan, 0),
  solar('Solar Forge', 100, Color(0xFFFFAE57), 6),
  tidal('Tidal Circuit', 240, Color(0xFF63FFDB), 8),
  eclipse('Violet Eclipse', 480, Color(0xFFD69DFF), 3),
  prism('Prism Reactor', 850, Color(0xFFFF79BD), 5),
  aurora('Aurora Crown', 1100, Color(0xFF85FFAD), 12),
  singularity('Singularity', 1500, Color(0xFFB393FF), 16),
  glacialHalo('Glacial Halo', 3600, Color(0xFF8CDDEB), 4),
  duskEngine('Dusk Engine', 5600, Color(0xFFE9A17B), 14),
  astralForge('Astral Forge', 8400, Color(0xFFDDC2FF), 20),
  royalOrbit('Royal Orbit', 0, gold, 10);

  bool get vipOnly => this == royalOrbit;

  const WheelSkin(this.label, this.price, this.tint, this.segments);
  final String label;
  final int price;
  final Color tint;
  final int segments;
}

enum ArenaTheme {
  deepSpace('Deep Space', Color(0xFF14203B), ink, gemPrice: 0),
  nebula('Violet Nebula', Color(0xFF543077), Color(0xFF170E29), gemPrice: 1200),
  emerald(
    'Emerald Drift',
    Color(0xFF145849),
    Color(0xFF061F1B),
    gemPrice: 2400,
  ),
  ember('Solar Ember', Color(0xFF6D3430), Color(0xFF240E16), gemPrice: 3600),
  tide('Midnight Tide', Color(0xFF255171), Color(0xFF071622), gemPrice: 0),
  plum('Dusky Plum', Color(0xFF533749), Color(0xFF1B101C)),
  slate('Moonlit Slate', Color(0xFF394B60), Color(0xFF121923), gemPrice: 0),
  amber('Amber Dusk', Color(0xFF624833), Color(0xFF20170F)),
  arctic('Arctic Night', Color(0xFF316372), Color(0xFF0B202B)),
  cherry('Black Cherry', Color(0xFF602F49), Color(0xFF1D0D1C)),
  obsidian('Obsidian Moss', Color(0xFF48563D), Color(0xFF10190F));

  const ArenaTheme(this.label, this.glow, this.base, {this.gemPrice});
  final String label;
  final Color glow, base;
  final int? gemPrice;

  RadialGradient get gradient => RadialGradient(
    colors: [glow, base],
    radius: .8,
    center: const Alignment(0, -.3),
  );
}

enum ArenaEffect {
  stars('Soft Stars', gemPrice: 0),
  drift('Slow Drift', gemPrice: 0),
  aurora('Aurora Veil'),
  rings('Orbit Rings'),
  still('Still', gemPrice: 0),
  comets('Comet Trails', gemPrice: 1600),
  lattice('Orbit Grid', gemPrice: 2800),
  dust('Golden Dust', gemPrice: 4200),
  sweep('Signal Sweep'),
  horizon('Halo Horizon');

  const ArenaEffect(this.label, {this.gemPrice});
  final String label;
  final int? gemPrice;
}

class Skin {
  final String id, name, unlock;
  final Color color;
  final int price, shape;
  const Skin(
    this.id,
    this.name,
    this.color,
    this.price,
    this.shape,
    this.unlock,
  );
}

const skins = [
  Skin('cyber', 'Cyber Dart', cyan, 0, 0, 'Starter'),
  Skin('midas', 'Midas Talon', gold, 120, 1, '120 gems'),
  Skin('crimson', 'Crimson Kunai', red, 280, 2, '280 gems'),
  Skin('emerald', 'Emerald Viper', Color(0xFF63F5B1), 500, 3, '500 gems'),
  Skin('saw', 'Sawblade Trophy', Color(0xFFFF96C0), 0, 4, 'Clear stage 5'),
  Skin('chrono', 'Chrono Void', Color(0xFFAD91FF), 0, 5, 'Clear stage 10'),
  Skin('omega', 'Omega Sovereign', gold, 0, 6, 'Clear stage 250 or VIP'),
  Skin('frost', 'Frost Lance', Color(0xFF91DDFF), 750, 7, '750 gems'),
  Skin('plasma', 'Plasma Trident', Color(0xFFFF7EB6), 1100, 8, '1100 gems'),
  Skin('nova', 'Nova Crescent', Color(0xFFFFA75D), 1500, 9, '1500 gems'),
  Skin('ion', 'Ion Harpoon', Color(0xFF95E3ED), 3200, 12, '3200 gems'),
  Skin('cinder', 'Cinder Fang', Color(0xFFFFA78D), 5200, 13, '5200 gems'),
  Skin('astral', 'Astral Scepter', Color(0xFFE1CAFF), 8000, 14, '8000 gems'),
  Skin(
    'bullseye',
    'Bullseye',
    Color(0xFFFFD37F),
    0,
    11,
    '10 Hunt Gold Stars or VIP',
  ),
  Skin('royal', 'Royal Comet', Color(0xFFFFE888), 0, 10, 'VIP exclusive'),
];

enum Motion { constant, pulse, reverse, staccato }

enum Phase { playing, won, lost }

class HuntPuzzle {
  const HuntPuzzle(
    this.speed,
    this.motion,
    this.targets, {
    this.shots = 4,
    this.shields = 0,
    this.ordered = false,
  });
  final double speed;
  final Motion motion;
  final List<double> targets;
  final int shots, shields;
  final bool ordered;
}

const huntPuzzles = [
  HuntPuzzle(1.35, Motion.constant, [.15, 2.25, 4.35]),
  HuntPuzzle(1.62, Motion.constant, [.35, 2.75, 5.15]),
  HuntPuzzle(1.55, Motion.pulse, [.8, 2.9, 4.8]),
  HuntPuzzle(1.65, Motion.reverse, [.4, 2.3, 4.9]),
  HuntPuzzle(1.66, Motion.constant, [.8, 2.6, 5.15], shields: 1),
  HuntPuzzle(1.55, Motion.constant, [3.8, .45, 2.25], ordered: true),
  HuntPuzzle(1.76, Motion.staccato, [4.3, 2.5, .6], ordered: true, shots: 5),
  HuntPuzzle(
    1.74,
    Motion.pulse,
    [1.1, 4.5, 2.8],
    ordered: true,
    shields: 1,
    shots: 5,
  ),
  HuntPuzzle(1.9, Motion.reverse, [.3, 2.7, 5.2], shields: 2, shots: 5),
  HuntPuzzle(
    2.05,
    Motion.reverse,
    [4.85, 1.2, 3.1],
    ordered: true,
    shields: 2,
    shots: 5,
  ),
  HuntPuzzle(1.82, Motion.pulse, [.2, 1.75, 3.3, 4.92], shots: 5),
  HuntPuzzle(
    1.93,
    Motion.constant,
    [4.6, .7, 2.15, 3.75],
    shots: 5,
    ordered: true,
  ),
  HuntPuzzle(1.8, Motion.staccato, [.6, 2.2, 3.85, 5.35], shots: 6, shields: 1),
  HuntPuzzle(
    1.95,
    Motion.reverse,
    [1.2, 4.3, 2.7, 5.9],
    shots: 6,
    ordered: true,
  ),
  HuntPuzzle(2.0, Motion.pulse, [.4, 2.05, 3.7, 5.25], shots: 5, shields: 2),
  HuntPuzzle(
    2.05,
    Motion.staccato,
    [2.65, 5.75, 1.1, 4.2],
    shots: 6,
    shields: 1,
    ordered: true,
  ),
  HuntPuzzle(2.16, Motion.reverse, [.3, 1.8, 3.35, 4.9], shots: 5, shields: 2),
  HuntPuzzle(
    2.1,
    Motion.pulse,
    [4.8, 1.6, .1, 3.2],
    shots: 6,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.22,
    Motion.staccato,
    [.5, 2.05, 3.55, 5.2],
    shots: 6,
    shields: 2,
  ),
  HuntPuzzle(
    2.3,
    Motion.reverse,
    [2.2, 5.4, .65, 3.85],
    shots: 6,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(2.1, Motion.constant, [.18, 1.38, 2.69, 3.94, 5.24], shots: 6),
  HuntPuzzle(
    2.05,
    Motion.pulse,
    [3.4, .2, 4.65, 1.51, 5.76],
    shots: 7,
    ordered: true,
  ),
  HuntPuzzle(
    2.2,
    Motion.staccato,
    [.52, 1.9, 3.15, 4.32, 5.8],
    shots: 6,
    shields: 1,
  ),
  HuntPuzzle(
    2.13,
    Motion.reverse,
    [4.3, .58, 2.01, 5.63, 3.18],
    shots: 7,
    shields: 1,
    ordered: true,
  ),
  HuntPuzzle(
    2.28,
    Motion.constant,
    [.33, 1.58, 2.75, 4.09, 5.41],
    shots: 7,
    shields: 2,
  ),
  HuntPuzzle(
    2.25,
    Motion.pulse,
    [5.35, 2.83, .39, 4.17, 1.53],
    shots: 7,
    shields: 1,
    ordered: true,
  ),
  HuntPuzzle(
    2.31,
    Motion.reverse,
    [.78, 2.01, 3.04, 4.48, 5.71],
    shots: 7,
    shields: 2,
  ),
  HuntPuzzle(
    2.19,
    Motion.staccato,
    [2.12, 5.88, .92, 4.74, 3.36],
    shots: 7,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.45,
    Motion.constant,
    [.12, 1.23, 2.49, 3.83, 5.04],
    shots: 6,
    shields: 2,
  ),
  HuntPuzzle(
    2.32,
    Motion.reverse,
    [5.13, 2.56, .11, 3.73, 1.32],
    shots: 7,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.28,
    Motion.pulse,
    [.83, 2.19, 3.57, 4.78, 5.95],
    shots: 6,
    shields: 2,
  ),
  HuntPuzzle(
    2.48,
    Motion.constant,
    [3.29, .59, 4.61, 1.92, 5.86],
    shots: 7,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.32,
    Motion.staccato,
    [.27, 1.52, 2.98, 4.15, 5.48],
    shots: 7,
    shields: 2,
  ),
  HuntPuzzle(
    2.39,
    Motion.reverse,
    [1.07, 4.84, 2.32, 6.04, 3.62],
    shots: 7,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.49,
    Motion.pulse,
    [.3, 1.66, 2.94, 4.21, 5.46],
    shots: 7,
    shields: 3,
  ),
  HuntPuzzle(
    2.38,
    Motion.staccato,
    [4.55, 1.92, 5.79, .67, 3.2],
    shots: 7,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.5,
    Motion.reverse,
    [.52, 1.77, 3.07, 4.25, 5.62],
    shots: 7,
    shields: 3,
  ),
  HuntPuzzle(
    2.57,
    Motion.constant,
    [2.83, 5.36, 1.62, 4.02, .35],
    shots: 7,
    shields: 3,
    ordered: true,
  ),
  HuntPuzzle(
    2.52,
    Motion.pulse,
    [.06, 1.34, 2.63, 3.89, 5.19],
    shots: 7,
    shields: 3,
  ),
  HuntPuzzle(
    2.54,
    Motion.reverse,
    [3.45, .85, 5.93, 2.1, 4.68],
    shots: 7,
    shields: 3,
    ordered: true,
  ),
  HuntPuzzle(
    2.38,
    Motion.staccato,
    [.17, 1.17, 2.29, 3.36, 4.47, 5.5],
    shots: 8,
    shields: 2,
  ),
  HuntPuzzle(
    2.56,
    Motion.constant,
    [4.83, 1.72, 5.95, 2.84, .68, 3.91],
    shots: 8,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.49,
    Motion.pulse,
    [.49, 1.54, 2.54, 3.58, 4.62, 5.74],
    shots: 8,
    shields: 3,
  ),
  HuntPuzzle(
    2.61,
    Motion.reverse,
    [3.19, .09, 4.25, 1.14, 5.3, 2.14],
    shots: 8,
    shields: 2,
    ordered: true,
  ),
  HuntPuzzle(
    2.58,
    Motion.staccato,
    [.84, 1.94, 2.98, 4.04, 5.14, 6.17],
    shots: 8,
    shields: 3,
  ),
  HuntPuzzle(
    2.67,
    Motion.constant,
    [5.63, 2.47, .43, 3.57, 1.44, 4.55],
    shots: 8,
    shields: 3,
    ordered: true,
  ),
  HuntPuzzle(
    2.61,
    Motion.pulse,
    [.16, 1.22, 2.26, 3.31, 4.35, 5.4],
    shots: 7,
    shields: 3,
  ),
  HuntPuzzle(
    2.7,
    Motion.reverse,
    [1.51, 4.67, 2.55, 5.71, 3.58, .46],
    shots: 8,
    shields: 3,
    ordered: true,
  ),
  HuntPuzzle(
    2.65,
    Motion.staccato,
    [.72, 1.82, 2.84, 3.95, 4.97, 6.01],
    shots: 7,
    shields: 3,
  ),
  HuntPuzzle(
    2.75,
    Motion.reverse,
    [5.28, 2.15, 4.22, 1.14, 3.19, .09],
    shots: 7,
    shields: 3,
    ordered: true,
  ),
];

class Stage {
  final int number, world, pins, arrows, shields;
  final double speed;
  final Motion motion;
  final bool counter, breath, phantom, drift, overclock, boss;
  Stage(int value, {bool endless = false})
    : number = value,
      world = endless ? math.min(4, (value - 1) ~/ 8) : (value - 1) ~/ 50,
      pins = value == 1 ? 2 : math.min(7, 3 + value ~/ (endless ? 6 : 40)),
      arrows = value == 1 ? 6 : math.min(13, 7 + value ~/ (endless ? 5 : 30)),
      shields = !endless && value == 250
          ? 3
          : value < 4
          ? 0
          : (value % 5 == 0 ? 2 : 1),
      speed = endless
          ? math.min(5.3, 1.7 + value * .085)
          : 1.65 + value * .009 + (value % 5 == 0 ? .3 : 0),
      motion = !endless && value == 3
          ? Motion.constant
          : Motion.values[(value - 1) % 4],
      counter = endless ? value >= 9 : value >= 51,
      breath = endless ? value >= 9 : value >= 51,
      phantom = endless
          ? value >= 17
          : (value >= 101 && value <= 150 || value >= 201),
      drift = endless ? value >= 25 : value >= 151,
      overclock = value >= 5,
      boss = value % 5 == 0;

  Stage.hunt(int puzzle, HuntPuzzle layout)
    : number = puzzle,
      world = math.min(4, (puzzle - 1) ~/ 2),
      pins = 0,
      arrows = layout.shots,
      shields = layout.shields,
      speed = layout.speed,
      motion = layout.motion,
      counter = layout.shields > 0,
      breath = false,
      phantom = false,
      drift = false,
      overclock = false,
      boss = false;
}

class Pin {
  final double angle;
  final Skin skin;
  Pin(this.angle, this.skin);
}

class RimGem {
  final double angle;
  bool taken = false;
  RimGem(this.angle);
}

class Bolt {
  final double x;
  double y;
  Bolt(this.x, this.y);
}

class Spark {
  Offset position, velocity;
  final Color color;
  double life = 1;
  final bool electric;
  Spark(this.position, this.velocity, this.color, {this.electric = false});
}

class FloatLabel {
  Offset position;
  final String text;
  final Color color;
  double life = 1;
  FloatLabel(this.position, this.text, this.color);
}

// Game coordinates always use a 420 x 760 logical arena, letterboxed by the UI.
// The Ticker drives a bounded 240 Hz fixed simulation, independent of refresh
// rate. At 60 Hz there are four small collision steps per frame. The painter
// listens directly, while the widget HUD rebuilds only on relevant events.
class OrbitGame extends ChangeNotifier {
  final Profile profile;
  final math.Random random = math.Random();
  final ValueNotifier<int> hud = ValueNotifier(0);
  final ValueNotifier<int> feverMeter = ValueNotifier(0);
  final ValueNotifier<int> backdropFrame = ValueNotifier(0);
  OrbitGame(this.profile) {
    level = _resumeStage;
    _setup(Stage(level));
    profile.addListener(_refreshResumeStage);
  }

  bool _startedPlaying = false;

  int get _resumeStage => profile.unlocked;

  void _refreshResumeStage() {
    if (_startedPlaying) return;
    final resume = _resumeStage;
    if (resume == level) return;
    level = resume;
    _setup(Stage(resume));
  }

  int campaignRetries = 0;

  bool isCampaignRetry(int stage) =>
      !endless && hunt == null && level == stage && phase == Phase.lost;

  bool retryAdDue(int stage) =>
      !profile.fullAccess &&
      isCampaignRetry(stage) &&
      (campaignRetries + 1) % 4 == 0;

  late Stage stage;
  int level = 1, wave = 1, hearts = 3, score = 0, remaining = 6;
  int get arrowsToHit =>
      hunt == null ? stage.arrows - embeds : remaining + (bolt == null ? 0 : 1);
  HuntPuzzle? hunt;
  int huntNumber = 1;
  int huntRetries = 0;
  final Set<int> huntHits = {};

  bool isHuntRetry(int puzzle) =>
      hunt != null && huntNumber == puzzle && phase == Phase.lost;

  bool huntRetryAdDue(int puzzle) =>
      !profile.fullAccess && isHuntRetry(puzzle) && (huntRetries + 1) % 4 == 0;
  int embeds = 0, nearMisses = 0, rating = 0, reward = 0;
  bool endless = false, paused = false, backgrounded = false, continued = false;
  Phase phase = Phase.playing;
  double lastImpact = -1;
  double angle = 0, shieldAngle = 0, time = 0, clock = 0;
  double reverseTravel = 0;
  double get reverseWarningTravel => tau - stage.speed * .42;
  double charge = 0, fever = 0, freeze = 0, shake = 0;
  double lastShot = -10, cooldown = 0, nextWave = 0, elapsedStage = 0;
  double _accumulator = 0;
  Duration? _last;
  Bolt? bolt;
  String failure = '';
  double lastCrash = -1;
  (Offset, Offset)? hitPin;
  double? hitShieldStart;
  final List<Pin> pins = [];
  final List<RimGem> rimGems = [];
  final List<Spark> sparks = [];
  final List<FloatLabel> labels = [];
  Color get color => fever > 0 ? gold : worldColors[stage.world];
  Offset get center =>
      Offset(210 + (stage.drift ? math.sin(time * .9) * 48 : 0), 285);
  double get radius => 61 + (stage.breath ? math.sin(time * 2.1) * 9 : 0);
  double get phantomAlpha => stage.phantom && time % 2.8 > 1.85 ? .12 : 1;
  double get feverFraction => fever > 0 ? fever / 3.2 : charge;
  double get shieldRadius => radius + 29;
  static const _launchY = 625.0, _boltSpeed = 1180.0;
  bool get showFirstShotHint =>
      active &&
      !endless &&
      hunt == null &&
      level == 1 &&
      (profile.stars[1] ?? 0) == 0 &&
      phase == Phase.playing &&
      embeds == 0 &&
      bolt == null;
  bool get firstShotReady {
    final flightTime = (_launchY - center.dy - radius) / _boltSpeed;
    final endAngle = angle + stage.speed * flightTime;
    return cooldown <= 0 &&
        pins.every(
          (pin) =>
              angleGap(
                endAngle + pin.angle,
                math.pi / 2 + stage.speed * flightTime / 2,
              ).abs() >
              .16 + stage.speed * flightTime / 2,
        );
  }

  bool get active => !paused && !backgrounded;
  void updateHud() {
    hud.value++;
  }

  bool startCampaign(int n) {
    final wasPlaying = _startedPlaying;
    _startedPlaying = true;
    if (!profile.enterStage(n)) {
      _startedPlaying = wasPlaying;
      return false;
    }
    campaignRetries = isCampaignRetry(n) ? campaignRetries + 1 : 0;
    endless = false;
    hunt = null;
    level = n;
    score = 0;
    _setup(Stage(n));
    return true;
  }

  void startEndless() {
    _startedPlaying = true;
    endless = true;
    hunt = null;
    wave = 1;
    hearts = 3;
    score = 0;
    continued = false;
    _setup(Stage(wave, endless: true));
    profile.bestWave = math.max(profile.bestWave, wave);
    unawaited(profile.save());
  }

  void startHunt(int puzzle) {
    _startedPlaying = true;
    endless = false;
    huntRetries = isHuntRetry(puzzle) ? huntRetries + 1 : 0;
    huntNumber = puzzle;
    final layout = huntPuzzles[puzzle - 1];
    hunt = layout;
    huntHits.clear();
    score = 0;
    _setup(Stage.hunt(puzzle, layout));
    rimGems.clear();
  }

  void _setup(Stage blueprint, {bool carryFever = false}) {
    stage = blueprint;
    phase = Phase.playing;
    angle = 0;
    reverseTravel = 0;
    shieldAngle = 0;
    time = 0;
    elapsedStage = 0;
    remaining = stage.arrows;
    embeds = 0;
    lastImpact = -1;
    lastCrash = -1;
    hitPin = null;
    hitShieldStart = null;
    nearMisses = 0;
    rating = 0;
    reward = 0;
    bolt = null;
    freeze = 0;
    cooldown = .25;
    nextWave = 0;
    shake = 0;
    if (!carryFever) {
      charge = 0;
      fever = 0;
    }
    pins.clear();
    rimGems.clear();
    sparks.clear();
    labels.clear();
    // Deterministic, asymmetric layouts; each stage starts with a short cooldown.
    final seeded = math.Random(stage.number * 71);
    for (var i = 0; i < stage.pins; i++) {
      pins.add(
        Pin(
          wrap(-math.pi + i * tau / stage.pins + seeded.nextDouble() * .14),
          skins.first,
        ),
      );
    }
    for (var i = 0; i < 3; i++) {
      rimGems.add(RimGem(i * tau / 3 + .45));
    }
    _last = null;
    _accumulator = 0;
    updateHud();
    notifyListeners();
  }

  void tick(Duration elapsed) {
    final previous = _last;
    _last = elapsed;
    if (previous == null || !active) return;
    // Discard long suspension gaps instead of replaying minutes of physics.
    final delta = ((elapsed - previous).inMicroseconds / 1000000).clamp(
      0.0,
      .1,
    );
    _accumulator += delta;
    const step = 1 / 240;
    if (_accumulator < step) return;
    final needsPaint =
        phase == Phase.playing ||
        sparks.isNotEmpty ||
        labels.isNotEmpty ||
        shake > 0;
    while (_accumulator >= step) {
      _accumulator -= step;
      _step(step);
    }
    feverMeter.value = (feverFraction * 50).floor();
    if (needsPaint) {
      if (profile.activeArenaEffect != ArenaEffect.still) {
        backdropFrame.value = (clock * 30).floor();
      }
      notifyListeners();
    }
  }

  void _step(double dt) {
    clock += dt;
    shake = math.max(0, shake - dt * 35);
    for (final p in sparks) {
      p.life -= dt * 2.2;
      p.position += p.velocity * dt;
      p.velocity += Offset(0, 180 * dt);
    }
    sparks.removeWhere((p) => p.life <= 0);
    for (final label in labels) {
      label.life -= dt;
      label.position -= Offset(0, 28 * dt);
    }
    labels.removeWhere((l) => l.life <= 0);
    if (freeze > 0) {
      freeze = math.max(0, freeze - dt);
      return;
    }
    if (phase != Phase.playing) return;
    if (nextWave > 0) {
      nextWave -= dt;
      if (nextWave <= 0) {
        wave++;
        profile.bestWave = math.max(profile.bestWave, wave);
        unawaited(profile.save());
        _setup(Stage(wave, endless: true), carryFever: true);
      }
      return;
    }
    cooldown = math.max(0, cooldown - dt);
    if (fever > 0) {
      fever = math.max(0, fever - dt);
    } else {
      charge = math.max(0, charge - dt * .065);
    }
    final simDt = dt * (fever > 0 ? .48 : 1);
    time += simDt;
    elapsedStage += dt;
    var speed = stage.speed;
    if (stage.overclock) speed *= 1 + math.min(4, embeds ~/ 3) * .07;
    switch (stage.motion) {
      case Motion.constant:
        break;
      case Motion.pulse:
        speed *= 1.05 + .55 * math.sin(time * 2.4);
        break;
      case Motion.reverse:
        break;
      case Motion.staccato:
        speed *= time % 1.8 < 1.25 ? .28 : 2.15;
        break;
    }
    if (stage.motion == Motion.reverse) {
      reverseTravel = (reverseTravel + speed * simDt) % (2 * tau);
      angle = wrap(tau - (tau - reverseTravel).abs());
    } else {
      angle = wrap(angle + speed * simDt);
    }
    shieldAngle = stage.counter
        ? wrap(shieldAngle - (speed.abs() * .72 + .35) * simDt)
        : angle;
    final shot = bolt;
    if (shot == null) return;
    final before = Offset(shot.x, shot.y);
    shot.y -= _boltSpeed * simDt;
    final tip = Offset(shot.x, shot.y), tail = Offset(shot.x, shot.y + 38);
    // The same radial segments, arc spans and radii are used by the painter.
    for (var i = 0; i < pins.length; i++) {
      final a = angle + pins[i].angle;
      final p = center + radial(a, radius - 2);
      final q = center + radial(a, radius + 64);
      if (segmentDistance(tip, tail, p, q) < 6.5) {
        hitPin = (p, q);
        _crash('Hit an embedded arrow', pinIndex: i);
        return;
      }
    }
    for (var i = 0; i < stage.shields; i++) {
      final start = shieldAngle + .35 + i * tau / stage.shields;
      if (hitsArc(
        tip,
        tail,
        center,
        shieldRadius,
        start,
        stage.boss ? .48 : .36,
      )) {
        _crash('Laser shield blocked the shot', shieldStart: start);
        return;
      }
    }
    for (final gem in rimGems) {
      final position = center + radial(angle + gem.angle, radius + 86);
      if (!gem.taken && pointSegment(position, before, tip) < 15) {
        gem.taken = true;
        final amount = fever > 0 ? 10 : 5;
        profile.gems += amount;
        unawaited(profile.save());
        _label(position, '+$amount 💎', gold);
        _burst(position, gold, 14);
      }
    }
    // Arrow remains vertical at its launch x even while the wheel drifts.
    final dx = shot.x - center.dx;
    if (dx.abs() <= radius) {
      final contactY = center.dy + math.sqrt(radius * radius - dx * dx);
      if (shot.y <= contactY && before.dy >= center.dy) {
        _embed(Offset(shot.x, contactY));
        return;
      }
    }
    if (shot.y < -50) _crash('Missed the drifting core');
  }

  void shoot() {
    if (!active ||
        phase != Phase.playing ||
        nextWave > 0 ||
        freeze > 0 ||
        cooldown > 0 ||
        bolt != null ||
        remaining <= 0) {
      return;
    }
    _startedPlaying = true;
    if (hunt == null && fever <= 0) {
      charge = (charge + (clock - lastShot < .95 ? .26 : .1)).clamp(0.0, 1.0);
      if (charge >= 1) {
        fever = 3.2;
        charge = 0;
        _label(const Offset(210, 470), 'GOLDEN FEVER · 2× GEMS', gold);
      }
    }
    lastShot = clock;
    remaining--;
    bolt = Bolt(210, _launchY);
    cooldown = .12;
    _haptic();
    playSound('launch');
    updateHud();
  }

  void _embed(Offset point) {
    final hitAngle = math.atan2(point.dy - center.dy, point.dx - center.dx);
    if (hunt case final layout?) {
      final index = layout.targets.indexWhere(
        (target) => angleGap(target + angle, hitAngle).abs() <= .16,
      );
      final hit =
          index >= 0 &&
          !huntHits.contains(index) &&
          (!layout.ordered || index == huntHits.length);
      if (hit) huntHits.add(index);
      _burst(point, hit ? gold : Colors.white54, hit ? 14 : 5);
      playSound(hit ? 'hit' : 'miss');
      _finishHuntShot(hit ? '' : 'Missed the gold target');
      return;
    }
    var nearest = math.pi;
    for (final pin in pins) {
      nearest = math.min(nearest, angleGap(angle + pin.angle, hitAngle).abs());
    }
    final close = nearest < .30;
    if (close) {
      nearMisses++;
      score += 15;
      _burst(point + radial(hitAngle, 35), cyan, 14, electric: true);
      _label(point + const Offset(40, 16), 'CLOSE +15', cyan);
    }
    pins.add(Pin(wrap(hitAngle - angle), profile.skin));
    bolt = null;
    embeds++;
    lastImpact = clock;
    score += fever > 0 ? 20 : 10;
    freeze = .026;
    shake = 1.8;
    _burst(point, color, 10);
    _haptic();
    playSound(remaining == 0 ? 'win' : 'hit');
    profile.bestScore = math.max(profile.bestScore, score);
    // Persist score at event boundaries, never on a frame-by-frame basis.
    unawaited(profile.save());
    if (remaining == 0) _victory();
    updateHud();
  }

  void _crash(String reason, {int? pinIndex, double? shieldStart}) {
    lastCrash = clock;
    if (pinIndex == null) hitPin = null;
    hitShieldStart = shieldStart;
    final position = bolt == null ? center : Offset(bolt!.x, bolt!.y);
    bolt = null;
    shake = 13;
    freeze = .13;
    _burst(position, red, 32, electric: true);
    failure = reason;
    _haptic(heavy: true);
    playSound('miss');
    if (hunt != null) {
      _finishHuntShot(reason);
      return;
    } else if (endless) {
      hearts--;
      if (hearts > 0) {
        remaining++;
        cooldown = .65;
        if (pinIndex != null) pins.removeAt(pinIndex);
        _label(const Offset(210, 475), '$hearts HEARTS · KEEP GOING', red);
      } else {
        phase = Phase.lost;
      }
    } else {
      phase = Phase.lost;
    }
    profile.bestScore = math.max(profile.bestScore, score);
    unawaited(profile.save());
    updateHud();
  }

  void _finishHuntShot(String reason) {
    final layout = hunt!;
    bolt = null;
    lastImpact = clock;
    if (huntHits.length == layout.targets.length) {
      phase = Phase.won;
      rating = layout.shots - remaining == layout.targets.length ? 2 : 1;
      reward = profile.clearHunt(huntNumber, rating);
      playSound('win');
    } else if (remaining == 0) {
      phase = Phase.lost;
      failure =
          'Out of arrows · ${huntHits.length} of ${layout.targets.length} targets hit';
    } else if (reason.isNotEmpty) {
      _label(const Offset(210, 470), reason, Colors.white70);
    }
    updateHud();
  }

  void _victory() {
    reward = (stage.boss ? 45 : 15) * (fever > 0 ? 2 : 1);
    profile.gems += reward;
    _burst(center, gold, 48);
    if (endless) {
      nextWave = .85;
      freeze = .05;
      _label(const Offset(210, 470), 'WAVE $wave CLEAR · +$reward 💎', gold);
    } else {
      phase = Phase.won;
      rating = elapsedStage <= stage.arrows * 2.4
          ? 3
          : (elapsedStage <= stage.arrows * 4 ? 2 : 1);
      profile.recordCampaignClear(level);
      profile.stars[level] = math.max(profile.stars[level] ?? 0, rating);
      if (level == profile.unlocked) {
        profile.unlocked = math.min(250, level + 1);
      }
      if (level == 5) profile.owned.add('saw');
      if (level == 10) profile.owned.add('chrono');
      if (level == 250) profile.owned.add('omega');
    }
    unawaited(profile.save());
    updateHud();
  }

  void continueEndless() {
    if (!endless ||
        phase != Phase.lost ||
        (continued && !profile.testEdition)) {
      return;
    }
    continued = true;
    hearts = 3;
    remaining++;
    bolt = null;
    // Clear the firing corridor so a rewarded continue has a fair restart.
    pins.removeWhere((p) => angleGap(angle + p.angle, math.pi / 2).abs() < .5);
    phase = Phase.playing;
    cooldown = .8;
    freeze = 0;
    updateHud();
  }

  void playSound(String cue) {
    if (profile.sound &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_androidSound('play', cue));
    }
  }

  void stopSound() {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      unawaited(_androidSound('stop'));
    }
  }

  void _haptic({bool heavy = false}) {
    if (profile.haptics && !kIsWeb) unawaited(_playHaptic(heavy));
  }

  Future<void> _playHaptic(bool heavy) async {
    try {
      if (defaultTargetPlatform == TargetPlatform.android) {
        await const MethodChannel(
          'orbit_arrow/haptics',
        ).invokeMethod<void>('pulse', heavy);
      } else {
        await (heavy
            ? HapticFeedback.heavyImpact()
            : HapticFeedback.selectionClick());
      }
    } on MissingPluginException {
      // Keep feedback optional on platforms without haptics.
    } on PlatformException {
      // Vibrator availability never affects gameplay.
    }
  }

  void _burst(Offset p, Color color, int count, {bool electric = false}) {
    for (var i = 0; i < count && sparks.length < 180; i++) {
      sparks.add(
        Spark(
          p,
          radial(random.nextDouble() * tau, 45 + random.nextDouble() * 210),
          color,
          electric: electric,
        ),
      );
    }
  }

  void _label(Offset p, String text, Color color) {
    labels.add(FloatLabel(p, text, color));
  }

  void resetClock() {
    _last = null;
    _accumulator = 0;
  }

  @override
  void dispose() {
    profile.removeListener(_refreshResumeStage);
    hud.dispose();
    feverMeter.dispose();
    backdropFrame.dispose();
    super.dispose();
  }
}

// Capsule-vs-capsule collision, plus exact circle intersections for laser arcs.
// The fixed substeps bound projectile travel to <5 arena pixels per step.
double pointSegment(Offset p, Offset a, Offset b) {
  final ab = b - a;
  final length = ab.distanceSquared;
  if (length == 0) return (p - a).distance;
  final ap = p - a;
  final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / length).clamp(0.0, 1.0);
  return (p - (a + ab * t)).distance;
}

double _cross(Offset a, Offset b) => a.dx * b.dy - a.dy * b.dx;
double segmentDistance(Offset a, Offset b, Offset c, Offset d) {
  final r = b - a, s = d - c;
  final cross = _cross(r, s);
  if (cross.abs() > .00001) {
    final t = _cross(c - a, s) / cross, u = _cross(c - a, r) / cross;
    if (t >= 0 && t <= 1 && u >= 0 && u <= 1) return 0;
  }
  return math.min(
    math.min(pointSegment(a, c, d), pointSegment(b, c, d)),
    math.min(pointSegment(c, a, b), pointSegment(d, a, b)),
  );
}

bool hitsArc(
  Offset a,
  Offset b,
  Offset center,
  double radius,
  double start,
  double span,
) {
  // Test both edges of the 8 px annulus and both shaft endpoints.
  bool inArc(Offset p) =>
      wrap(math.atan2(p.dy - center.dy, p.dx - center.dx) - start) <= span;
  for (final p in [a, b]) {
    if (((p - center).distance - radius).abs() < 5 && inArc(p)) return true;
  }
  final d = b - a, f = a - center;
  final aa = d.distanceSquared;
  if (aa == 0) return false;
  final bb = 2 * (f.dx * d.dx + f.dy * d.dy);
  for (final rr in [radius - 5, radius, radius + 5]) {
    final cc = f.distanceSquared - rr * rr;
    final disc = bb * bb - 4 * aa * cc;
    if (disc < 0) continue;
    for (final sign in [-1, 1]) {
      final t = (-bb + sign * math.sqrt(disc)) / (2 * aa);
      if (t >= 0 && t <= 1 && inArc(a + d * t)) return true;
    }
  }
  return false;
}

Future<void> _androidSound(String action, [String? cue]) async {
  try {
    await const MethodChannel(
      'orbit_arrow/sound',
    ).invokeMethod<void>(action, cue);
  } on MissingPluginException {
    // Sound is an optional Android integration.
  } on PlatformException {
    // Keep the game playable if device audio is unavailable.
  }
}

class OrbitApp extends StatelessWidget {
  final Profile profile;
  final Future<void>? startup;
  final Future<void>? soundReady;
  final CommerceHooks commerce;
  const OrbitApp({
    super.key,
    required this.profile,
    this.startup,
    this.soundReady,
    this.commerce = const CommerceHooks(),
  });
  static final _dark = ThemeData(
    brightness: Brightness.dark,
    scaffoldBackgroundColor: ink,
    colorScheme: const ColorScheme.dark(
      primary: cyan,
      secondary: gold,
      surface: Color(0xFF111B30),
    ),
    useMaterial3: true,
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        textStyle: const TextStyle(
          fontWeight: FontWeight.w800,
          letterSpacing: .8,
        ),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: profile.testEdition ? 'Orbit Arrow Test' : 'Orbit Arrow: Overdrive',
    debugShowCheckedModeBanner: false,
    theme: _dark,
    home: startup == null
        ? GameScreen(profile: profile, commerce: commerce)
        : OrbitSplash(
            profile: profile,
            startup: startup!,
            soundReady: soundReady,
            child: GameScreen(profile: profile, commerce: commerce),
          ),
  );
}

class OrbitSplash extends StatefulWidget {
  const OrbitSplash({
    super.key,
    required this.profile,
    required this.startup,
    required this.child,
    this.soundReady,
  });
  final Profile profile;
  final Future<void> startup;
  final Future<void>? soundReady;
  final Widget child;

  @override
  State<OrbitSplash> createState() => _OrbitSplashState();
}

class _OrbitSplashState extends State<OrbitSplash>
    with SingleTickerProviderStateMixin {
  late final AnimationController _flight;
  bool _soundReady = false;
  bool _impactPlayed = false;
  bool get _android =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    _flight =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 1080),
          )
          ..addListener(_onFlight)
          ..addStatusListener((status) {
            if (status == AnimationStatus.completed) setState(() {});
          });
    _flight.forward();
    if (_android) {
      if (widget.soundReady case final ready?) {
        unawaited(ready.then((_) => _prepareSound()));
      } else {
        _prepareSound();
      }
    }
  }

  void _prepareSound() {
    if (!mounted || !widget.profile.sound || _impactPlayed) return;
    _soundReady = true;
    unawaited(_androidSound('preload'));
  }

  void _onFlight() {
    if (_impactPlayed || _flight.value < _OrbitMark.impactTime) return;
    _impactPlayed = true;
    if (_soundReady && widget.profile.sound) {
      unawaited(_androidSound('play', 'hit'));
    }
  }

  @override
  void dispose() {
    _flight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<void>(
    future: widget.startup,
    builder: (context, snapshot) =>
        _flight.isCompleted && snapshot.connectionState == ConnectionState.done
        ? widget.child
        : splash(),
  );

  Widget splash() => Scaffold(
    body: DecoratedBox(
      decoration: const BoxDecoration(
        gradient: RadialGradient(radius: .85, colors: [Color(0xFF172743), ink]),
      ),
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedBuilder(
                  animation: _flight,
                  builder: (context, _) => CustomPaint(
                    size: const Size.square(188),
                    painter: _OrbitMark(progress: _flight.value),
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  'ORBIT ARROW',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 3,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'OVERDRIVE',
                  style: TextStyle(
                    color: cyan,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 5,
                  ),
                ),
                const SizedBox(height: 32),
                const SizedBox(
                  width: 108,
                  child: LinearProgressIndicator(
                    minHeight: 2,
                    color: cyan,
                    semanticsLabel: 'Loading game',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _OrbitMark extends CustomPainter {
  const _OrbitMark({this.progress});
  static const impactTime = .60;
  final double? progress;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    canvas.scale(size.width / 128, size.height / 128);
    if (progress case final flight?) {
      _paintLaunch(canvas, flight);
      canvas.restore();
      return;
    }
    const center = Offset(64, 64);
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5;
    canvas.drawCircle(center, 49, ring..color = const Color(0xFF345778));
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 42),
      -.6,
      4.7,
      false,
      ring
        ..color = cyan
        ..strokeWidth = 4,
    );
    final arrow = Path()
      ..moveTo(64, 24)
      ..lineTo(83, 55)
      ..lineTo(69, 51)
      ..lineTo(69, 99)
      ..lineTo(59, 99)
      ..lineTo(59, 51)
      ..lineTo(45, 55)
      ..close();
    canvas.drawPath(arrow, Paint()..color = cyan);
    canvas.drawCircle(const Offset(104, 53), 5, Paint()..color = gold);
    canvas.restore();
  }

  void _paintLaunch(Canvas canvas, double progress) {
    const center = Offset(64, 46);
    const radius = 38.0;
    const contact = Offset(64, 84);
    final travel = Curves.easeIn.transform(
      (progress / impactTime).clamp(0.0, 1.0),
    );
    final tip = Offset(64, 140 - 56 * travel);
    final impact = ((progress - impactTime) / (1 - impactTime)).clamp(0.0, 1.0);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2
      ..color = const Color(0xFF345778);
    canvas.drawCircle(center, 45, paint);
    paint
      ..strokeWidth = 3
      ..color = progress >= impactTime ? Color.lerp(gold, cyan, impact)! : cyan;
    canvas.drawCircle(center, radius, paint);
    canvas.drawCircle(center + radial(progress * 2 - .8, 45), 3, paint);

    paint.color = cyan.withValues(alpha: .35);
    canvas.drawLine(
      tip + const Offset(0, 26),
      tip + const Offset(0, 44),
      paint,
    );
    paint.color = cyan;
    canvas.drawLine(tip + const Offset(0, 4), tip + const Offset(0, 28), paint);
    paint.style = PaintingStyle.fill;
    canvas.drawPath(
      Path()
        ..moveTo(tip.dx, tip.dy)
        ..relativeLineTo(7, 12)
        ..relativeLineTo(-7, -3)
        ..relativeLineTo(-7, 3)
        ..close(),
      paint,
    );
    if (progress >= impactTime) {
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..color = gold.withValues(alpha: 1 - impact);
      canvas.drawCircle(contact, 4 + impact * 23, paint);
      for (var i = 0; i < 6; i++) {
        final direction = i * tau / 6;
        canvas.drawLine(
          contact + radial(direction, 7 + impact * 25),
          contact + radial(direction, 11 + impact * 32),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _OrbitMark oldDelegate) =>
      oldDelegate.progress != progress;
}

Offset _campaignPoint(int index) {
  final column = index < 5 ? index : 9 - index;
  return Offset(
    38 + column * 71.0,
    (index < 5 ? 45.0 : 130.0) + (column.isEven ? 5 : -5),
  );
}

class _CampaignRoute extends CustomPainter {
  const _CampaignRoute(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final route = Path()..moveTo(_campaignPoint(0).dx, _campaignPoint(0).dy);
    for (var index = 1; index < 10; index++) {
      final point = _campaignPoint(index);
      route.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(
      route,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round
        ..strokeWidth = 3
        ..color = color.withValues(alpha: .35),
    );
  }

  @override
  bool shouldRepaint(covariant _CampaignRoute oldDelegate) =>
      oldDelegate.color != color;
}

class GameScreen extends StatefulWidget {
  final Profile profile;
  final CommerceHooks commerce;
  const GameScreen({super.key, required this.profile, required this.commerce});
  @override
  State<GameScreen> createState() => _GameScreenState();
}

class _GameScreenState extends State<GameScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final OrbitGame game;
  late final OrbitPainter _arenaPainter;
  late final _LiveArenaBackdrop _backdropPainter;
  late final Ticker ticker;
  final FocusNode keyboard = FocusNode(debugLabel: 'Orbit controls');
  bool modal = false, manualPause = false, busy = false;
  bool awaitingStart = true;
  bool _resumeCurrentCampaign = false;
  int? mapPage;
  Key? _gemRewardAnimation;
  Profile get profile => widget.profile;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    game = OrbitGame(profile)..paused = true;
    _arenaPainter = OrbitPainter(game);
    _backdropPainter = _LiveArenaBackdrop(game);
    ticker = createTicker(game.tick)..start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final backgrounded = state != AppLifecycleState.resumed;
    if (backgrounded && !game.backgrounded) {
      unawaited(profile.save());
      // Full-screen ads can temporarily take Android focus.
      if (!busy && !awaitingStart && game.phase == Phase.playing) {
        manualPause = true;
      }
    }
    game.backgrounded = backgrounded;
    _syncPlayback();
    if (mounted) setState(() {});
  }

  void _syncPlayback() {
    game.paused = awaitingStart || manualPause || modal || busy;
    game.resetClock();
  }

  void _setAdBusy(bool value) {
    setState(() {
      busy = value;
      _syncPlayback();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ticker.dispose();
    keyboard.dispose();
    _arenaPainter.dispose();
    game.dispose();
    super.dispose();
  }

  void message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  void togglePause() {
    if (modal || awaitingStart || busy) return;
    setState(() {
      manualPause = !manualPause;
      _syncPlayback();
    });
    keyboard.requestFocus();
  }

  void startPlaying() {
    if (modal || busy) return;
    setState(() {
      awaitingStart = false;
      _resumeCurrentCampaign = false;
      manualPause = false;
      _syncPlayback();
    });
    keyboard.requestFocus();
  }

  void backToMap() {
    if (modal || busy) return;
    setState(() {
      _resumeCurrentCampaign =
          !game.endless && game.hunt == null && game.phase == Phase.playing;
      if (!_resumeCurrentCampaign) {
        game.endless = false;
        game.hunt = null;
        game.level = game._resumeStage;
        game._setup(Stage(game.level));
      }
      mapPage = null;
      awaitingStart = true;
      manualPause = false;
      _syncPlayback();
    });
  }

  void playCampaignSelection(int stage) {
    if (_resumeCurrentCampaign && stage == game.level) {
      startPlaying();
    } else {
      unawaited(openStage(stage));
    }
  }

  Future<void> sheet(
    String title,
    Widget Function(BuildContext, StateSetter) content,
  ) async {
    if (modal || busy) return;
    modal = true;
    _syncPlayback();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, update) => PopScope(
          canPop: !busy,
          child: AlertDialog(
            title: Text(
              title,
              style: const TextStyle(
                fontWeight: FontWeight.w900,
                letterSpacing: 1,
              ),
            ),
            content: SizedBox(width: 480, child: content(context, update)),
            actions: [
              TextButton(
                onPressed: busy ? null : () => Navigator.pop(dialogContext),
                child: const Text('CLOSE'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    modal = false;
    _syncPlayback();
    setState(() {});
    keyboard.requestFocus();
  }

  Future<void> settings() {
    ArenaTheme? preview;
    ArenaEffect? previewEffect;
    return sheet(
      'SETTINGS',
      (context, update) => SingleChildScrollView(
        child: ListenableBuilder(
          listenable: profile,
          builder: (context, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (orbitAdsTestApk)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('VIP Preview'),
                  subtitle: const Text('Try VIP perks in this test session.'),
                  value: profile.vipPreview,
                  onChanged: profile.setVipPreview,
                ),
              if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Sound'),
                  value: profile.sound,
                  onChanged: (enabled) {
                    profile.sound = enabled;
                    if (enabled) {
                      game.playSound('hit');
                    } else {
                      game.stopSound();
                    }
                    unawaited(profile.save());
                  },
                ),
              if (!kIsWeb &&
                  (defaultTargetPlatform == TargetPlatform.android ||
                      defaultTargetPlatform == TargetPlatform.iOS))
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Vibration'),
                  value: profile.haptics,
                  onChanged: (enabled) {
                    profile.haptics = enabled;
                    game._haptic(heavy: true);
                    unawaited(profile.save());
                  },
                ),
              const SizedBox(height: 16),
              Text(
                'Arena background',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                height: 100,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: TweenAnimationBuilder<double>(
                    key: ValueKey((
                      preview ?? profile.activeArenaTheme,
                      previewEffect ?? profile.activeArenaEffect,
                    )),
                    tween: Tween(begin: 0, end: 4),
                    duration: const Duration(seconds: 4),
                    builder: (context, clock, child) => CustomPaint(
                      painter: _ArenaBackdrop(
                        preview ?? profile.activeArenaTheme,
                        previewEffect ?? profile.activeArenaEffect,
                        clock: clock,
                      ),
                      child: child,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        CustomPaint(
                          size: const Size.square(72),
                          painter: WheelPreview(profile.equippedWheel),
                        ),
                        const SizedBox(width: 10),
                        CustomPaint(
                          size: const Size(36, 48),
                          painter: SkinPreview(profile.skin),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final theme in ArenaTheme.values)
                    ChoiceChip(
                      avatar: profile.ownsArenaTheme(theme)
                          ? CircleAvatar(backgroundColor: theme.glow)
                          : const Icon(Icons.lock_outline, size: 15),
                      label: Text(theme.label),
                      selected: (preview ?? profile.activeArenaTheme) == theme,
                      onSelected: (_) {
                        update(() => preview = theme);
                        profile.selectArenaTheme(theme);
                      },
                    ),
                ],
              ),
              if (preview case final theme? when !profile.ownsArenaTheme(theme))
                arenaUnlock(
                  theme.label,
                  theme.gemPrice,
                  () => profile.selectArenaTheme(theme, buy: true),
                ),
              const SizedBox(height: 16),
              Text(
                'Background effect',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final effect in ArenaEffect.values)
                    ChoiceChip(
                      avatar: profile.ownsArenaEffect(effect)
                          ? null
                          : const Icon(Icons.lock_outline, size: 15),
                      label: Text(effect.label),
                      selected:
                          (previewEffect ?? profile.activeArenaEffect) ==
                          effect,
                      onSelected: (_) {
                        update(() => previewEffect = effect);
                        profile.selectArenaEffect(effect);
                      },
                    ),
                ],
              ),
              if (previewEffect case final effect?
                  when !profile.ownsArenaEffect(effect))
                arenaUnlock(
                  effect.label,
                  effect.gemPrice,
                  () => profile.selectArenaEffect(effect, buy: true),
                ),
              if (!profile.testEdition) restoreVipButton(context, update),
            ],
          ),
        ),
      ),
    );
  }

  Widget arenaUnlock(String name, int? price, bool Function() buy) {
    if (price == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          '$name · VIP exclusive',
          style: const TextStyle(color: gold),
        ),
      );
    }
    return OutlinedButton(
      onPressed: profile.gems < price ? null : () => buy(),
      child: Text('Unlock $name · $price gems'),
    );
  }

  Future<void> armory() => sheet(
    'ARROW ARMORY',
    (context, update) => DefaultTabController(
      length: 2,
      child: SizedBox(
        height: math.min(510.0, MediaQuery.sizeOf(context).height * .65),
        child: ListenableBuilder(
          listenable: profile,
          builder: (context, _) => Column(
            children: [
              gemBalance(),
              if (canOfferGemAd)
                gemAdButton(
                  () => claimRewardedGems(
                    refresh: () {
                      if (context.mounted) update(() {});
                    },
                  ),
                ),
              const TabBar(
                tabs: [
                  Tab(text: 'Arrows'),
                  Tab(text: 'Wheels'),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    ListView(
                      children: [
                        for (final skin in skins)
                          _armoryItem(
                            name: skin.name,
                            hint: profile.ownsArrow(skin)
                                ? (profile.vip || profile.vipPreview
                                      ? 'Included with VIP'
                                      : 'Owned')
                                : skin.unlock,
                            color: skin.color,
                            preview: CustomPaint(
                              size: const Size(36, 48),
                              painter: SkinPreview(skin),
                            ),
                            label: profile.equipped == skin.id
                                ? 'EQUIPPED'
                                : profile.ownsArrow(skin)
                                ? 'EQUIP'
                                : skin.price > 0
                                ? '${skin.price} 💎'
                                : skin.id == 'royal'
                                ? 'VIP ONLY'
                                : 'LOCKED',
                            action:
                                profile.equipped == skin.id ||
                                    (!profile.ownsArrow(skin) &&
                                        (skin.price == 0 ||
                                            profile.gems < skin.price))
                                ? null
                                : () {
                                    profile.equipArrow(skin);
                                  },
                          ),
                      ],
                    ),
                    ListView(
                      children: [
                        for (final wheel in WheelSkin.values)
                          _armoryItem(
                            name: wheel.label,
                            hint: profile.ownsWheel(wheel)
                                ? (profile.vip || profile.vipPreview
                                      ? 'Included with VIP'
                                      : 'Owned')
                                : wheel.vipOnly
                                ? 'VIP exclusive'
                                : '${wheel.price} gems',
                            color: wheel.tint,
                            preview: CustomPaint(
                              size: const Size.square(48),
                              painter: WheelPreview(wheel),
                            ),
                            label: profile.equippedWheel == wheel
                                ? 'EQUIPPED'
                                : profile.ownsWheel(wheel)
                                ? 'EQUIP'
                                : wheel.vipOnly
                                ? 'VIP ONLY'
                                : '${wheel.price} 💎',
                            action:
                                profile.equippedWheel == wheel ||
                                    (!profile.ownsWheel(wheel) &&
                                        (wheel.vipOnly ||
                                            profile.gems < wheel.price))
                                ? null
                                : () {
                                    profile.equipWheel(wheel);
                                  },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _armoryItem({
    required String name,
    required String hint,
    required Color color,
    required Widget preview,
    required String label,
    required VoidCallback? action,
  }) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        children: [
          Row(
            children: [
              preview,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: TextStyle(
                        color: color,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      hint,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton(onPressed: action, child: Text(label)),
          ),
        ],
      ),
    ),
  );

  bool get canOfferGemAd =>
      !profile.fullAccess && widget.commerce.rewardedGems != null;

  Widget gemAdButton(VoidCallback onPressed) {
    final remaining = profile.gemClaimsLeft(DateTime.now());
    return TextButton(
      onPressed: busy || remaining <= 0 ? null : onPressed,
      child: Text(
        remaining <= 0
            ? 'DAILY GEM LIMIT REACHED'
            : 'WATCH AD · +$rewardedGemAmount GEMS',
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
    );
  }

  Widget gemBalance() => Builder(
    builder: (context) => Stack(
      clipBehavior: Clip.none,
      children: [
        Text(
          profile.vip || profile.vipPreview ? '∞ VIP' : '${profile.gems} 💎',
          style: TextStyle(
            color: Theme.of(context).colorScheme.secondary,
            fontWeight: FontWeight.w800,
          ),
        ),
        if (_gemRewardAnimation != null && !manualPause)
          Positioned(
            top: 14,
            right: 0,
            child: IgnorePointer(
              child: TweenAnimationBuilder<double>(
                key: _gemRewardAnimation,
                onEnd: () => setState(() => _gemRewardAnimation = null),
                tween: Tween(begin: 0.0, end: 1.0),
                duration: const Duration(milliseconds: 1000),
                builder: (context, progress, child) => Transform.translate(
                  offset: Offset(0, 12 * (1 - progress)),
                  child: Opacity(
                    opacity: (1 - progress).clamp(0.0, 1.0),
                    child: child,
                  ),
                ),
                child: const Text(
                  '+$rewardedGemAmount',
                  style: TextStyle(color: gold, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ),
      ],
    ),
  );

  Future<void> claimRewardedGems({VoidCallback? refresh}) async {
    final showAd = widget.commerce.rewardedGems;
    if (busy ||
        showAd == null ||
        !canOfferGemAd ||
        profile.gemClaimsLeft(DateTime.now()) <= 0) {
      return;
    }
    _setAdBusy(true);
    refresh?.call();
    try {
      if (await showAd()) {
        if (profile.grantRewardedGems(DateTime.now()) && mounted) {
          setState(() => _gemRewardAnimation = UniqueKey());
          message('+$rewardedGemAmount gems added!');
        }
      } else if (mounted) {
        message('Ad unavailable or incomplete. Try again shortly.');
      }
    } catch (_) {
      if (mounted) message('Ad unavailable. Try again shortly.');
    } finally {
      if (mounted) {
        _setAdBusy(false);
        refresh?.call();
      }
    }
  }

  Future<void> store() {
    final price = profile.fullAccess ? null : widget.commerce.vipPrice?.call();
    return sheet(
      profile.testEdition ? 'ORBIT ARROW TEST' : 'VIP PASS',
      (context, update) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              profile.testEdition
                  ? 'Test edition · all 250 stages and all skins are unlocked.'
                  : 'One-time VIP pass',
            ),
            const SizedBox(height: 12),
            const Text(
              'Ad-free play, free stage entry, all Armory arrows and wheels, and customizable arena colors and effects. Includes Royal Comet and Royal Orbit.',
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: busy || profile.fullAccess
                  ? null
                  : () async {
                      busy = true;
                      update(() {});
                      try {
                        if (await widget.commerce.purchase(vipProduct)) {
                          if (!profile.vip) {
                            await profile.applyProducts({vipProduct});
                          }
                          message('VIP unlocked.');
                        } else {
                          message(
                            'VIP purchase was not completed. If payment is pending, access unlocks after Google Play confirms it.',
                          );
                        }
                      } catch (_) {
                        message('Purchase could not be completed.');
                      } finally {
                        busy = false;
                        if (context.mounted) update(() {});
                      }
                    },
              child: FutureBuilder<String?>(
                future: price,
                builder: (_, snapshot) => Text(
                  profile.testEdition
                      ? 'TEST ACCESS ACTIVE'
                      : profile.vipPreview
                      ? 'VIP PREVIEW ACTIVE'
                      : profile.vip
                      ? 'VIP ACTIVE'
                      : snapshot.data == null
                      ? 'BUY VIP'
                      : 'BUY VIP · ${snapshot.data}',
                ),
              ),
            ),
            if (!profile.testEdition) restoreVipButton(context, update),
          ],
        ),
      ),
    );
  }

  Widget restoreVipButton(BuildContext context, StateSetter update) =>
      TextButton(
        onPressed: busy
            ? null
            : () async {
                busy = true;
                update(() {});
                try {
                  final restored = await widget.commerce.restore();
                  if (restored.contains(vipProduct)) {
                    if (!profile.vip) await profile.applyProducts(restored);
                    message('VIP restored.');
                  } else {
                    message('No VIP purchase could be restored.');
                  }
                } catch (_) {
                  message('Restore is unavailable. Try again later.');
                } finally {
                  busy = false;
                  if (context.mounted) update(() {});
                }
              },
        child: const Text('RESTORE VIP'),
      );

  bool get stageSkipOffered =>
      widget.commerce.rewardedStageSkip != null &&
      game.isCampaignRetry(game.level) &&
      game.campaignRetries >= 7 &&
      profile.canSkipStage(game.level, DateTime.now());

  Future<void> watchAdToSkipStage() async {
    final showAd = widget.commerce.rewardedStageSkip;
    if (busy || modal || showAd == null || !stageSkipOffered) {
      return;
    }
    final level = game.level;
    _setAdBusy(true);
    try {
      final earned = await showAd();
      if (!mounted) return;
      if (earned) _lastCampaignAd = DateTime.now();
      if (earned &&
          game.isCampaignRetry(level) &&
          profile.skipStage(level, DateTime.now())) {
        game.startCampaign(level + 1);
        awaitingStart = false;
        manualPause = false;
      } else {
        message('No skip earned. You can retry this stage.');
      }
    } catch (_) {
      if (mounted) message('Ad unavailable. You can retry this stage.');
    } finally {
      if (mounted) _setAdBusy(false);
    }
  }

  static const campaignAdCooldown = Duration(seconds: 90);
  DateTime? _lastCampaignAd;

  bool get campaignAdReady {
    final lastAd = _lastCampaignAd;
    return lastAd == null ||
        DateTime.now().difference(lastAd) >= campaignAdCooldown;
  }

  bool shouldShowRetryAd(int stage) =>
      game.retryAdDue(stage) &&
      campaignAdReady &&
      !(game.campaignRetries == 7 && stageSkipOffered);

  Future<void> openStage(int stage) async {
    if (busy || modal || !profile.canSelectStage(stage)) {
      return;
    }
    final price = profile.stagePrice(stage);
    if (profile.gems < price) {
      message('You need 5 gems. Replay a stage or play Endless to earn more.');
      return;
    }
    final retryAd = shouldShowRetryAd(stage);
    final progressionAd =
        !game.endless &&
        game.hunt == null &&
        stage >
            (awaitingStart && !_resumeCurrentCampaign
                ? profile.lastCampaign
                : game.level) &&
        profile.campaignAdDue &&
        campaignAdReady;
    if (retryAd || progressionAd) {
      _setAdBusy(true);
      try {
        var shown = false;
        try {
          shown = await widget.commerce.campaignAd?.call() ?? false;
        } catch (_) {
          // Advance using the house placement if a network ad is unavailable.
        }
        if (!mounted) return;
        if (!shown && !profile.fullAccess) {
          shown =
              await showDialog<bool>(
                context: context,
                barrierDismissible: false,
                builder: (dialogContext) => AlertDialog(
                  title: const Text('Orbit Arrow VIP'),
                  content: const Text(
                    'Play without ads or stage entry fees. VIP includes every Armory arrow and wheel, plus customizable arena colors and effects.',
                  ),
                  actions: [
                    FilledButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      child: Text(
                        retryAd ? 'CONTINUE TO RETRY' : 'CONTINUE TO STAGE',
                      ),
                    ),
                  ],
                ),
              ) ??
              true;
        }
        if (shown) {
          _lastCampaignAd = DateTime.now();
          if (progressionAd) profile.recordCampaignAd();
        }
      } finally {
        if (mounted) _setAdBusy(false);
      }
    }
    if (mounted && game.startCampaign(stage)) startPlaying();
  }

  Future<void> stages() async {
    int? selected;
    String? syncStatus;
    var syncing = false;
    final sync = profile.syncCampaignWithPlayGames;
    await sheet(
      'CAMPAIGN STAGES',
      (context, update) => ListenableBuilder(
        listenable: profile,
        builder: (context, _) => SizedBox(
          height: math.min(510.0, MediaQuery.sizeOf(context).height * .6),
          child: ListView.builder(
            itemCount: sync == null ? 5 : 6,
            itemBuilder: (context, index) {
              if (sync != null && index == 0) {
                return Column(
                  children: [
                    const Text(
                      'Reinstalled or cleared app data? Restore progress with the Play Games account you used before.',
                    ),
                    OutlinedButton(
                      onPressed: syncing
                          ? null
                          : () async {
                              update(() {
                                syncing = true;
                                syncStatus = null;
                              });
                              final synced = await sync();
                              if (!context.mounted) return;
                              update(() {
                                syncing = false;
                                syncStatus = synced
                                    ? 'Campaign synced with Google Play Games.'
                                    : 'Restore unavailable. Check your Play Games account and connection, then retry.';
                              });
                            },
                      child: Text(syncing ? 'RESTORING…' : 'RESTORE PROGRESS'),
                    ),
                    if (syncStatus != null) Text(syncStatus!),
                  ],
                );
              }
              final world = sync == null ? index : index - 1;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      '${world + 1}  ${worldNames[world].toUpperCase()}',
                      style: TextStyle(
                        color: worldColors[world],
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: List.generate(50, (index) {
                      final n = world * 50 + index + 1;
                      final available = profile.canSelectStage(n);
                      return SizedBox(
                        width: 62,
                        height: 57,
                        child: OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            padding: EdgeInsets.zero,
                            foregroundColor: available
                                ? worldColors[world]
                                : Colors.white30,
                          ),
                          onPressed: () {
                            if (!available) {
                              message(
                                'Clear stage ${profile.unlocked} to advance.',
                              );
                              return;
                            }
                            if (profile.gems < profile.stagePrice(n)) {
                              message('You need 5 gems to enter this stage.');
                              return;
                            }
                            selected = n;
                            Navigator.pop(context);
                          },
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                available ? '$n' : '🔒 $n',
                                style: const TextStyle(fontSize: 12),
                              ),
                              Text(
                                profile.stagePrice(n) > 0 && available
                                    ? '5 💎'
                                    : '★' * (profile.stars[n] ?? 0),
                                style: const TextStyle(
                                  color: gold,
                                  fontSize: 10,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );

    if (selected case final stage?) await openStage(stage);
  }

  Future<void> rewardedContinue() async {
    if (busy || (game.continued && !profile.testEdition)) {
      return;
    }
    _setAdBusy(true);
    try {
      final earned =
          profile.fullAccess || await widget.commerce.rewardedContinue();
      if (!mounted) return;
      if (earned) {
        game.continueEndless();
      } else {
        message('No reward earned. Try again or restart survival.');
      }
    } catch (_) {
      message('Ad unavailable. You can restart survival.');
    } finally {
      if (mounted) _setAdBusy(false);
    }
  }

  Widget button(String text, VoidCallback action, {Color? color}) => Builder(
    builder: (context) => TextButton(
      onPressed: action,
      style: TextButton.styleFrom(
        foregroundColor: Theme.of(context).brightness == Brightness.light
            ? color == gold
                  ? Theme.of(context).colorScheme.secondary
                  : Theme.of(context).colorScheme.primary
            : color ?? cyan,
        textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
      ),
      child: Text(text),
    ),
  );

  void playEndless() {
    if (busy || modal || game.backgrounded) return;
    game.startEndless();
    startPlaying();
  }

  Future<void> endlessMenu() async {
    if (game.endless && game.phase == Phase.playing) return;
    var play = false;
    await sheet(
      'ENDLESS',
      (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('Survive as many waves as you can with 3 hearts.'),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () {
              play = true;
              Navigator.pop(context);
            },
            child: const Text('PLAY ENDLESS'),
          ),
        ],
      ),
    );
    if (mounted && play) playEndless();
  }

  Future<void> huntMenu() async {
    int? selected;
    const puzzlesPerPage = 10;
    final firstUncleared =
        Iterable<int>.generate(
          huntPuzzles.length,
          (index) => index + 1,
        ).firstWhere(
          (puzzle) => !profile.huntMedals.containsKey(puzzle),
          orElse: () => huntPuzzles.length,
        );
    var page =
        ((game.hunt == null ? firstUncleared : game.huntNumber) - 1) ~/
        puzzlesPerPage;
    await sheet('TARGET HUNT', (context, update) {
      final first = page * puzzlesPerPage + 1;
      final last = math.min(first + puzzlesPerPage - 1, huntPuzzles.length);
      return SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Hit the gold targets before you run out of arrows.'),
            const SizedBox(height: 6),
            Text(
              '${huntPuzzles.length} puzzles · Earn 10 Gold Stars to unlock Bullseye.',
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                IconButton(
                  tooltip: 'Previous Hunts',
                  onPressed: page == 0 ? null : () => update(() => page--),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('Puzzles $first–$last'),
                IconButton(
                  tooltip: 'Next Hunts',
                  onPressed: last == huntPuzzles.length
                      ? null
                      : () => update(() => page++),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var puzzle = first; puzzle <= last; puzzle++)
                  OutlinedButton(
                    onPressed: () {
                      selected = puzzle;
                      Navigator.pop(context);
                    },
                    child: Text(
                      'HUNT $puzzle${switch (profile.huntMedals[puzzle]) {
                        2 => ' ★',
                        1 => ' ✓',
                        _ => '',
                      }}',
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
    });
    if (selected case final puzzle?) await openHunt(puzzle);
  }

  bool huntProgressionAdDue(int puzzle) {
    final wonHunt = game.hunt != null && game.phase == Phase.won;
    final previousClear = wonHunt
        ? game.huntNumber
        : profile._huntClearBeforeAd;
    return widget.commerce.campaignAd != null &&
        !profile.fullAccess &&
        (awaitingStart || wonHunt) &&
        previousClear != null &&
        previousClear != puzzle;
  }

  Future<void> openHunt(int puzzle) async {
    if (!mounted || busy || modal) return;
    final samePuzzle = game.hunt != null && game.huntNumber == puzzle;
    if (samePuzzle && game.phase == Phase.playing) return;
    final showAd = widget.commerce.campaignAd;
    final retryAd = game.huntRetryAdDue(puzzle);
    final progressionAd = huntProgressionAdDue(puzzle);
    if (showAd != null && (retryAd || progressionAd)) {
      _setAdBusy(true);
      try {
        if (await showAd()) {
          _lastCampaignAd = DateTime.now();
        }
      } catch (_) {
        // Continue to the selected puzzle when an ad cannot be shown.
      } finally {
        if (mounted) _setAdBusy(false);
      }
    }
    if (!mounted) return;
    if (profile._huntClearBeforeAd case final cleared? when cleared != puzzle) {
      profile._huntClearBeforeAd = null;
      unawaited(profile.save());
    }
    game.startHunt(puzzle);
    startPlaying();
  }

  Widget menuActions() => Wrap(
    alignment: WrapAlignment.center,
    spacing: 4,
    children: [
      button('STAGES', stages),
      button('ENDLESS', endlessMenu),
      button('HUNT', huntMenu),
      button('ARMORY', armory),
    ],
  );

  Widget campaignMap() => ListenableBuilder(
    listenable: profile,
    builder: (context, _) {
      final page = mapPage ?? (game.level - 1) ~/ 10;
      final first = page * 10 + 1;
      final world = page ~/ 5;
      final light = Theme.of(context).brightness == Brightness.light;
      final base = light ? Theme.of(context).colorScheme.surface : ink;
      final accent = light
          ? Color.lerp(worldColors[world], ink, .55)!
          : worldColors[world];
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: Alignment.topCenter,
            radius: .9,
            colors: [accent.withValues(alpha: .24), base],
          ),
          color: base,
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'CAMPAIGN MAP',
                style: TextStyle(fontSize: 30, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 8),
              Text(
                '${profile.stars.values.where((stars) => stars > 0).length} / 250 stages cleared',
              ),
              const SizedBox(height: 25),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    tooltip: 'Previous sector',
                    onPressed: page == 0
                        ? null
                        : () => setState(() => mapPage = page - 1),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  SizedBox(
                    width: 220,
                    child: Column(
                      children: [
                        Text(
                          worldNames[world],
                          style: TextStyle(
                            color: accent,
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        Text('Stages $first–${first + 9}'),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next sector',
                    onPressed: page == 24
                        ? null
                        : () => setState(() => mapPage = page + 1),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
              SizedBox(
                width: 360,
                height: 184,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(painter: _CampaignRoute(accent)),
                    ),
                    for (var index = 0; index < 10; index++)
                      stageNode(first + index, index, accent, base),
                  ],
                ),
              ),
              FilledButton.icon(
                onPressed: () => playCampaignSelection(game.level),
                icon: const Icon(Icons.play_arrow),
                label: Text(
                  game.level == 1 && (profile.stars[1] ?? 0) == 0
                      ? 'PLAY STAGE 1'
                      : 'CONTINUE STAGE ${game.level}${profile.stagePrice(game.level) > 0 ? ' · 5 💎' : ''}',
                ),
              ),
              const SizedBox(height: 8),
              menuActions(),
              if (canOfferGemAd) ...[
                gemAdButton(() => claimRewardedGems()),
                if (profile.gemClaimsLeft(DateTime.now()) > 0)
                  Text('${profile.gemClaimsLeft(DateTime.now())} left today'),
              ],
              const SizedBox(height: 6),
              gemBalance(),
            ],
          ),
        ),
      );
    },
  );

  Widget stageNode(int stage, int index, Color accent, Color base) {
    final point = _campaignPoint(index);
    final available = profile.canSelectStage(stage);
    final current = stage == game.level;
    final stars = profile.stars[stage] ?? 0;
    return Positioned(
      left: point.dx - 29,
      top: point.dy - 27,
      width: 58,
      height: 54,
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          padding: EdgeInsets.zero,
          foregroundColor: current ? base : accent,
          backgroundColor: current ? accent : base,
          disabledBackgroundColor: base,
          disabledForegroundColor: accent.withValues(alpha: .5),
          side: BorderSide(
            color: available ? accent : accent.withValues(alpha: .27),
          ),
        ),
        onPressed: !available || busy
            ? null
            : () => playCampaignSelection(stage),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text('$stage', style: const TextStyle(fontWeight: FontWeight.w900)),
            if (!available)
              const Icon(Icons.lock_outline, size: 12)
            else if (stars > 0)
              Text('★' * stars, style: const TextStyle(fontSize: 9))
            else if (profile.stagePrice(stage) > 0)
              const Text('5 💎', style: TextStyle(fontSize: 9)),
          ],
        ),
      ),
    );
  }

  Future<void> sequelFeedback() async {
    String? vote;
    var suggestion = '';
    await sheet(
      'ORBIT ARROW 2',
      (context, update) => SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Would you play Orbit Arrow 2?'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final answer in ['Yes', 'Maybe', 'No'])
                  ChoiceChip(
                    label: Text(answer),
                    selected: vote == answer,
                    onSelected: (_) => update(() => vote = answer),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              decoration: const InputDecoration(
                labelText: 'What would you like to see? (optional)',
              ),
              minLines: 2,
              maxLines: 4,
              maxLength: 500,
              onChanged: (value) => suggestion = value,
            ),
            FilledButton(
              onPressed: vote == null
                  ? null
                  : () => shareSequelFeedback(vote!, suggestion.trim()),
              child: Text(
                orbitFeedbackEmail.isEmpty
                    ? 'SHARE FEEDBACK'
                    : 'EMAIL FEEDBACK',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> shareSequelFeedback(String vote, String suggestion) async {
    final feedback = [
      'Orbit Arrow 2 feedback from a Stage 250 finisher',
      'Would play: $vote',
      if (suggestion.isNotEmpty) 'Suggestion: $suggestion',
    ].join('\n');
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      try {
        await const MethodChannel('orbit_arrow/feedback').invokeMethod<void>(
          'compose',
          {'email': orbitFeedbackEmail, 'text': feedback},
        );
        return;
      } on PlatformException {
        // Copy the response when a compatible app cannot open it.
      } on MissingPluginException {
        // The clipboard also supports builds without the Android channel.
      }
    }
    await Clipboard.setData(ClipboardData(text: feedback));
    message('Feedback copied.');
  }

  Widget campaignVictory() => Theme(
    data: OrbitApp._dark,
    child: ColoredBox(
      color: ink.withValues(alpha: .94),
      child: Center(
        child: Container(
          width: 366,
          padding: const EdgeInsets.fromLTRB(24, 30, 24, 18),
          decoration: BoxDecoration(
            gradient: const RadialGradient(
              center: Alignment.topCenter,
              radius: 1.15,
              colors: [Color(0xFF334261), ink],
            ),
            borderRadius: BorderRadius.circular(26),
            border: Border.all(color: gold.withValues(alpha: .65)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CustomPaint(size: Size.square(110), painter: _OrbitMark()),
              const SizedBox(height: 12),
              const Text(
                'CAMPAIGN\nCOMPLETE',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: gold,
                  fontSize: 35,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 2,
                  height: 1.05,
                ),
              ),
              const SizedBox(height: 12),
              const Text('You cleared all 250 stages.'),
              Text(
                '${'★' * game.rating}  ·  +${game.reward} gems',
                style: const TextStyle(color: gold),
              ),
              const SizedBox(height: 26),
              const Text(
                'Would you play Orbit Arrow 2?',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: sequelFeedback,
                child: const Text('GIVE FEEDBACK'),
              ),
              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  button('BACK TO MAP', backToMap),
                  button('REPLAY FOR STARS', () => openStage(game.level)),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );

  List<Widget> topActions() => [
    button(profile.testEdition ? 'TEST' : 'VIP', store, color: gold),
    SizedBox.square(
      dimension: 48,
      child: IconButton(
        tooltip: 'Settings',
        onPressed: settings,
        icon: const Icon(Icons.settings_outlined),
      ),
    ),
  ];

  Widget stageToolbar() => ListenableBuilder(
    listenable: Listenable.merge([game.hud, profile]),
    builder: (context, _) {
      if (manualPause || game.phase != Phase.playing) {
        return const SizedBox.shrink();
      }
      if (awaitingStart) {
        return Padding(
          padding: const EdgeInsets.only(right: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: topActions(),
          ),
        );
      }
      return Theme(
        data: OrbitApp._dark,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      button(
                        game.hunt != null
                            ? 'HUNT ${game.huntNumber}'
                            : game.endless
                            ? 'WAVE ${game.wave}'
                            : 'STAGE ${game.level.toString().padLeft(3, '0')}',
                        backToMap,
                      ),
                      const Spacer(),
                      Flexible(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: gemBalance(),
                        ),
                      ),
                      ...topActions(),
                      SizedBox.square(
                        dimension: 48,
                        child: IconButton(
                          tooltip: 'Pause / resume (P)',
                          onPressed: togglePause,
                          icon: const Icon(Icons.pause),
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            game.hunt != null
                                ? 'TARGET HUNT'
                                : game.endless
                                ? 'ENDLESS'
                                : 'CAMPAIGN · ${worldNames[game.stage.world].toUpperCase()}',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: game.color,
                              fontSize: 10,
                              letterSpacing: 1.5,
                            ),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          game.hunt != null
                              ? game.hunt!.ordered
                                    ? 'HIT IN ORDER'
                                    : 'HIT GOLD TARGETS'
                              : game.endless
                              ? '${'❤️' * game.hearts}${'♡' * (3 - game.hearts)}'
                              : game.level == 250
                              ? 'FINAL BOSS'
                              : game.stage.boss
                              ? 'BOSS STAGE'
                              : '',
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (game.endless)
                    Text(
                      'BEST WAVE ${profile.bestWave}  ·  SCORE ${game.score}',
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 10,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget stageActions() => ValueListenableBuilder<int>(
    valueListenable: game.hud,
    builder: (context, _, child) {
      if (awaitingStart || manualPause || game.phase != Phase.playing) {
        return const SizedBox.shrink();
      }
      return Theme(
        data: OrbitApp._dark,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: SizedBox(
              height: 48,
              child: Row(
                children: [
                  Expanded(child: button('CAMPAIGN', backToMap)),
                  Expanded(child: button('ENDLESS', endlessMenu)),
                  Expanded(child: button('HUNT', huntMenu)),
                  Expanded(child: button('ARMORY', armory)),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    body: AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: Brightness.light,
        statusBarBrightness: Brightness.dark,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarIconBrightness: Brightness.light,
        systemNavigationBarContrastEnforced: false,
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            key: const ValueKey('arena-backdrop'),
            child: CustomPaint(painter: _backdropPainter),
          ),
          SafeArea(
            child: Focus(
              focusNode: keyboard,
              autofocus: true,
              onKeyEvent: (node, event) {
                // Ignore repeat events; one press launches at most one arrow.
                if (event is KeyDownEvent && !modal) {
                  if (event.logicalKey == LogicalKeyboardKey.space) {
                    if (awaitingStart && game.phase == Phase.playing) {
                      playCampaignSelection(game.level);
                    } else {
                      game.shoot();
                    }
                    return KeyEventResult.handled;
                  }
                  if (event.logicalKey == LogicalKeyboardKey.escape ||
                      event.logicalKey == LogicalKeyboardKey.keyP) {
                    togglePause();
                    return KeyEventResult.handled;
                  }
                }
                return KeyEventResult.ignored;
              },
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final scale = math.min(
                    constraints.maxWidth / 420,
                    constraints.maxHeight / 760,
                  );
                  final logicalHeight = scale > 0
                      ? constraints.maxHeight / scale
                      : 760.0;
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      FittedBox(
                        fit: BoxFit.contain,
                        child: SizedBox(
                          width: 420,
                          height: logicalHeight,
                          child: Stack(
                            children: [
                              Positioned.fill(
                                child: RepaintBoundary(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTapDown: (_) {
                                      keyboard.requestFocus();
                                      game.shoot();
                                    },
                                    child: Center(
                                      child: SizedBox(
                                        width: 420,
                                        height: 760,
                                        child: CustomPaint(
                                          painter: _arenaPainter,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              Positioned(
                                left: 30,
                                right: 30,
                                bottom: scale > 0 ? 15 + 48 / scale : 72,
                                child: ListenableBuilder(
                                  listenable: Listenable.merge([
                                    game.hud,
                                    game.feverMeter,
                                  ]),
                                  builder: (context, child) => IgnorePointer(
                                    child: Column(
                                      children: [
                                        Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.spaceBetween,
                                          children: [
                                            Text(
                                              game.hunt != null
                                                  ? 'TARGET HUNT'
                                                  : game.fever > 0
                                                  ? 'GOLDEN FEVER · 2× GEMS'
                                                  : 'RAPID FIRE → GOLDEN FEVER',
                                              style: TextStyle(
                                                color: game.fever > 0
                                                    ? gold
                                                    : Colors.white54,
                                                fontSize: 9,
                                                letterSpacing: 1,
                                              ),
                                            ),
                                            Text(
                                              '${game.arrowsToHit} LEFT',
                                              style: const TextStyle(
                                                color: cyan,
                                                fontSize: 10,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 8),
                                        ClipRRect(
                                          borderRadius: BorderRadius.circular(
                                            3,
                                          ),
                                          child: LinearProgressIndicator(
                                            value: game.feverFraction.clamp(
                                              0.0,
                                              1.0,
                                            ),
                                            minHeight: 4,
                                            color: gold,
                                            backgroundColor: Colors.white12,
                                          ),
                                        ),
                                        const SizedBox(height: 16),
                                        Text(
                                          switch (defaultTargetPlatform) {
                                            TargetPlatform.android ||
                                            TargetPlatform.iOS =>
                                              'TAP TO LAUNCH',
                                            _ =>
                                              'CLICK OR PRESS SPACE TO LAUNCH',
                                          },
                                          style: const TextStyle(
                                            color: Colors.white38,
                                            fontSize: 10,
                                            letterSpacing: 2,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              Positioned.fill(
                                child: ValueListenableBuilder<int>(
                                  valueListenable: game.hud,
                                  builder: (context, _, child) {
                                    if (!manualPause &&
                                        game.phase == Phase.won &&
                                        game.level == 250 &&
                                        game.hunt == null) {
                                      return campaignVictory();
                                    }
                                    if (awaitingStart &&
                                        game.phase == Phase.playing) {
                                      return campaignMap();
                                    }
                                    if (game.phase == Phase.playing &&
                                        !manualPause) {
                                      return const SizedBox.shrink();
                                    }
                                    final revealCollision =
                                        !manualPause &&
                                        game.phase == Phase.lost;
                                    final colors = Theme.of(
                                      context,
                                    ).colorScheme;
                                    final light =
                                        colors.brightness == Brightness.light;
                                    final medalColor = colors.secondary;
                                    return TweenAnimationBuilder<double>(
                                      tween: Tween(
                                        begin: revealCollision ? .28 : .9,
                                        end: .9,
                                      ),
                                      duration: const Duration(
                                        milliseconds: 480,
                                      ),
                                      builder: (context, opacity, child) =>
                                          ColoredBox(
                                            color:
                                                (light ? colors.surface : ink)
                                                    .withValues(alpha: opacity),
                                            child: child,
                                          ),
                                      child: Center(
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 32,
                                          ),
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                manualPause
                                                    ? Icons.pause_circle_outline
                                                    : game.phase == Phase.won
                                                    ? Icons.auto_awesome
                                                    : Icons.crisis_alert,
                                                size: 52,
                                                color: game.phase == Phase.lost
                                                    ? colors.error
                                                    : medalColor,
                                              ),
                                              const SizedBox(height: 20),
                                              Text(
                                                manualPause
                                                    ? 'PAUSED'
                                                    : game.hunt != null
                                                    ? (game.phase == Phase.won
                                                          ? 'HUNT CLEARED'
                                                          : 'HUNT FAILED')
                                                    : game.phase == Phase.won
                                                    ? 'STAGE CLEARED'
                                                    : game.endless
                                                    ? 'ENDLESS RUN ENDED'
                                                    : 'STAGE FAILED',
                                                textAlign: TextAlign.center,
                                                style: const TextStyle(
                                                  fontSize: 27,
                                                  fontWeight: FontWeight.w900,
                                                  letterSpacing: 2,
                                                ),
                                              ),
                                              const SizedBox(height: 14),
                                              if (!manualPause &&
                                                  game.phase == Phase.won &&
                                                  game.hunt == null)
                                                Text(
                                                  '${'★' * game.rating}${'☆' * (3 - game.rating)}',
                                                  style: TextStyle(
                                                    color: medalColor,
                                                    fontSize: 38,
                                                    letterSpacing: 6,
                                                  ),
                                                ),
                                              if (!manualPause)
                                                Text(
                                                  game.hunt != null &&
                                                          game.phase ==
                                                              Phase.won
                                                      ? '${game.rating == 2 ? 'Gold Star' : 'Clear Medal'}${game.reward > 0 ? '  ·  +${game.reward} gems' : ''}'
                                                      : game.phase == Phase.won
                                                      ? '+${game.reward} gems  ·  ${game.score} points'
                                                      : '${game.failure}\n${game.endless ? 'Wave ${game.wave} · Best ${profile.bestWave}\n' : ''}${game.score} POINTS',
                                                  textAlign: TextAlign.center,
                                                  style: TextStyle(
                                                    color: medalColor,
                                                    height: 1.7,
                                                    fontSize: 16,
                                                  ),
                                                ),
                                              const SizedBox(height: 22),
                                              if (manualPause) ...[
                                                FilledButton(
                                                  onPressed: togglePause,
                                                  child: const Text('RESUME'),
                                                ),
                                                button(
                                                  'BACK TO MAP',
                                                  backToMap,
                                                ),
                                              ] else if (game.hunt != null) ...[
                                                FilledButton(
                                                  onPressed:
                                                      game.phase == Phase.won &&
                                                          game.huntNumber <
                                                              huntPuzzles.length
                                                      ? () => openHunt(
                                                          game.huntNumber + 1,
                                                        )
                                                      : () => openHunt(
                                                          game.huntNumber,
                                                        ),
                                                  child: Text(
                                                    game.phase == Phase.won &&
                                                            game.huntNumber <
                                                                huntPuzzles
                                                                    .length
                                                        ? huntProgressionAdDue(
                                                                game.huntNumber +
                                                                    1,
                                                              )
                                                              ? 'NEXT HUNT · AD BREAK'
                                                              : 'NEXT HUNT'
                                                        : widget
                                                                      .commerce
                                                                      .campaignAd !=
                                                                  null &&
                                                              game.huntRetryAdDue(
                                                                game.huntNumber,
                                                              )
                                                        ? 'REPLAY HUNT · AD BREAK'
                                                        : 'REPLAY HUNT',
                                                  ),
                                                ),
                                                button('ALL HUNTS', huntMenu),
                                              ] else if (game.phase ==
                                                  Phase.won) ...[
                                                FilledButton(
                                                  onPressed: busy
                                                      ? null
                                                      : () => openStage(
                                                          game.level + 1,
                                                        ),
                                                  child: Text(
                                                    profile.stagePrice(
                                                              game.level + 1,
                                                            ) ==
                                                            0
                                                        ? 'NEXT STAGE →'
                                                        : 'NEXT STAGE · 5 💎',
                                                  ),
                                                ),
                                                button(
                                                  'REPLAY FOR STARS',
                                                  () => game.startCampaign(
                                                    game.level,
                                                  ),
                                                ),
                                              ] else if (game.endless) ...[
                                                if (!game.continued ||
                                                    profile.testEdition)
                                                  FilledButton(
                                                    onPressed: busy
                                                        ? null
                                                        : rewardedContinue,
                                                    child: Text(
                                                      profile.fullAccess
                                                          ? 'RESTORE 3 HEARTS'
                                                          : 'WATCH AD · RESTORE 3 HEARTS',
                                                    ),
                                                  ),
                                                OutlinedButton(
                                                  onPressed: busy
                                                      ? null
                                                      : game.startEndless,
                                                  child: const Text(
                                                    'RESTART RUN',
                                                  ),
                                                ),
                                              ] else ...[
                                                FilledButton(
                                                  onPressed: busy
                                                      ? null
                                                      : () => openStage(
                                                          game.level,
                                                        ),
                                                  child: Text(
                                                    shouldShowRetryAd(
                                                          game.level,
                                                        )
                                                        ? 'RETRY · AD BREAK'
                                                        : 'RETRY STAGE',
                                                  ),
                                                ),
                                                if (stageSkipOffered)
                                                  OutlinedButton(
                                                    onPressed: busy
                                                        ? null
                                                        : watchAdToSkipStage,
                                                    child: Text(
                                                      busy
                                                          ? 'LOADING AD…'
                                                          : 'WATCH AD · SKIP STAGE',
                                                    ),
                                                  ),
                                              ],
                                              if (!manualPause) ...[
                                                button(
                                                  'BACK TO MAP',
                                                  backToMap,
                                                ),
                                              ],
                                              Text(
                                                'BEST SCORE ${profile.bestScore}',
                                                style: const TextStyle(
                                                  fontSize: 10,
                                                  color: Colors.white38,
                                                ),
                                              ),
                                              if (profile.storageError != null)
                                                Padding(
                                                  padding:
                                                      const EdgeInsets.only(
                                                        top: 12,
                                                      ),
                                                  child: Text(
                                                    profile.storageError!,
                                                    textAlign: TextAlign.center,
                                                    style: const TextStyle(
                                                      fontSize: 11,
                                                      color: red,
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: stageToolbar(),
                      ),
                      Positioned(
                        bottom: 0,
                        left: 12,
                        right: 12,
                        child: stageActions(),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

// Rendering has no state mutation, random sampling, clocks or layout-dependent
// physics. Glow is restricted to small primitives; particle count is bounded.
void _drawWheelTrim(
  Canvas canvas,
  Offset center,
  double radius,
  double angle,
  WheelSkin wheel,
  Paint paint,
) {
  if (wheel.segments == 0) return;
  final step = tau / wheel.segments;
  final rect = Rect.fromCircle(center: center, radius: radius * .79);
  paint
    ..shader = null
    ..maskFilter = null
    ..style = PaintingStyle.stroke
    ..strokeWidth = radius * .045
    ..strokeCap = StrokeCap.round
    ..color = wheel.tint.withValues(alpha: .72);
  for (var i = 0; i < wheel.segments; i++) {
    canvas.drawArc(rect, angle + i * step, step * .62, false, paint);
  }
}

class WheelPreview extends CustomPainter {
  const WheelPreview(this.wheel);
  final WheelSkin wheel;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = size.shortestSide * .43;
    final center = size.center(Offset.zero);
    final paint = Paint()..color = const Color(0xFF15263C);
    canvas.drawCircle(center, radius, paint);
    paint
      ..color = wheel.tint
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawCircle(center, radius, paint);
    _drawWheelTrim(canvas, center, radius, -.35, wheel, paint);
  }

  @override
  bool shouldRepaint(WheelPreview oldDelegate) => oldDelegate.wheel != wheel;
}

class _ArenaBackdrop extends CustomPainter {
  const _ArenaBackdrop(this.theme, this.effect, {required this.clock});
  final ArenaTheme theme;
  final ArenaEffect effect;
  final double clock;

  @override
  void paint(Canvas canvas, Size size) =>
      draw(canvas, size, Paint(), theme, effect, clock);

  static void draw(
    Canvas canvas,
    Size size,
    Paint paint,
    ArenaTheme theme,
    ArenaEffect effect,
    double clock, {
    ui.Shader? background,
  }) {
    final bounds = Offset.zero & size;
    paint
      ..style = PaintingStyle.fill
      ..maskFilter = null
      ..color = Colors.white
      ..shader = background ?? theme.gradient.createShader(bounds);
    canvas.drawRect(bounds, paint);
    paint.shader = null;
    switch (effect) {
      case ArenaEffect.still:
        return;
      case ArenaEffect.stars:
      case ArenaEffect.drift:
      case ArenaEffect.dust:
        final drift = effect == ArenaEffect.drift;
        final dust = effect == ArenaEffect.dust;
        final dotColor = dust
            ? gold
            : drift
            ? const Color(0xFF94C9EC)
            : Colors.white;
        for (var i = 0; i < (dust ? 36 : 55); i++) {
          final x = (i * 137.51 / 420 + (drift ? clock * .018 : 0)) % 1;
          final y =
              (i * 93.17 / 760 +
                  (drift
                      ? clock * .035
                      : dust
                      ? -clock * .016
                      : 0)) %
              1;
          paint.color = dotColor.withValues(
            alpha: .16 + .18 * math.sin(i + clock * .6).abs(),
          );
          canvas.drawCircle(
            Offset(x * size.width, y * size.height),
            i % 3 == 0 ? (drift || dust ? 2.3 : 1.55) : 1,
            paint,
          );
        }
      case ArenaEffect.aurora:
        final sway = math.sin(clock * .35) * .09;
        for (var i = 0; i < 2; i++) {
          final glow = Rect.fromCenter(
            center: Offset(
              size.width * (.25 + i * .5 + sway),
              size.height * (.3 + i * .25),
            ),
            width: size.width * .8,
            height: size.height * .54,
          );
          paint.shader = const RadialGradient(
            colors: [Color(0x575FAEAE), Color(0x005FAEAE)],
          ).createShader(glow);
          canvas.drawOval(glow, paint);
        }
        paint.shader = null;
      case ArenaEffect.rings:
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.7;
        final center = Offset(size.width * .5, size.height * .38);
        for (var i = 1; i <= 5; i++) {
          final width = size.width * (.18 + i * .16);
          paint.color = Colors.white.withValues(
            alpha: .08 + .065 * math.sin(clock * .8 + i).abs(),
          );
          canvas.drawOval(
            Rect.fromCenter(center: center, width: width, height: width * .66),
            paint,
          );
        }
      case ArenaEffect.comets:
        paint
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 1.4
          ..color = const Color(0x6799CDE7);
        for (var i = 0; i < 8; i++) {
          final progress = (clock * .11 + i * .187) % 1;
          final point = Offset(
            size.width * ((i * .39 + progress * .52) % 1),
            size.height * progress,
          );
          canvas.drawLine(point, point - const Offset(16, 25), paint);
        }
      case ArenaEffect.lattice:
        paint
          ..strokeWidth = 1
          ..color = const Color(0x3679C8BD);
        final offset = (clock * 9) % 38;
        for (var x = offset - 38; x < size.width; x += 38) {
          canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
        }
        for (var y = offset - 38; y < size.height; y += 38) {
          canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
        }
      case ArenaEffect.sweep:
        paint
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = 2.2
          ..color = const Color(0x5980D7C4);
        for (var i = 1; i <= 4; i++) {
          final ring = Rect.fromCenter(
            center: size.center(Offset.zero),
            width: size.width * (.26 + i * .17),
            height: size.height * (.16 + i * .16),
          );
          canvas.drawArc(ring, clock * .65 + i * .35, 1.1, false, paint);
        }
      case ArenaEffect.horizon:
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2;
        final center = Offset(
          size.width * .5,
          size.height * (.78 + math.sin(clock * .5) * .04),
        );
        for (var i = 1; i <= 4; i++) {
          paint.color = const Color(
            0xFFD3AAEB,
          ).withValues(alpha: .27 - i * .035);
          canvas.drawOval(
            Rect.fromCenter(
              center: center,
              width: size.width * (1 + i * .16),
              height: size.height * (.13 + i * .13),
            ),
            paint,
          );
        }
    }
  }

  @override
  bool shouldRepaint(covariant _ArenaBackdrop oldDelegate) =>
      oldDelegate.theme != theme ||
      oldDelegate.effect != effect ||
      oldDelegate.clock != clock;
}

class _LiveArenaBackdrop extends CustomPainter {
  _LiveArenaBackdrop(this.game)
    : super(repaint: Listenable.merge([game.backdropFrame, game.profile]));
  final OrbitGame game;
  final Paint _paint = Paint();
  Size? _size;
  ArenaTheme? _theme;
  ui.Shader? _gradient;

  @override
  void paint(Canvas canvas, Size size) {
    final theme = game.profile.activeArenaTheme;
    if (_size != size || _theme != theme) {
      _size = size;
      _theme = theme;
      _gradient = theme.gradient.createShader(Offset.zero & size);
    }
    _ArenaBackdrop.draw(
      canvas,
      size,
      _paint,
      theme,
      game.profile.activeArenaEffect,
      game.clock,
      background: _gradient,
    );
  }

  @override
  bool shouldRepaint(covariant _LiveArenaBackdrop oldDelegate) =>
      oldDelegate.game != game;
}

class OrbitPainter extends CustomPainter {
  final OrbitGame game;
  final Paint _paint = Paint();
  final TextPainter _text = TextPainter(textDirection: TextDirection.ltr);
  final _textCache = <(String, Color, double, bool), TextPainter>{};
  static final _wheelShader = const RadialGradient(
    colors: [Color(0xFF263953), Color(0xFF101A2E)],
  ).createShader(const Rect.fromLTWH(-1, -1, 2, 2));
  OrbitPainter(this.game)
    : super(repaint: Listenable.merge([game, game.profile]));
  void line(Canvas c, Offset a, Offset b, Color color, double width) {
    _paint
      ..shader = null
      ..maskFilter = null
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    c.drawLine(a, b, _paint);
  }

  void circle(
    Canvas c,
    Offset p,
    double radius,
    Color color, {
    bool glow = false,
  }) {
    _paint
      ..shader = null
      ..style = PaintingStyle.fill
      ..maskFilter = null;
    if (glow) {
      _paint.color = color.withValues(alpha: color.a * .22);
      c.drawCircle(p, radius + 6, _paint);
      _paint.color = color.withValues(alpha: color.a * .38);
      c.drawCircle(p, radius + 3, _paint);
    }
    _paint.color = color;
    c.drawCircle(p, radius, _paint);
  }

  void text(
    Canvas c,
    String value,
    Offset position,
    Color color,
    double size, {
    bool bold = false,
    bool cache = true,
  }) {
    final key = (value, color, size, bold);
    var painter = cache ? _textCache[key] : null;
    if (painter == null) {
      painter = cache ? TextPainter(textDirection: TextDirection.ltr) : _text;
      painter.text = TextSpan(
        text: value,
        style: TextStyle(
          color: color,
          fontSize: size,
          fontWeight: bold ? FontWeight.w900 : FontWeight.w500,
          letterSpacing: 1.2,
        ),
      );
      painter.layout();
      if (cache) {
        if (_textCache.length >= 48) {
          _textCache.remove(_textCache.keys.first)?.dispose();
        }
        _textCache[key] = painter;
      }
    }
    painter.paint(c, position - Offset(painter.width / 2, painter.height / 2));
  }

  void dispose() {
    _text.dispose();
    for (final painter in _textCache.values) {
      painter.dispose();
    }
    _textCache.clear();
  }

  @override
  void paint(Canvas canvas, Size size) {
    final g = game, center = game.center, r = game.radius;
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (var i = 0; i < 5; i++) {
      _paint
        ..color = g.color.withValues(alpha: .035)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1;
      canvas.drawCircle(const Offset(210, 285), 130 + i * 39, _paint);
    }
    if (g.shake > 0) {
      canvas.translate(
        math.sin(g.clock * 103) * g.shake,
        math.cos(g.clock * 127) * g.shake * .6,
      );
    }
    // Thin trajectory and launch dock.
    line(
      canvas,
      const Offset(210, 492),
      const Offset(210, 620),
      Colors.white.withValues(alpha: .08),
      1,
    );
    circle(canvas, const Offset(210, 635), 23, g.color.withValues(alpha: .04));
    line(
      canvas,
      const Offset(171, 646),
      const Offset(249, 646),
      g.color.withValues(alpha: .3),
      2,
    );
    // Rim gems follow the wheel and can be collected only once per wave.
    for (final gem in g.rimGems) {
      if (gem.taken) continue;
      final p = center + radial(g.angle + gem.angle, r + 86);
      circle(canvas, p, 9, gold.withValues(alpha: .18), glow: true);
      final path = Path()
        ..moveTo(p.dx, p.dy - 7)
        ..lineTo(p.dx + 6, p.dy)
        ..lineTo(p.dx, p.dy + 7)
        ..lineTo(p.dx - 6, p.dy)
        ..close();
      _paint
        ..style = PaintingStyle.fill
        ..color = gold;
      canvas.drawPath(path, _paint);
      text(canvas, '+', p + const Offset(11, -11), gold, 10);
    }
    // All pins remain collidable during phantom phase, including at 12% opacity.
    for (final pin in g.pins) {
      final a = g.angle + pin.angle;
      final p = center + radial(a, r - 2), q = center + radial(a, r + 64);
      line(
        canvas,
        p,
        q,
        pin.skin.color.withValues(alpha: g.phantomAlpha * .75),
        2,
      );
      drawArrowHead(
        canvas,
        q,
        pin.skin,
        g.phantomAlpha,
        rotation: a + math.pi / 2,
      );
    }
    for (var i = 0; i < g.stage.shields; i++) {
      final start = g.shieldAngle + .35 + i * tau / g.stage.shields;
      final rect = Rect.fromCircle(center: center, radius: g.shieldRadius);
      _paint
        ..color = red.withValues(alpha: .22)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 15;
      canvas.drawArc(rect, start, g.stage.boss ? .48 : .36, false, _paint);
      _paint
        ..color = red
        ..strokeWidth = 5
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(rect, start, g.stage.boss ? .48 : .36, false, _paint);
      circle(canvas, center + radial(start, g.shieldRadius), 4, Colors.white);
    }
    final wheel = g.profile.equippedWheel;
    final trim = wheel == WheelSkin.classic ? g.color : wheel.tint;
    final pulse = (g.clock - g.lastImpact) / .26;
    if (g.lastImpact >= 0 && pulse < 1) {
      _paint
        ..shader = null
        ..maskFilter = null
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5 * (1 - pulse)
        ..color = trim.withValues(alpha: .48 * (1 - pulse));
      canvas.drawCircle(center, r + 5 + pulse * 24, _paint);
    }
    circle(canvas, center, r + 5, trim.withValues(alpha: .15), glow: true);
    _paint
      ..style = PaintingStyle.fill
      ..shader = _wheelShader;
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(r);
    canvas.drawCircle(Offset.zero, 1, _paint);
    canvas.restore();
    _paint.shader = null;
    _paint
      ..style = PaintingStyle.stroke
      ..color = trim
      ..strokeWidth = 2;
    canvas.drawCircle(center, r, _paint);
    _paint
      ..color = trim.withValues(alpha: .22)
      ..strokeWidth = 1;
    canvas.drawCircle(center, r - 9, _paint);
    _drawWheelTrim(canvas, center, r, g.angle, wheel, _paint);
    if (g.embeds > 0) {
      _paint
        ..strokeWidth = 3
        ..strokeCap = StrokeCap.round
        ..color = g.color.withValues(alpha: .8);
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: r - 9),
        -math.pi / 2,
        tau * g.embeds / g.stage.arrows,
        false,
        _paint,
      );
    }
    for (var i = 0; i < 12; i++) {
      final a = g.angle + i * tau / 12;
      line(
        canvas,
        center + radial(a, r - 6),
        center + radial(a, r - 2),
        g.color.withValues(alpha: .6),
        2,
      );
    }
    if (g.showFirstShotHint) {
      final ready = g.firstShotReady;
      final guideColor = ready ? const Color(0xFF85FFAD) : Colors.white54;
      final target = center + Offset(0, r);
      if (ready) {
        circle(
          canvas,
          target,
          12,
          guideColor.withValues(alpha: .35),
          glow: true,
        );
        circle(canvas, target, 4, guideColor);
        line(
          canvas,
          target + const Offset(0, 9),
          const Offset(210, 490),
          guideColor.withValues(alpha: .6),
          2,
        );
      }
      text(
        canvas,
        ready ? 'TAP NOW' : 'WAIT FOR THE GAP',
        const Offset(210, 533),
        guideColor,
        15,
        bold: true,
      );
    }
    final crashAge = g.clock - g.lastCrash;
    if (g.lastCrash >= 0 && crashAge < .45) {
      final flash = Colors.white.withValues(alpha: 1 - crashAge / .45);
      if (g.hitPin case (final start, final end)) {
        line(canvas, start, end, flash, 7);
        circle(canvas, end, 8, flash, glow: true);
      }
      if (g.hitShieldStart case final start?) {
        _paint
          ..color = flash
          ..style = PaintingStyle.stroke
          ..strokeWidth = 8;
        canvas.drawArc(
          Rect.fromCircle(center: center, radius: g.shieldRadius),
          start,
          g.stage.boss ? .48 : .36,
          false,
          _paint,
        );
      }
    }
    if (g.hunt case final hunt?) {
      for (var index = 0; index < hunt.targets.length; index++) {
        if (g.huntHits.contains(index)) continue;
        final target = center + radial(g.angle + hunt.targets[index], r - 6);
        final lit = !hunt.ordered || index == g.huntHits.length;
        circle(canvas, target, 12, ink);
        circle(canvas, target, 9, gold.withValues(alpha: lit ? 1 : .5));
        if (hunt.ordered) {
          text(canvas, '${index + 1}', target, ink, 10, bold: true);
        } else {
          circle(canvas, target, 3, ink);
        }
      }
    }
    text(
      canvas,
      '${g.hunt == null ? g.arrowsToHit : g.hunt!.targets.length - g.huntHits.length}',
      center - const Offset(0, 4),
      Colors.white,
      32,
      bold: true,
    );
    text(
      canvas,
      g.hunt == null ? 'ARROWS LEFT' : 'TARGETS LEFT',
      center + const Offset(0, 24),
      g.color,
      8,
    );
    final motionName = switch (g.stage.motion) {
      Motion.constant => 'CONSTANT',
      Motion.pulse => 'PULSE',
      Motion.reverse => 'REVERSING WHEEL',
      Motion.staccato => 'STACCATO',
    };
    final warning =
        g.stage.motion == Motion.reverse &&
        g.reverseTravel % tau > g.reverseWarningTravel;
    if (g.stage.motion == Motion.reverse) {
      final direction = g.reverseTravel < tau ? 1.0 : -1.0;
      final cueRadius = r + 11;
      final end = -math.pi / 2 + direction * .48;
      final cueColor = warning
          ? gold.withValues(alpha: .65 + .35 * math.sin(g.clock * 20).abs())
          : trim.withValues(alpha: .8);
      _paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3
        ..color = cueColor;
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: cueRadius),
        -math.pi / 2 - .48,
        .96,
        false,
        _paint,
      );
      final tip = center + radial(end, cueRadius);
      final tangent = radial(end + direction * math.pi / 2, 8);
      final wing = radial(end, 4);
      line(canvas, tip, tip - tangent + wing, cueColor, 3);
      line(canvas, tip, tip - tangent - wing, cueColor, 3);
    }
    text(canvas, motionName, const Offset(210, 115), Colors.white38, 9);
    if (g.stage.phantom) {
      text(
        canvas,
        'PHANTOM PINS · ALWAYS SOLID',
        const Offset(210, 452),
        Colors.white30,
        8,
      );
    }
    if (g.bolt != null) {
      final p = Offset(g.bolt!.x, g.bolt!.y);
      line(canvas, p, p + const Offset(0, 38), g.color, 2.2);
      drawArrowHead(canvas, p, g.profile.skin, 1);
    } else if (g.remaining > 0 && g.phase == Phase.playing && g.nextWave <= 0) {
      line(
        canvas,
        const Offset(210, 606),
        const Offset(210, 635),
        g.color,
        2.2,
      );
      drawArrowHead(canvas, const Offset(210, 606), g.profile.skin, 1);
    }
    // Conveyor ammo display, always inside the fixed logical playfield.
    for (var i = 0; i < g.stage.arrows; i++) {
      final x = 210 + (i - (g.stage.arrows - 1) / 2) * 13;
      line(
        canvas,
        Offset(x, 571),
        Offset(x, 581),
        i < g.remaining ? g.color.withValues(alpha: .8) : Colors.white12,
        3,
      );
    }
    for (final spark in g.sparks) {
      final color = spark.color.withValues(alpha: spark.life.clamp(0.0, 1.0));
      if (spark.electric) {
        final p = spark.position;
        final tangent = spark.velocity * .045;
        line(canvas, p - tangent, p + Offset(2, -5), color, 1.5);
        line(canvas, p + Offset(2, -5), p + tangent, color, 1.5);
      } else {
        circle(canvas, spark.position, 2.4 * spark.life, color);
      }
    }
    for (final label in g.labels) {
      text(
        canvas,
        label.text,
        label.position,
        label.color.withValues(alpha: label.life.clamp(0.0, 1.0)),
        11,
        bold: true,
        cache: false,
      );
    }
    if (g.fever > 0) {
      _paint
        ..style = PaintingStyle.stroke
        ..color = gold.withValues(alpha: .22)
        ..strokeWidth = 3;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(2, 2, 416, 756),
          const Radius.circular(22),
        ),
        _paint,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant OrbitPainter oldDelegate) =>
      oldDelegate.game != game;
}

// Seven distinct small silhouettes, shared by the armory and arena.
void drawArrowHead(
  Canvas c,
  Offset position,
  Skin skin,
  double alpha, {
  double rotation = 0,
}) {
  c.save();
  c.translate(position.dx, position.dy);
  c.rotate(rotation);
  final paint = Paint()..color = skin.color.withValues(alpha: alpha);
  c.drawCircle(
    Offset.zero,
    10,
    paint..color = skin.color.withValues(alpha: alpha * .08),
  );
  c.drawCircle(
    Offset.zero,
    7,
    paint..color = skin.color.withValues(alpha: alpha * .13),
  );
  paint.color = skin.color.withValues(alpha: alpha);
  final path = Path();
  switch (skin.shape) {
    case 0:
      path
        ..moveTo(0, -7)
        ..lineTo(5, 5)
        ..lineTo(0, 2)
        ..lineTo(-5, 5)
        ..close();
      c.drawPath(path, paint);
      break;
    case 1:
      path
        ..moveTo(0, -8)
        ..lineTo(5, 0)
        ..lineTo(0, 7)
        ..lineTo(-5, 0)
        ..close();
      c.drawPath(path, paint);
      break;
    case 2:
      path
        ..moveTo(0, -10)
        ..lineTo(4, 3)
        ..lineTo(0, 8)
        ..lineTo(-4, 3)
        ..close();
      c.drawPath(path, paint);
      break;
    case 3:
      for (var i = 0; i < 6; i++) {
        final p = radial(i * tau / 6 - math.pi / 2, 6);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      path.close();
      c.drawPath(path, paint);
      break;
    case 4:
      for (var i = 0; i < 16; i++) {
        final p = radial(i * tau / 16, i.isEven ? 8 : 4);
        if (i == 0) {
          path.moveTo(p.dx, p.dy);
        } else {
          path.lineTo(p.dx, p.dy);
        }
      }
      path.close();
      c.drawPath(path, paint);
      break;
    case 5:
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5;
      c.drawCircle(Offset.zero, 6, paint);
      break;
    case 7:
      path
        ..moveTo(0, -11)
        ..lineTo(6, 2)
        ..lineTo(2, 8)
        ..lineTo(0, 4)
        ..lineTo(-2, 8)
        ..lineTo(-6, 2)
        ..close();
      c.drawPath(path, paint);
      break;
    case 8:
      path
        ..moveTo(-7, -6)
        ..lineTo(-3, -2)
        ..lineTo(0, -10)
        ..lineTo(3, -2)
        ..lineTo(7, -6)
        ..lineTo(5, 5)
        ..lineTo(0, 8)
        ..lineTo(-5, 5)
        ..close();
      c.drawPath(path, paint);
      break;
    case 9:
      path
        ..moveTo(7, -8)
        ..quadraticBezierTo(-8, -9, -8, 1)
        ..quadraticBezierTo(-7, 10, 7, 7)
        ..quadraticBezierTo(-5, 2, 7, -8)
        ..close();
      c.drawPath(path, paint);
      break;
    case 10:
      for (var i = 0; i < 8; i++) {
        final point = radial(i * tau / 8 - math.pi / 2, i.isEven ? 10 : 3);
        if (i == 0) {
          path.moveTo(point.dx, point.dy);
        } else {
          path.lineTo(point.dx, point.dy);
        }
      }
      path.close();
      c.drawPath(path, paint);
      break;
    case 11:
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5;
      c.drawCircle(Offset.zero, 7, paint);
      c.drawLine(const Offset(0, -10), const Offset(0, -5), paint);
      c.drawLine(const Offset(0, 5), const Offset(0, 10), paint);
      break;
    case 12:
      path
        ..moveTo(0, -12)
        ..lineTo(7, 0)
        ..lineTo(3, -1)
        ..lineTo(3, 8)
        ..lineTo(-3, 8)
        ..lineTo(-3, -1)
        ..lineTo(-7, 0)
        ..close();
      c.drawPath(path, paint);
      break;
    case 13:
      path
        ..moveTo(5, -11)
        ..quadraticBezierTo(-5, -6, -8, 5)
        ..lineTo(-2, 3)
        ..lineTo(2, 9)
        ..quadraticBezierTo(8, 1, 5, -11)
        ..close();
      c.drawPath(path, paint);
      break;
    case 14:
      path
        ..moveTo(0, -12)
        ..lineTo(4, -4)
        ..lineTo(9, -3)
        ..lineTo(5, 2)
        ..lineTo(6, 7)
        ..lineTo(0, 4)
        ..lineTo(-6, 7)
        ..lineTo(-5, 2)
        ..lineTo(-9, -3)
        ..lineTo(-4, -4)
        ..close();
      c.drawPath(path, paint);
      break;
    default:
      path
        ..moveTo(-7, 5)
        ..lineTo(-7, -4)
        ..lineTo(-3, 0)
        ..lineTo(0, -9)
        ..lineTo(3, 0)
        ..lineTo(7, -4)
        ..lineTo(7, 5)
        ..close();
      c.drawPath(path, paint);
  }
  c.drawCircle(
    Offset.zero,
    1.7,
    Paint()..color = Colors.white.withValues(alpha: alpha),
  );
  c.restore();
}

class SkinPreview extends CustomPainter {
  final Skin skin;
  SkinPreview(this.skin);
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawLine(
      Offset(size.width / 2, 12),
      Offset(size.width / 2, 42),
      Paint()
        ..color = skin.color
        ..strokeWidth = 2,
    );
    drawArrowHead(canvas, Offset(size.width / 2, 12), skin, 1);
  }

  @override
  bool shouldRepaint(covariant SkinPreview oldDelegate) =>
      skin != oldDelegate.skin;
}
