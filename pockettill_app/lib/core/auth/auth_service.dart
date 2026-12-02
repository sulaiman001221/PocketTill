import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../shared/models/credit_customer.dart';
import '../../shared/models/credit_transaction.dart';
import '../../shared/models/extra_income.dart';
import '../../shared/models/product.dart';
import '../../shared/models/risk_log.dart';
import '../../shared/models/return_item.dart';
import '../../shared/models/return_record.dart';
import '../../shared/models/sale.dart';
import '../../shared/models/sale_item.dart';
import '../../shared/models/stock_event.dart';
import '../../shared/models/store_config.dart';
import '../../shared/models/sync_event.dart';
import '../../shared/repositories/store_config_repository.dart';
import '../database/isar_service.dart';
import '../hardware/hardware_detector.dart';
import '../storage/image_cache_service.dart';
import '../supabase/supabase_service.dart';
import '../sync/event_queue.dart';
import '../sync/reachability_service.dart';
import '../sync/restore_service.dart';
import '../sync/sync_service.dart';

/// Registration, login, logout, and session state against Supabase Auth,
/// using real phone OTP verification (Twilio Verify, WhatsApp channel) for
/// registration and password reset, and phone + password for login (no OTP
/// once this exact device+store pairing has ever been verified before - see
/// [login] for the new-device exception).
///
/// Device trust is per (device, store) pair, tracked in the `devices` table's
/// `verified_at` column - not a single "trusted device" per store. The same
/// physical device can independently hold verified rows for multiple store
/// accounts at once; each pairing only ever needs one OTP, the first time
/// it's used.
///
/// Registration and password reset are split across [requestOtp],
/// [verifyOtp], [setPassword], and (registration only) [createStore] so the
/// UI can insert an OTP-entry screen between requesting and verifying the
/// code. Offline-first: [StoreConfig] is never cleared on logout, so the app
/// keeps working locally without a session.
class AuthService {
  AuthService._();

  static const _uuid = Uuid();

  // REVIEWER_TEST_ACCOUNT - Google Play reviewers can't receive a real
  // WhatsApp/SMS OTP, so this one specific phone number skips the real
  // Twilio Verify round trip and accepts a fixed code instead. Every other
  // number is completely unaffected - see [requestOtp], [verifyOtp], and
  // [login] below for the three points this is checked, each gated on an
  // exact match against this constant. The backing account (phone-only, no
  // stores row) already exists in Supabase Auth with a fixed password that
  // never leaves this file; [verifyOtp] signs into it directly instead of
  // calling the real (and here, non-existent) OTP challenge.
  //
  // This is a real, dialable-looking SA number chosen to satisfy Play
  // Console's app-access form (an all-zeros placeholder was rejected there)
  // rather than an unassignable one - if a real customer ever registered
  // with this exact number, they'd collide with the reviewer account. Worth
  // rechecking occasionally that nobody has.
  //
  // Safe to delete this whole block, the matching branches below, and the
  // seeded Supabase Auth user once Play Store review no longer needs it.
  static const _reviewerTestPhone = '+27600000000';
  // Same number, formatted the way Supabase Auth actually stores/returns it
  // (no leading +) - needed to recognize the account from `currentUser`.
  static const _reviewerTestPhoneDigitsOnly = '27600000000';
  static const _reviewerTestOtp = '123456';
  static const _reviewerTestPassword = 'Reviewer#PocketTill2026';

  /// Normalizes any South African phone format to E.164 (`+27...`).
  ///
  /// Handles "071 234 5678", "0712345678", "27712345678", and
  /// "+27712345678" - all become "+27712345678".
  static String formatPhone(String raw) {
    final digitsAndPlus = raw.replaceAll(RegExp(r'[^\d+]'), '');

    if (digitsAndPlus.startsWith('+27')) return digitsAndPlus;
    if (digitsAndPlus.startsWith('27')) return '+$digitsAndPlus';
    if (digitsAndPlus.startsWith('0')) {
      return '+27${digitsAndPlus.substring(1)}';
    }
    return '+27$digitsAndPlus';
  }

  /// Validation message for a phone number typed into a form, or null if it
  /// is fine. [formatPhone] deliberately throws away everything that isn't a
  /// digit or '+', so without checking the raw text first a password typed
  /// into the phone field (digits + symbols + letters) collapses to just its
  /// digits and can still log in - found 2026-09-20.
  ///
  /// Only South African numbers are supported ([formatPhone] assumes +27).
  static String? phoneInputError(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;
    if (!RegExp(r'^\+?[0-9 \-]+$').hasMatch(text)) {
      return 'Phone number can only contain digits';
    }
    if (!RegExp(r'^\+27[0-9]{9}$').hasMatch(formatPhone(text))) {
      return 'Enter a valid number, like 071 234 5678';
    }
    return null;
  }

  /// Whether [phone] already has an account. Check before registering (to
  /// block duplicate sign-ups without sending an OTP or touching a
  /// password) or before a password-reset request (to block resets for
  /// numbers with no account).
  static Future<bool> phoneHasAccount(String phone) async {
    final result = await SupabaseService.supabaseClient.rpc(
      'phone_has_account',
      params: {'check_phone': formatPhone(phone)},
    );
    return result as bool;
  }

  /// Sends a 6-digit code to [phone] via Twilio Verify - WhatsApp by
  /// default, with SMS available as a fallback ([channel]) for stores
  /// without WhatsApp. Starts both registration and password reset -
  /// Supabase's phone auth has no separate "recovery" endpoint the way
  /// email auth does, so both flows send an OTP the same way.
  static Future<void> requestOtp(
    String phone, {
    OtpChannel channel = OtpChannel.whatsapp,
  }) {
    // REVIEWER_TEST_ACCOUNT - see the block comment at the top of this
    // class. No real OTP to send for this number; verifyOtp handles it
    // entirely on its own.
    if (formatPhone(phone) == _reviewerTestPhone) {
      return Future.value();
    }
    return SupabaseService.supabaseClient.auth.signInWithOtp(
      phone: formatPhone(phone),
      channel: channel,
    );
  }

  /// Verifies the code sent by [requestOtp]. Succeeds with a live session on
  /// a correct, unexpired code.
  static Future<void> verifyOtp({
    required String phone,
    required String token,
  }) async {
    // REVIEWER_TEST_ACCOUNT - see the block comment at the top of this
    // class. [requestOtp] never sent a real challenge for this number, so
    // there's nothing for the real verifyOTP call to check the code
    // against - instead, a correct fixed code signs straight into the
    // pre-provisioned reviewer account by password.
    if (formatPhone(phone) == _reviewerTestPhone) {
      if (token != _reviewerTestOtp) {
        throw Exception('Verification failed — no user returned');
      }
      final response = await SupabaseService.supabaseClient.auth
          .signInWithPassword(
            phone: _reviewerTestPhone,
            password: _reviewerTestPassword,
          );
      if (response.user == null) {
        throw Exception('Verification failed — no user returned');
      }
      return;
    }

    final response = await SupabaseService.supabaseClient.auth.verifyOTP(
      phone: formatPhone(phone),
      token: token,
      type: OtpType.sms,
    );
    if (response.user == null) {
      throw Exception('Verification failed — no user returned');
    }
  }

  /// Sets the password on the just-verified session. Call after [verifyOtp]
  /// succeeds, for both a new registration and a password reset.
  static Future<void> setPassword(String password) {
    // REVIEWER_TEST_ACCOUNT - see the block comment at the top of this
    // class. Deliberately a no-op: this account's password stays pinned to
    // the fixed value [login] always signs in with, so review keeps working
    // on every future run regardless of what gets typed here.
    if (SupabaseService.supabaseClient.auth.currentUser?.phone ==
        _reviewerTestPhoneDigitsOnly) {
      return Future.value();
    }
    return SupabaseService.supabaseClient.auth.updateUser(
      UserAttributes(password: password),
    );
  }

  /// Creates the `stores` row, marks this device+store pairing as verified
  /// (the registration OTP just proved phone ownership, so there's no need
  /// to challenge again immediately after), and saves [StoreConfig] locally.
  /// Call after [verifyOtp] and [setPassword] have both succeeded, so
  /// `auth.currentUser` is a real, password-protected, phone-verified
  /// account.
  ///
  /// Founding store status is never granted here - it's earned later purely
  /// through usage (see `check_founding_store_qualification` in Supabase),
  /// not by the act of registering under the first-100 cap. [otpChannel] is
  /// persisted so a later new-device login knows which channel to challenge
  /// this store's owner on.
  static Future<void> createStore({
    required String storeName,
    required String ownerName,
    required String ownerPhone,
    required OtpChannel otpChannel,
    String? address,
  }) async {
    final user = SupabaseService.supabaseClient.auth.currentUser;
    if (user == null) {
      throw Exception('createStore called with no authenticated user');
    }

    final repo = StoreConfigRepository(isar: IsarService.db);
    final existingConfig = await repo.get();
    // deviceId identifies this physical install, not any one store - the
    // same value is reused across every store account this device ever logs
    // into, so its per-store verification history in `devices` means
    // something (see the class doc comment).
    final deviceId = existingConfig?.deviceId ?? _uuid.v4();

    final store = await SupabaseService.supabaseClient
        .from('stores')
        .insert({
          'name': storeName,
          'owner_name': ownerName,
          'owner_phone': ownerPhone,
          'address': address,
          'auth_user_id': user.id,
          'is_beta_adopter': false,
          'otp_channel': otpChannel.name,
          'discount_rate': 1.0,
        })
        .select()
        .single();

    await SupabaseService.supabaseClient.from('devices').upsert({
      'id': deviceId,
      'store_id': store['uuid'],
      'device_name': HardwareDetector.deviceName(),
      'verified_at': DateTime.now().toUtc().toIso8601String(),
      'last_seen_at': DateTime.now().toUtc().toIso8601String(),
    });

    // Registering a brand-new store can never match whatever store was
    // previously configured on this device, so any cached data left over
    // from that old store must go the same way login's store-switch does -
    // see the matching comment in _completeLogin for why.
    // NOT cleared here: cachedCatalogueProducts. It's a shared, cross-store
    // catalogue cache, not this store's own data - see
    // CachedCatalogueProduct's doc comment.
    if (existingConfig != null && existingConfig.storeId.isNotEmpty) {
      await IsarService.db.writeTxn(() async {
        await IsarService.db.products.clear();
        await IsarService.db.sales.clear();
        await IsarService.db.saleItems.clear();
        await IsarService.db.creditCustomers.clear();
        await IsarService.db.creditTransactions.clear();
        await IsarService.db.returnRecords.clear();
        await IsarService.db.returnItems.clear();
        await IsarService.db.extraIncomes.clear();
        await IsarService.db.riskLogs.clear();
        await IsarService.db.syncEvents.clear();
        await IsarService.db.stockEvents.clear();
      });
      // Product photos are cached on disk by barcode alone, so the previous
      // store's photo for a shared barcode would otherwise keep showing under
      // this store - see the matching note in _completeLogin.
      await ImageCacheService.clearCache();
    }

    final config = StoreConfig()
      ..id = 1
      ..storeId = store['uuid'] as String
      ..storeName = storeName
      ..deviceId = deviceId
      ..ownerName = ownerName
      ..ownerPhone = ownerPhone
      ..address = address
      ..authUserId = user.id
      ..authPhone = user.phone
      ..isBetaAdopter = false
      ..isLoggedIn = true
      // This physical device's own settings, not the new store's - see the
      // matching comment in _completeLogin.
      ..scanSoundEnabled = existingConfig?.scanSoundEnabled ?? true
      ..paymentSoundEnabled = existingConfig?.paymentSoundEnabled ?? true
      // Matches the `stores` table's own column defaults - a brand-new
      // store row was inserted above without specifying either, so this
      // just mirrors what Postgres already applied server-side.
      ..useCatalogueImages = true
      ..imagesWifiOnly = false
      // A brand-new StoreConfig already has the correct default - no
      // repair needed, see StoreConfigRepository's one-time migration.
      ..imageDefaultsMigrated = true;

    await repo.save(config);
  }

  /// Signs in an existing store - phone + password only, no OTP, UNLESS this
  /// exact device+store pairing has never been verified before (checked
  /// against `devices.verified_at`, keyed on both `id` and `store_id`). In
  /// that case the password alone isn't enough: the result comes back with
  /// [LoginResult.needsDeviceVerification] set, an OTP has already been sent
  /// to the store owner's registered phone (via whichever channel they
  /// registered with), and the caller must show [OtpMode.newDeviceVerification]
  /// and call [completeNewDeviceLogin] once it succeeds before this device
  /// is actually let in. Once verified, this exact pairing never needs to be
  /// challenged again - a different device logging into this store, or this
  /// same device logging into a *different* store, each get their own
  /// independent verification history.
  static Future<LoginResult> login({
    required String phone,
    required String password,
  }) async {
    final formatted = formatPhone(phone);
    // REVIEWER_TEST_ACCOUNT - see the block comment at the top of this
    // class. The typed password is checked like any other account's (the
    // account's real password is pinned to the fixed value by [setPassword]
    // being a no-op for it) - this used to substitute the fixed password
    // for whatever was typed, so any password "worked" for this number,
    // which looks like an open backdoor to a reviewer. Only the new-device
    // OTP challenge is skipped for it.
    final isReviewerAccount = formatted == _reviewerTestPhone;

    final authResponse = await SupabaseService.supabaseClient.auth
        .signInWithPassword(phone: formatted, password: password);

    if (authResponse.user == null) {
      throw Exception('Login failed');
    }

    final store = await SupabaseService.supabaseClient
        .from('stores')
        .select()
        .eq('auth_user_id', authResponse.user!.id)
        .single();

    final repo = StoreConfigRepository(isar: IsarService.db);
    final existingConfig = await repo.get();
    final deviceId = existingConfig?.deviceId ?? _uuid.v4();

    // On this install's very first login attempt, persist the freshly
    // generated deviceId immediately - before the OTP round trip below,
    // which can fail (offline, the SMS/WhatsApp provider temporarily
    // refusing delivery) and leave the user retrying. Without this, a
    // retry generates a brand-new random deviceId every single time
    // (nothing was ever saved to reuse), so the device could never
    // actually finish verification even once the OTP problem clears -
    // found 2026-08-22 chasing exactly that. _completeLogin overwrites
    // this placeholder with real values once verification succeeds.
    if (existingConfig == null) {
      await repo.save(
        StoreConfig()
          ..id = 1
          ..deviceId = deviceId
          ..storeId = ''
          ..storeName = ''
          ..isLoggedIn = false,
      );
    }

    // REVIEWER_TEST_ACCOUNT - never challenge this account for a new
    // device: a fresh reviewer install/emulator would otherwise trip the
    // same new-device OTP flow every single time, right back to needing a
    // real SMS/WhatsApp delivery this account can never receive.
    final verified =
        isReviewerAccount ||
        await _isDeviceVerified(deviceId: deviceId, storeId: store['uuid'] as String);

    if (!verified) {
      final channel = _channelFromName(store['otp_channel'] as String?);
      // The password check above already succeeded - a failure here is the
      // SMS/WhatsApp provider, not a credentials problem, and must never be
      // allowed to fall through to the generic AuthException handling a
      // caller uses for a wrong password. This is a real failure mode, not
      // theoretical: an SMS/Verify provider can temporarily refuse to
      // deliver to a specific number (rate limiting, an anti-fraud block,
      // etc.), and until this was added, that surfaced as a wildly
      // misleading "incorrect phone number or password" - found 2026-08-22
      // when exactly this happened to a real number mid-session.
      try {
        await requestOtp(formatted, channel: channel);
      } catch (error) {
        // signInWithPassword above already created a real, valid session -
        // left alone, that's a session with nothing safe to resume into
        // (no verified device, and on a brand-new install, only the bare
        // placeholder StoreConfig saved above). A relaunch would find
        // isLoggedIn true and fall through toward ShellScreen with no real
        // store to show - discovered 2026-08-22 chasing exactly that.
        // Best-effort: a failed sign-out here must not mask the real error.
        try {
          await SupabaseService.supabaseClient.auth.signOut(
            scope: SignOutScope.local,
          );
        } catch (_) {}
        throw OtpDeliveryFailedException(_describeOtpFailure(error));
      }
      return LoginResult._(
        needsDeviceVerification: true,
        store: store,
        deviceId: deviceId,
        phone: formatted,
        otpChannel: channel,
      );
    }

    await _completeLogin(
      user: authResponse.user!,
      store: store,
      deviceId: deviceId,
      existingConfig: existingConfig,
      formattedPhone: formatted,
    );
    return const LoginResult._(needsDeviceVerification: false);
  }

  /// Finishes a login that [login] flagged as [LoginResult.needsDeviceVerification]
  /// - call once [OtpVerificationScreen] reports the code as verified. Marks
  /// this device+store pairing as verified server-side before completing the
  /// same steps an already-trusted login does.
  static Future<void> completeNewDeviceLogin(LoginResult result) async {
    final user = SupabaseService.supabaseClient.auth.currentUser;
    if (user == null) {
      throw Exception('No session after device verification');
    }

    final store = result.store!;
    final deviceId = result.deviceId!;

    await SupabaseService.supabaseClient.from('devices').upsert({
      'id': deviceId,
      'store_id': store['uuid'],
      'device_name': HardwareDetector.deviceName(),
      'verified_at': DateTime.now().toUtc().toIso8601String(),
      'last_seen_at': DateTime.now().toUtc().toIso8601String(),
    });

    final repo = StoreConfigRepository(isar: IsarService.db);
    final existingConfig = await repo.get();

    await _completeLogin(
      user: user,
      store: store,
      deviceId: deviceId,
      existingConfig: existingConfig,
      formattedPhone: result.phone!,
    );
  }

  /// Call if the user backs out of [OtpMode.newDeviceVerification] without
  /// completing it. [login]'s `signInWithPassword` call already established
  /// a live session on this device before the device-mismatch was even
  /// detected (Supabase's password grant doesn't support pausing that) - so
  /// without this, an abandoned verification would still leave a valid,
  /// unverified session sitting in local storage that a later app open could
  /// mistake for a trusted one. Revokes it server-side (not just locally) so
  /// it can't be resumed at all.
  static Future<void> abandonNewDeviceVerification() {
    return SupabaseService.supabaseClient.auth.signOut(
      scope: SignOutScope.local,
    );
  }

  /// Checked on every app open (see `SplashScreen`) for a device that
  /// already holds a valid session: confirms this device+store pairing is
  /// still verified before letting it straight into the app. This is the
  /// backstop for [login]'s device check - it's what catches an abandoned
  /// new-device verification that was never explicitly cancelled (e.g. the
  /// app was killed instead), since that path never reaches
  /// [abandonNewDeviceVerification].
  ///
  /// Returns null if this device is verified for this store (or trust can't
  /// currently be checked - fails open on a network error, since PocketTill
  /// works fully offline once set up and a connectivity blip shouldn't lock
  /// a legitimately-trusted device out of its own app). Otherwise returns a
  /// [LoginResult] with an OTP already sent, ready for
  /// [OtpMode.newDeviceVerification] the same as a fresh login.
  static Future<LoginResult?> checkDeviceTrust() async {
    final repo = StoreConfigRepository(isar: IsarService.db);
    final config = await repo.get();
    if (config == null || config.storeId.isEmpty) return null;

    // REVIEWER_TEST_ACCOUNT - see the block comment at the top of this
    // class. [login] already skips this account's device check entirely,
    // but this is a *second*, independent path that reaches the same
    // check (a cold app open with an existing session, not a fresh login)
    // - missing here meant the reviewer account could still land on a
    // real OTP screen (for a number that can never receive one) on
    // relaunch, even though a fresh login always bypassed it cleanly.
    // Found 2026-08-22.
    if (config.authPhone == _reviewerTestPhone) return null;

    try {
      final store = await SupabaseService.supabaseClient
          .from('stores')
          .select()
          .eq('uuid', config.storeId)
          .single()
          .timeout(const Duration(seconds: 4));

      final verified = await _isDeviceVerified(
        deviceId: config.deviceId,
        storeId: config.storeId,
      );
      if (verified) return null;

      final channel = _channelFromName(store['otp_channel'] as String?);
      final phone = config.authPhone ?? formatPhone(config.ownerPhone ?? '');
      await requestOtp(phone, channel: channel);
      return LoginResult._(
        needsDeviceVerification: true,
        store: store,
        deviceId: config.deviceId,
        phone: phone,
        otpChannel: channel,
      );
    } catch (_) {
      return null;
    }
  }

  static OtpChannel _channelFromName(String? name) {
    return name == 'sms' ? OtpChannel.sms : OtpChannel.whatsapp;
  }

  /// Turns a raw OTP-send failure into a short, honest message - detects
  /// the specific case of the SMS/WhatsApp provider temporarily refusing to
  /// deliver to this number (an anti-fraud block, seen in production as
  /// Twilio error 60410) so that case reads as "try again shortly" rather
  /// than a generic, less actionable connection message.
  static String _describeOtpFailure(Object error) {
    final message = error.toString().toLowerCase();
    if (message.contains('blocked') || message.contains('60410')) {
      return 'Your phone number is temporarily blocked by our SMS/WhatsApp '
          'provider. This usually clears on its own - please try again '
          'shortly, or contact support if it persists.';
    }
    return 'Could not send the verification code. Please check your '
        'connection and try again.';
  }

  /// Whether `devices` already has a verified row for this exact
  /// (deviceId, storeId) pairing - the single source of truth for whether a
  /// login needs the new-device OTP challenge.
  ///
  /// Timeout-bounded: [checkDeviceTrust] (called on every app open for an
  /// already-logged-in device) relies on this failing fast rather than
  /// hanging on a degraded/offline connection - without a bound here, a
  /// weak signal could leave SplashScreen sitting well past the default
  /// HTTP client timeout before its own catch-all finally let an
  /// already-trusted device back into the app it's supposed to keep
  /// working in fully offline. Found 2026-08-22.
  static Future<bool> _isDeviceVerified({
    required String deviceId,
    required String storeId,
  }) async {
    final row = await SupabaseService.supabaseClient
        .from('devices')
        .select('verified_at')
        .eq('id', deviceId)
        .eq('store_id', storeId)
        .maybeSingle()
        .timeout(const Duration(seconds: 4));
    return row != null && row['verified_at'] != null;
  }

  /// Shared tail end of a successful login, whether it needed device
  /// verification or not: records this device as the store's device, and
  /// saves [StoreConfig] locally.
  static Future<void> _completeLogin({
    required User user,
    required Map<String, dynamic> store,
    required String deviceId,
    required StoreConfig? existingConfig,
    required String formattedPhone,
  }) async {
    await SupabaseService.supabaseClient.from('devices').upsert({
      'id': deviceId,
      'store_id': store['uuid'],
      'device_name': HardwareDetector.deviceName(),
      'last_seen_at': DateTime.now().toUtc().toIso8601String(),
      // REVIEWER_TEST_ACCOUNT - login() bypasses the OTP challenge
      // entirely for this phone (see isReviewerAccount there), so it never
      // goes through completeNewDeviceLogin - the only other place that
      // sets verified_at. Omitting it here left this upsert's very first
      // insert for a reviewer device with verified_at permanently null,
      // which SyncService's per-cycle isThisDeviceRevoked check (added
      // 2026-09-09) reads as "this device was revoked" - kicking the
      // reviewer out mid-session with the "signed out from another device"
      // banner on every single use. Found 2026-09-09.
      if (formattedPhone == _reviewerTestPhone)
        'verified_at': DateTime.now().toUtc().toIso8601String(),
    });

    // Forced single-active-device logout removed 2026-09-09 - it didn't
    // actually prevent conflicting writes (two devices could still both be
    // logged in and working *offline* simultaneously, neither yet revoked),
    // and now that stock is event-sourced (see stock_events/
    // RealtimeStockSyncService) there's no correctness reason to kick any
    // other device out on a fresh login. Device trust itself is untouched -
    // `devices.verified_at` (checked above via `_isDeviceVerified`) still
    // gates a genuinely new device behind OTP; only the "and then revoke
    // everyone else" step is gone. `stores.active_device_id` is left in
    // place, just unused, rather than dropping the column for no functional
    // benefit. See Settings > Active Devices for the new, explicit,
    // per-device "Log out this device" replacement.
    final isSwitchingStore =
        existingConfig != null && existingConfig.storeId != store['uuid'];

    // Every business-data collection is local-first with no store_id column
    // of its own - the app was built assuming one physical device belongs to
    // exactly one store forever, so nothing else ever scopes reads by store.
    // Logging into a *different* store on a device that already has another
    // store's data cached would otherwise keep showing that old store's
    // products/sales/customers under the new login. Clearing it here is the
    // only thing that makes the two stores' local data no longer collide -
    // [RestoreService] below is what repopulates this store's own history
    // afterward.
    // NOT cleared here either: cachedCatalogueProducts - same reasoning as
    // createStore's matching block above.
    if (isSwitchingStore) {
      await IsarService.db.writeTxn(() async {
        await IsarService.db.products.clear();
        await IsarService.db.sales.clear();
        await IsarService.db.saleItems.clear();
        await IsarService.db.creditCustomers.clear();
        await IsarService.db.creditTransactions.clear();
        await IsarService.db.returnRecords.clear();
        await IsarService.db.returnItems.clear();
        await IsarService.db.extraIncomes.clear();
        await IsarService.db.riskLogs.clear();
        await IsarService.db.syncEvents.clear();
        await IsarService.db.stockEvents.clear();
      });
      // The on-disk product photo cache is keyed by barcode only, not by
      // store: without this, store A's photo for a barcode both stores sell
      // kept displaying under store B (the "image leak" between accounts,
      // reported 2026-09-24 - the shared-storage-file cause was fixed
      // server-side, but this device-side copy survived every switch).
      await ImageCacheService.clearCache();
    }

    final config = StoreConfig()
      ..id = 1
      ..storeId = store['uuid'] as String
      ..storeName = store['name'] as String
      ..deviceId = deviceId
      ..ownerName = store['owner_name'] as String? ?? ''
      ..ownerPhone = store['owner_phone'] as String? ?? ''
      ..address = store['address'] as String?
      ..authUserId = user.id
      ..authPhone = formattedPhone
      ..isBetaAdopter = store['is_beta_adopter'] as bool? ?? false
      ..isLoggedIn = true
      // Logging back in on a device that has already synced before isn't a
      // fresh start - carry the timestamp over rather than resetting it to
      // null, which would otherwise make the 30-day "never synced" warning
      // fire on every single login regardless of real sync history. A
      // different store, though, has no shared history to carry over.
      ..lastSyncedAt = isSwitchingStore ? null : existingConfig?.lastSyncedAt
      // Sound preferences are this physical device's own settings, not the
      // store's - carry them forward on every login (switch or not) rather
      // than silently resetting to the class default, which is what a
      // fresh `StoreConfig()` here would otherwise do every single login.
      ..scanSoundEnabled = existingConfig?.scanSoundEnabled ?? true
      ..paymentSoundEnabled = existingConfig?.paymentSoundEnabled ?? true
      // "Use PocketTill catalogue images" DOES belong to the store (synced
      // via store_profile), so it's read from the fetched `stores` row
      // itself, not carried over from whatever device-local config existed
      // before - this is what makes it "survive a reinstall" per spec.
      ..useCatalogueImages = store['use_catalogue_images'] as bool? ?? true
      // WiFi-only is a per-device preference (2026-09-22 - found applying
      // itself to every device on the account the moment one owner toggled
      // it, which is wrong since not every phone is on the same data plan)
      // - carried over like the sound prefs above, never read from `stores`.
      ..imagesWifiOnly = existingConfig?.imagesWifiOnly ?? false
      // Read straight from the `stores` row above, which is always
      // correct - no repair needed, see StoreConfigRepository's one-time
      // migration.
      ..imageDefaultsMigrated = true;

    final repo = StoreConfigRepository(isar: IsarService.db);
    await repo.save(config);

    // Repopulates this store's own history whenever the local cache is
    // empty - after the clear above, after a reinstall, or on a brand-new
    // device logging into an existing account for the first time. Awaited
    // here so it's covered by whichever loading spinner already wraps
    // login/OTP verification - the user reaching the home screen is the
    // signal their data is ready, not something they should have to wait on
    // separately. Best-effort: a failed restore (e.g. connectivity drops
    // mid-pull) must not block login itself - it just leaves local data
    // empty until the next successful login retries it.
    try {
      await RestoreService(isar: IsarService.db).restoreIfEmpty(
        store['uuid'] as String,
      );
    } catch (_) {
      // Swallowed deliberately - see comment above.
    }
  }

  /// Signs out of Supabase Auth. [StoreConfig] is kept (marked logged out
  /// only) so the app still works offline until the next login.
  ///
  /// Uses [SignOutScope.local]: it ends *this device's* session on the
  /// server (its refresh token is revoked there, not just forgotten locally)
  /// and leaves every other device's session alone. Every device of a store
  /// signs in as the same Supabase user, so [SignOutScope.global] here signed
  /// out all of them - not immediately, but the next time each one tried to
  /// refresh its access token (up to an hour later), when it got "Your
  /// session has expired" with no warning. Found 2026-09-20 when logging one
  /// phone out expired the other mid-test.
  ///
  /// Throws [UnsyncedChangesException] instead of signing out if there are
  /// local changes still waiting to reach Supabase and no connectivity to
  /// push them first. This is the last moment this store's own session can
  /// push them under its own identity - once signed out, only a later login
  /// to *this same store* would resync them safely; a different store
  /// logging in on this device first would clear them for good (see the
  /// isSwitchingStore note in [_completeLogin]), so they cannot be silently
  /// left pending.
  static Future<void> logout({ReachabilityService? reachability}) async {
    final isar = IsarService.db;
    final eventQueue = EventQueue(isar);

    var pending = await eventQueue.pendingCount();
    if (pending > 0) {
      // Offline with changes waiting: say so now. A sync attempt with no
      // connection can only fail, and takes a long time to give up.
      if (reachability != null && !await reachability.ensureReachable()) {
        throw const UnsyncedChangesException();
      }
      try {
        await SyncService(isar: isar, eventQueue: eventQueue)
            .sync()
            .timeout(const Duration(seconds: 30));
      } on TimeoutException {
        // A connection too poor to finish in time - the pending count below
        // decides whether anything is actually left unsent.
      }
      pending = await eventQueue.pendingCount();
    }
    if (pending > 0) {
      throw const UnsyncedChangesException();
    }

    await SupabaseService.supabaseClient.auth.signOut(
      scope: SignOutScope.local,
    );

    final repo = StoreConfigRepository(isar: isar);
    final config = await repo.get();
    if (config != null) {
      config.isLoggedIn = false;
      await repo.save(config);
    }
  }

  /// Whether this device still has a usable session.
  ///
  /// Deliberately not just `session != null && !session.isExpired`:
  /// [Session.isExpired] describes the *access* token, which lives about an
  /// hour, while the refresh token behind it lives far longer. Treating an
  /// expired access token as "logged out" signed users out of a perfectly
  /// good session any time the app had been closed longer than the access
  /// token's lifetime - and it self-corrected on the *next* open (Supabase
  /// refreshes in the background at startup, so by then the stored token
  /// was fresh again), which is exactly the "login screen once, then fine"
  /// behaviour that made it look intermittent.
  ///
  /// So an expired access token is refreshed here before deciding, and only
  /// a definitively rejected refresh token counts as signed out.
  static Future<bool> get isLoggedIn async {
    final auth = SupabaseService.supabaseClient.auth;
    final session = auth.currentSession;
    if (session == null) return false;
    if (!session.isExpired) return true;

    try {
      final response = await auth
          .refreshSession()
          .timeout(const Duration(seconds: 4));
      return response.session != null;
    } on TimeoutException {
      // Same reasoning as AuthRetryableFetchException just below - a
      // degraded connection can hang well past a reasonable wait instead
      // of failing outright, and SplashScreen is sitting on this call the
      // whole time (see its own doc comment on the cost of a false
      // "offline" reading here). Bounding it directly is what actually
      // fixes the "stuck on the splash screen when offline" symptom this
      // was found from - AuthRetryableFetchException alone never fired
      // because the request hadn't failed, it just hadn't finished.
      // Found 2026-08-22.
      return true;
    } on AuthRetryableFetchException {
      // Offline/unreachable - can't confirm either way. PocketTill works
      // fully offline once set up, so a connectivity blip must never eject
      // a user whose refresh token is almost certainly still valid; the
      // next successful refresh (or a real rejection) settles it later.
      return true;
    } catch (_) {
      // The refresh token itself was rejected - revoked (e.g. by a login on
      // another device) or genuinely expired. A real sign-out.
      return false;
    }
  }

  /// Whether this device has been remotely logged out via Settings > Active
  /// Devices, as opposed to a natural token expiry. Used by [ShellScreen]'s
  /// auth-state listener to decide which message to show after an
  /// involuntary sign-out - kept mostly for defensiveness now rather than
  /// as the primary detection path.
  ///
  /// Since the forced single-active-device logout (and its
  /// `auth.signOut(scope: .others)` call) was removed 2026-09-09, "Log out
  /// this device" only clears `devices.verified_at` - it never revokes the
  /// actual Supabase session/refresh token, deliberately (a true per-device
  /// token revoke needs the GoTrue admin API, i.e. a new Edge Function -
  /// out of scope for this change). That means a revoked device's token
  /// technically stays valid/refreshable, so `onAuthStateChange` won't
  /// actually fire a `sessionExpired` event for this reason anymore -
  /// [SyncService.displacedByAnotherDevice] (checked every sync cycle via
  /// [SupabaseService.isThisDeviceRevoked]) is the real, reliable detection
  /// path now. This just covers the edge case of an actual token-level
  /// event happening to fire for some other reason while this device also
  /// happens to be revoked. Best-effort: returns false on any error (e.g.
  /// offline) rather than throwing, since the caller's fallback (a generic
  /// "session expired" message) is the safe default when this can't be
  /// confirmed.
  static Future<bool> wasSignedOutByNewDevice({
    required String storeId,
    required String deviceId,
  }) {
    return SupabaseService.isThisDeviceRevoked(
      storeId: storeId,
      deviceId: deviceId,
    );
  }
}

/// Outcome of [AuthService.login] or [AuthService.checkDeviceTrust]. Either
/// nothing more is needed, or this device must pass
/// [OtpMode.newDeviceVerification] - [store], [deviceId], [phone], and
/// [otpChannel] carry everything [AuthService.completeNewDeviceLogin] and
/// the OTP screen need to finish that.
class LoginResult {
  const LoginResult._({
    required this.needsDeviceVerification,
    this.store,
    this.deviceId,
    this.phone,
    this.otpChannel,
  });

  final bool needsDeviceVerification;
  final Map<String, dynamic>? store;
  final String? deviceId;
  final String? phone;
  final OtpChannel? otpChannel;
}

/// Thrown by [AuthService.logout] when local changes haven't finished
/// syncing and there's no connectivity to flush them before signing out.
class UnsyncedChangesException implements Exception {
  const UnsyncedChangesException();
}

/// Thrown by [AuthService.login] when the password check succeeds but the
/// required new-device verification code could not be sent - kept distinct
/// from [AuthException] so the UI can tell "wrong password" apart from
/// "correct password, but the OTP provider couldn't deliver right now"
/// instead of showing a misleading "incorrect password" message for a
/// completely different failure.
class OtpDeliveryFailedException implements Exception {
  const OtpDeliveryFailedException(this.message);
  final String message;
}
