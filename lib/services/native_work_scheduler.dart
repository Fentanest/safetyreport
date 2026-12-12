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
    policy: existingWorkPolicy?.name ?? 'keep',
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
    } catch (error) {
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
      if (!isIosApp) {
        // Android owns the shared write from admission through the durable
        // failure record. A denied registration must never create this key.
        if (error is! PlatformException ||
            (error.code != 'shared_work_fenced' &&
                error.code != 'schedule_failure_recorded')) {
          try {
            await channel.invokeMethod<bool>('recordSharedScheduleFailure', {
              'task': task,
            });
          } on PlatformException catch (diagnostic) {
            if (diagnostic.code != 'shared_work_fenced') {
              developer.log(
                'Shared work registration and diagnostic recording failed',
                name: 'native_work_scheduler',
                error: diagnostic.code,
              );
            }
          } on MissingPluginException {
            developer.log(
              'Shared work diagnostic channel unavailable',
              name: 'native_work_scheduler',
            );
          }
        }
        rethrow;
      }
      // The unsupported iOS path has no Android transfer family.
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          'community_schedule_failure',
          jsonEncode({
            'task': task,
            'code': 'unsupported_ios',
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
