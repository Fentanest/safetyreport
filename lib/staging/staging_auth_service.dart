import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../services/app_storage_scope.dart';
import '../services/community_auth_service.dart';
import '../widgets/community_account_card.dart' show communityAuthNavigatorKey;
import 'staging_login_screen.dart';

/// Not imported by production main. Credentials exist only in the user's input.
class StagingAuthService extends CommunityAuthService {
  StagingAuthService({super.config, super.client}) : _passwordClient = client {
    if (!isStagingBuild) throw StateError('staging_flavor_required');
    if (super.config.supabaseUrl != 'https://v3-staging.worklazy.net') {
      throw StateError('staging_origin_required');
    }
  }
  final http.Client? _passwordClient;
  int _attempt = 0;
  Future<void> cancelPasswordAttempt() async {
    _attempt++;
    await cancelCandidate();
  }

  @override
  Future<CommunityStartOutcome> startLogin({bool switchAccount = false}) async {
    final navigator = communityAuthNavigatorKey.currentState;
    if (navigator == null) return CommunityStartOutcome.launchFailed;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => StagingLoginScreen(
            auth: this,
            onConnected: () async {
              navigator.pop();
            },
          ),
        ),
      ),
    );
    return CommunityStartOutcome.launched;
  }

  Future<void>? _tail;
  Future<bool> signInWithPassword(String email, String password) {
    final generation = ++_attempt;
    final previous = _tail;
    final complete = Completer<void>();
    _tail = complete.future;
    return () async {
      try {
        await previous;
        if (generation != _attempt) return false;
        return await _passwordOnce(email, password, generation);
      } finally {
        complete.complete();
      }
    }();
  }

  Future<bool> _passwordOnce(
    String email,
    String password,
    int generation,
  ) async {
    final client = _passwordClient ?? http.Client();
    try {
      final response = await client
          .post(
            config.authUri('token', {'grant_type': 'password'}),
            headers: {
              'apikey': config.publishableKey,
              'Content-Type': 'application/json',
            },
            body: jsonEncode({'email': email.trim(), 'password': password}),
          )
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200 || response.bodyBytes.length > 65536) {
        return false;
      }
      final body = (jsonDecode(utf8.decode(response.bodyBytes)) as Map)
          .cast<String, dynamic>();
      final offered =
          await offerAuthenticationTokens(body) ==
          CommunityLinkOutcome.confirmRequired;
      if (generation != _attempt) {
        await cancelCandidate();
        return false;
      }
      return offered;
    } catch (_) {
      return false;
    } finally {
      if (_passwordClient == null) client.close();
    }
  }
}
