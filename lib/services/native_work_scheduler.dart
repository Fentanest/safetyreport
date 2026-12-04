import 'app_platform_capabilities.dart';
import 'dart:convert';
import 'dart:developer' as developer;
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

const communityStatusTaskName = 'community-status-check-v3';
const personalLoginWorkName = 'standalone-daily-login-check';
const personalLoginTaskName = 'standaloneDailyLoginCheck';
const personalLoginFrequency = Duration(hours: 24);
const personalLoginDelay = Duration(hours: 6);

/// Current-build named-entrypoint Workers. Compatible task names remain dispatcher inputs.
class NativeWorkScheduler {
  const NativeWorkScheduler();
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  static const _personalDiagnostics = MethodChannel(
    'com.fentanest.app_file_storage/files',
  );

  Future<void> registerPeriodicTask(
    String unique,
    String task, {
    required Duration frequency,
    Duration? initialDelay,
    Constraints? constraints,
    ExistingPeriodicWorkPolicy? existingWorkPolicy,
  }) => _register(
    unique,
    task,
    frequency: frequency,
    delay: initialDelay,
    constraints: constraints,
  );
  Future<void> registerOneOffTask(
    String unique,
    String task, {
    Duration? initialDelay,
    Constraints? constraints,
    ExistingWorkPolicy? existingWorkPolicy,
  }) => _register(
    unique,
    task,
    delay: initialDelay,
    constraints: constraints,
    policy: existingWorkPolicy?.name ?? 'keep',
  );

  Future<void> _register(
    String unique,
    String task, {
    Duration? frequency,
    Duration? delay,
    Constraints? constraints,
    String policy = 'keep',
  }) async {
    try {
      if (isIosApp) {
        throw UnsupportedError('이 기기에서는 백그라운드 동기화를 아직 지원하지 않아요.');
      }
      final receipt = await channel
          .invokeMapMethod<String, Object?>('scheduleWork', {
            'unique': unique,
            'task': task,
            'frequency_ms': frequency?.inMilliseconds,
            'delay_ms': delay?.inMilliseconds ?? 0,
            'policy': policy,
            'battery_not_low': constraints?.requiresBatteryNotLow ?? false,
          });
      if (receipt?['registered'] != true) {
        throw StateError('schedule_not_confirmed');
      }
    } catch (_) {
      final personal =
          unique == personalLoginWorkName &&
          task == personalLoginTaskName &&
          frequency == personalLoginFrequency &&
          delay == personalLoginDelay &&
          constraints?.requiresBatteryNotLow == true;
      if (personal) {
        if (isIosApp) {
          developer.log(
            'Personal login check scheduling is unavailable',
            name: 'personal_login_work',
          );
        } else {
          try {
            final recorded = await _personalDiagnostics.invokeMethod<bool>(
              'recordPersonalLoginScheduleFailure',
            );
            if (recorded != true) {
              throw StateError('personal_schedule_failure_not_recorded');
            }
          } catch (storageError) {
            developer.log(
              'Personal login check registration and diagnostic recording failed',
              name: 'personal_login_work',
              error: storageError.runtimeType,
            );
          }
        }
        rethrow;
      }
      // Independent of community.db, also works during its bootstrap failure.
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'community_schedule_failure',
          jsonEncode({
            'task': task,
            'code': isIosApp
                ? 'unsupported_ios'
                : 'schedule_registration_failed',
            'at': DateTime.now().toUtc().toIso8601String(),
          }),
        );
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> cancelByUniqueName(String unique) async {
    if (isIosApp) {
      throw UnsupportedError('이 기기에서는 백그라운드 동기화를 아직 지원하지 않아요.');
    }
    await channel.invokeMethod<void>('cancelWork', {'unique': unique});
  }

  static Future<void> ensureStatusCheck() =>
      const NativeWorkScheduler().registerPeriodicTask(
        communityStatusTaskName,
        communityStatusTaskName,
        frequency: const Duration(minutes: 15),
        constraints: Constraints(networkType: NetworkType.connected),
      );
}
