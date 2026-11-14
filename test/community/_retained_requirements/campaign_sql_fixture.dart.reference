// Explicit raw SQL runner for standalone domain algorithms/DDL seeds only.
// Product unit tests use AuthorizedSqlFixture and its original UnitAuthSession.
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:sqflite/sqflite.dart';

CampaignStore campaignSqlFixture(Database db) => CampaignStore.sqlFixture(
  db,
  transaction: <T>(action) => db.transaction<T>(action, exclusive: true),
);
