import 'package:budget/database/tables.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Importing a backup replaces this device's data with rows whose "last
/// modified" times are old. Other devices only pull rows modified after
/// their last sync, so the imported data must be marked as changed now.
void main() {
  late FinanceDatabase db;
  final old = DateTime(2026, 1, 1);
  final lastSyncedByPhone = DateTime(2026, 6, 1);
  final importedAt = DateTime(2026, 12, 19, 9);

  setUp(() async {
    db = FinanceDatabase(NativeDatabase.memory());
    await db.into(db.wallets).insert(WalletsCompanion.insert(
        walletPk: const Value('w1'),
        name: 'Cash',
        order: 0,
        dateTimeModified: Value(old)));
    await db.into(db.categories).insert(CategoriesCompanion.insert(
        categoryPk: const Value('c1'),
        name: 'Food',
        order: 0,
        dateTimeModified: Value(old)));
    await db.into(db.transactions).insert(TransactionsCompanion.insert(
        transactionPk: const Value('t1'),
        name: 'Old lunch',
        amount: -12,
        note: '',
        categoryFk: 'c1',
        walletFk: const Value('w1'),
        income: const Value(false),
        dateTimeModified: Value(old)));
  });

  tearDown(() => db.close());

  test('without marking, the other device would skip imported rows',
      () async {
    expect(await db.getAllNewTransactions(lastSyncedByPhone), isEmpty);
  });

  test('after an import, every imported row is sent to other devices',
      () async {
    await db.markAllDataChangedForSync(importedAt);
    expect((await db.getAllNewTransactions(lastSyncedByPhone)).single.name,
        'Old lunch');
    expect((await db.getAllNewWallets(lastSyncedByPhone)).single.name, 'Cash');
    expect(
        (await db.getAllNewCategories(lastSyncedByPhone)).single.name, 'Food');
  });

  test('every synced table is marked, so nothing is left behind', () async {
    await db.markAllDataChangedForSync(importedAt);
    for (final table in [
      'wallets',
      'categories',
      'transactions',
      'budgets',
      'category_budget_limits',
      'associated_titles',
      'scanner_templates',
      'objectives',
    ]) {
      final stale = await db
          .customSelect(
              'SELECT COUNT(*) AS n FROM $table WHERE date_time_modified < ?',
              variables: [Variable.withDateTime(importedAt)])
          .getSingle();
      expect(stale.read<int>('n'), 0, reason: table);
    }
  });
}
