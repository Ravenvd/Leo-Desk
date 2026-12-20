import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../../../core/database/app_database.dart';
import '../../../core/sync/sync_engine.dart';
import '../models/bill.dart';
import '../models/bill_item.dart';

class BillSyncReconciliation {
  final Bill bill;
  final List<BillItem> items;

  const BillSyncReconciliation({required this.bill, required this.items});
}

class BillRepository {
  final Database? database;
  final bool isNumberAuthority;

  /// Windows assigns canonical bill numbers. Android retains a UUID placeholder
  /// until the Windows host returns the canonical record in the next pull.
  BillRepository({this.database, bool? isNumberAuthority})
    : isNumberAuthority = isNumberAuthority ?? Platform.isWindows;

  Future<Database> get _db async {
    return database ?? await AppDatabase.database;
  }

  Future<Bill?> getByOrderUuid(String orderUuid) async {
    final db = await _db;
    final maps = await db.query(
      'bills',
      where: 'order_uuid = ?',
      whereArgs: [orderUuid],
      limit: 1,
    );
    return maps.isEmpty ? null : Bill.fromMap(maps.first);
  }

  Future<int> insert({
    required Bill bill,
    required List<BillItem> items,
  }) async {
    if (items.isEmpty) {
      throw ArgumentError('A bill must contain at least one item.');
    }

    final db = await _db;
    var customerUuid = bill.customerUuid;
    if (customerUuid == null) {
      final customers = await db.query(
        'customers',
        columns: ['uuid'],
        where: 'id = ?',
        whereArgs: [bill.customerId],
        limit: 1,
      );
      if (customers.isNotEmpty) {
        customerUuid = customers.first['uuid'] as String;
      }
    }

    final localBill = bill.copyWith(
      syncStatus: 'pending',
      customerUuid: customerUuid,
      billNumber: 'PENDING-${bill.uuid}',
    );

    return db.transaction((txn) async {
      final billId = await txn.insert('bills', localBill.toMap()..remove('id'));
      if (isNumberAuthority) {
        await txn.update(
          'bills',
          {'bill_number': _formatBillNumber(bill.billDate, billId)},
          where: 'id = ?',
          whereArgs: [billId],
        );
      }
      for (final item in items) {
        await txn.insert(
          'bill_items',
          item.toMap()
            ..remove('id')
            ..['bill_id'] = billId,
        );
      }
      return billId;
    });
  }

  /// Reconciles a pushed bill on Windows and returns the complete canonical
  /// graph. UUID wins over incoming fields; distinct bill-number collisions
  /// are resolved by SyncEngine.
  Future<BillSyncReconciliation> reconcileFromSync(
    Bill incomingBill,
    List<BillItem> incomingItems,
  ) async {
    final db = await _db;

    return db.transaction((txn) async {
      // Resolve UUID identity before inspecting any client-supplied foreign
      // keys. A retry must receive the complete Windows graph even if its
      // stale payload contains obsolete customer/order references.
      var existingRows = await txn.query('bills');
      var existingBills = existingRows
          .map(Bill.fromMap)
          .toList(growable: false);
      final sameUuid = existingBills.where(
        (bill) => bill.uuid == incomingBill.uuid,
      );
      if (sameUuid.isNotEmpty) {
        final canonical = sameUuid.first;
        final itemRows = await txn.query(
          'bill_items',
          where: 'bill_id = ?',
          whereArgs: [canonical.id],
          orderBy: 'id ASC',
        );
        return BillSyncReconciliation(
          bill: canonical,
          items: itemRows.map(BillItem.fromMap).toList(growable: false),
        );
      }

      if (incomingItems.isEmpty) {
        throw StateError('A bill must contain at least one item.');
      }

      final customerUuid = incomingBill.customerUuid;
      if (customerUuid == null || customerUuid.trim().isEmpty) {
        throw StateError('Bill customer UUID is required.');
      }

      final customers = await txn.query(
        'customers',
        columns: ['id'],
        where: 'uuid = ?',
        whereArgs: [customerUuid],
        limit: 1,
      );
      if (customers.isEmpty) {
        throw StateError('Bill customer does not exist on Windows.');
      }

      int? orderId;
      if (incomingBill.orderUuid != null) {
        final orders = await txn.query(
          'orders',
          columns: ['id'],
          where: 'uuid = ?',
          whereArgs: [incomingBill.orderUuid],
          limit: 1,
        );
        if (orders.isEmpty) {
          throw StateError('Bill order does not exist on Windows.');
        }
        orderId = orders.first['id'] as int;
      }

      // A different UUID cannot take over an order that already has a bill.
      if (incomingBill.orderUuid != null) {
        final orderOwners = await txn.query(
          'bills',
          columns: ['uuid'],
          where: 'order_uuid = ? AND uuid != ?',
          whereArgs: [incomingBill.orderUuid, incomingBill.uuid],
          limit: 1,
        );
        if (orderOwners.isNotEmpty) {
          throw StateError('A different bill already exists for this order.');
        }
      }

      existingRows = await txn.query('bills');
      existingBills = existingRows
          .map(Bill.fromMap)
          .toList(growable: false);

      // Android sends a UUID placeholder, not a proposed Windows number.
      // Derive a Windows number before collision reconciliation.
      final requestedNumber = incomingBill.billNumber.trim();
      var canonicalCandidate = incomingBill;
      if (requestedNumber.isEmpty ||
          requestedNumber.startsWith('PENDING-')) {
        final highestLocalId = existingBills.fold<int>(
          0,
          (highest, bill) => bill.id != null && bill.id! > highest
              ? bill.id!
              : highest,
        );
        canonicalCandidate = incomingBill.copyWith(
          billNumber: _formatBillNumber(
            incomingBill.billDate,
            highestLocalId + 1,
          ),
        );
      }

      final incoming = canonicalCandidate.copyWith(
        customerId: customers.first['id'] as int,
        orderId: orderId,
        syncStatus: 'synced',
      );
      final engine = const SyncEngine();
      final decision = engine.reconcileNumberedRecord<Bill>(
        incomingRecord: incoming,
        existingRecords: existingBills,
        uuidOf: (record) => record.uuid,
        numberOf: (record) => record.billNumber,
        withCanonicalNumber: (record, number) =>
            record.copyWith(billNumber: number),
      );
      final canonical = decision.canonicalRecord;
      final billId = await txn.insert('bills', canonical.toMap()..remove('id'));

      for (final item in incomingItems) {
        await txn.insert(
          'bill_items',
          item.toMap()
            ..remove('id')
            ..['bill_id'] = billId,
        );
      }

      final canonicalItems = await txn.query(
        'bill_items',
        where: 'bill_id = ?',
        whereArgs: [billId],
        orderBy: 'id ASC',
      );
      return BillSyncReconciliation(
        bill: canonical.copyWith(id: billId, syncStatus: 'synced'),
        items: canonicalItems.map(BillItem.fromMap).toList(growable: false),
      );
    });
  }

  /// Applies a Windows canonical bill locally without overwriting a pending
  /// copy of the same UUID or silently losing an unrelated bill-number owner.
  Future<bool> upsertFromSync(
    Bill bill,
    List<BillItem> items, {
    bool force = false,
  }) async {
    final db = await _db;

    return db.transaction((txn) async {
      final existing = await txn.query(
        'bills',
        where: 'uuid = ?',
        whereArgs: [bill.uuid],
        limit: 1,
      );

      if (!force &&
          existing.isNotEmpty &&
          existing.first['sync_status'] == 'pending') {
        return false;
      }
      if (bill.customerUuid == null) return false;

      final customers = await txn.query(
        'customers',
        columns: ['id'],
        where: 'uuid = ?',
        whereArgs: [bill.customerUuid],
        limit: 1,
      );
      if (customers.isEmpty) return false;

      int? orderId;
      if (bill.orderUuid != null) {
        final orders = await txn.query(
          'orders',
          columns: ['id'],
          where: 'uuid = ?',
          whereArgs: [bill.orderUuid],
          limit: 1,
        );
        if (orders.isEmpty) return false;
        orderId = orders.first['id'] as int;
      }

      final orderConflicts = bill.orderUuid == null
          ? <Map<String, Object?>>[]
          : await txn.query(
              'bills',
              where: 'order_uuid = ? AND uuid != ?',
              whereArgs: [bill.orderUuid, bill.uuid],
            );

      for (final conflictMap in orderConflicts) {
        final conflict = Bill.fromMap(conflictMap);
        if (_compareBillPriority(bill, conflict) >= 0) {
          return false;
        }
      }

      // A Windows host assigns its own number. On a client, retain the
      // canonical number supplied by Windows and protect unrelated owners.
      final numberOwners = isNumberAuthority
          ? <Map<String, Object?>>[]
          : await txn.query(
              'bills',
              columns: ['id', 'uuid', 'sync_status'],
              where: 'bill_number = ? AND uuid != ?',
              whereArgs: [bill.billNumber, bill.uuid],
            );

      final orderConflictIds = orderConflicts
          .map((row) => row['id'] as int)
          .toSet();
      final unrelatedNumberOwners = numberOwners
          .where((owner) => !orderConflictIds.contains(owner['id'] as int))
          .toList();

      if (unrelatedNumberOwners.any(
        (owner) => !force && owner['sync_status'] == 'pending',
      )) {
        return false;
      }

      for (final owner in unrelatedNumberOwners) {
        await txn.update(
          'bills',
          {'bill_number': 'PENDING-${owner['uuid']}'},
          where: 'id = ?',
          whereArgs: [owner['id']],
        );
      }

      for (final conflictMap in orderConflicts) {
        final conflictId = conflictMap['id'] as int;
        await txn.delete(
          'bill_items',
          where: 'bill_id = ?',
          whereArgs: [conflictId],
        );
        await txn.delete('bills', where: 'id = ?', whereArgs: [conflictId]);
      }

      final existingId = existing.isEmpty ? null : existing.first['id'] as int;
      final existingNumber = existing.isEmpty
          ? null
          : existing.first['bill_number'] as String;

      final reconciledBill = isNumberAuthority
          ? bill.copyWith(billNumber: existingNumber ?? 'PENDING-${bill.uuid}')
          : bill;
      final map =
          reconciledBill
              .copyWith(
                syncStatus: 'synced',
                customerId: customers.first['id'] as int,
                orderId: orderId,
              )
              .toMap()
            ..remove('id');

      late final int billId;
      if (existingId == null) {
        billId = await txn.insert('bills', map);
        if (isNumberAuthority) {
          await txn.update(
            'bills',
            {'bill_number': _formatBillNumber(bill.billDate, billId)},
            where: 'id = ?',
            whereArgs: [billId],
          );
        }
      } else {
        billId = existingId;
        await txn.update('bills', map, where: 'id = ?', whereArgs: [billId]);
        await txn.delete(
          'bill_items',
          where: 'bill_id = ?',
          whereArgs: [billId],
        );
      }

      for (final item in items) {
        await txn.insert(
          'bill_items',
          item.toMap()
            ..remove('id')
            ..['bill_id'] = billId,
        );
      }
      return true;
    });
  }

  String _formatBillNumber(DateTime billDate, int id) {
    final date =
        '${billDate.year}'
        '${billDate.month.toString().padLeft(2, '0')}'
        '${billDate.day.toString().padLeft(2, '0')}';
    return 'BILL-$date-${id.toString().padLeft(6, '0')}';
  }

  /// Returns negative when [left] wins, positive when [right] wins.
  /// UUID comparison guarantees identical resolution when timestamps match.
  int _compareBillPriority(Bill left, Bill right) {
    final timestampComparison = left.createdAt.compareTo(right.createdAt);
    if (timestampComparison != 0) return timestampComparison;
    return left.uuid.compareTo(right.uuid);
  }

  Future<List<Bill>> getPending() async {
    final db = await _db;
    final maps = await db.query(
      'bills',
      where: 'sync_status = ?',
      whereArgs: ['pending'],
    );
    return maps.map(Bill.fromMap).toList();
  }

  Future<void> deleteAll() async {
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete('bill_items');
      await txn.delete('bills');
    });
  }

  Future<int> markSynced(String uuid) async {
    final db = await _db;
    return db.update(
      'bills',
      {'sync_status': 'synced'},
      where: 'uuid = ?',
      whereArgs: [uuid],
    );
  }

  Future<Bill?> getById(int id) async {
    final db = await _db;
    final maps = await db.query(
      'bills',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (maps.isEmpty) return null;
    return Bill.fromMap(maps.first);
  }

  Future<List<BillItem>> getItems(int billId) async {
    final db = await _db;
    final maps = await db.query(
      'bill_items',
      where: 'bill_id = ?',
      whereArgs: [billId],
      orderBy: 'id ASC',
    );
    return maps.map(BillItem.fromMap).toList();
  }

  Future<List<Bill>> getForCustomer(int customerId) async {
    final db = await _db;
    final maps = await db.query(
      'bills',
      where: 'customer_id = ?',
      whereArgs: [customerId],
      orderBy: 'bill_date DESC, id DESC',
    );
    return maps.map(Bill.fromMap).toList();
  }

  Future<List<Bill>> getAll() async {
    final db = await _db;
    final maps = await db.query('bills', orderBy: 'bill_date DESC, id DESC');
    return maps.map(Bill.fromMap).toList();
  }
}
