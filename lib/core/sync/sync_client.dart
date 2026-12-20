import 'dart:convert';
import 'dart:io';

import '../../features/billing/models/bill.dart';
import '../../features/billing/models/bill_item.dart';
import '../../features/customers/models/customer.dart';
import '../../features/expenses/models/expense.dart';
import '../../features/invoices/models/invoice.dart';
import '../../features/invoices/models/invoice_item.dart';
import '../../features/inventory/models/asset.dart';
import '../../features/inventory/models/maintenance_record.dart';
import '../../features/orders/models/order.dart';
import '../../features/orders/models/order_item.dart';

/// An invoice bundled with its line items, as transferred over sync.
class SyncInvoice {
  final Invoice invoice;
  final List<InvoiceItem> items;

  const SyncInvoice({required this.invoice, required this.items});

  Map<String, Object?> toMap() {
    final invoiceMap = invoice.toMap()
      ..remove('id')
      ..remove('order_id')
      ..remove('customer_id')
      ..remove('sync_status');
    return {
      ...invoiceMap,
      'items': items
          .map(
            (item) => item.toMap()
              ..remove('id')
              ..remove('invoice_id'),
          )
          .toList(),
    };
  }

  factory SyncInvoice.fromMap(
    Map<String, Object?> map, {
    required int customerId,
    required int orderId,
  }) {
    final rawItems = map['items'];
    final items = rawItems is List
        ? rawItems
              .map(
                (item) =>
                    InvoiceItem.fromMap(
                  Map<String, Object?>.from(item as Map)
                    ..['invoice_id'] = 0,
                ),
              )
              .toList()
        : <InvoiceItem>[];

    final invoiceMap = Map<String, Object?>.from(map)..remove('items');
    invoiceMap['customer_id'] = customerId;
    invoiceMap['order_id'] = orderId;
    return SyncInvoice(invoice: Invoice.fromMap(invoiceMap), items: items);
  }
}

/// A bill bundled with its line items, as transferred over sync.
class SyncBill {
  final Bill bill;
  final List<BillItem> items;

  const SyncBill({required this.bill, required this.items});

  Map<String, Object?> toMap() {
    final billMap = bill.toMap()
      ..remove('id')
      ..remove('customer_id')
      ..remove('order_id')
      ..remove('sync_status');
    return {
      ...billMap,
      'items': items
          .map(
            (item) => item.toMap()
              ..remove('id')
              ..remove('bill_id'),
          )
          .toList(),
    };
  }

  factory SyncBill.fromMap(Map<String, Object?> map) {
    final rawItems = map['items'];

    final items = rawItems is List
        ? rawItems
              .map(
                (item) =>
                    BillItem.fromMap(Map<String, Object?>.from(item as Map)),
              )
              .toList()
        : <BillItem>[];

    final billMap = Map<String, Object?>.from(map)..remove('items');

    return SyncBill(bill: Bill.fromMap(billMap), items: items);
  }
}

class SyncOrder {
  final Order order;
  final List<OrderItem> items;
  final String customerUuid;

  const SyncOrder({
    required this.order,
    required this.items,
    required this.customerUuid,
  });

  Map<String, Object?> toMap() {
    final orderMap = order.toMap()
      ..remove('id')
      ..remove('customer_id')
      ..remove('sync_status');
    return {
      ...orderMap,
      'customer_uuid': customerUuid,
      'items': items
          .map(
            (item) => item.toMap()
              ..remove('id')
              ..remove('order_id'),
          )
          .toList(),
    };
  }

  factory SyncOrder.fromMap(
    Map<String, Object?> map, {
    required int customerId,
  }) {
    final rawItems = map['items'];
    final items = rawItems is List
        ? rawItems
              .map(
                (item) => OrderItem.fromMap(
                  Map<String, Object?>.from(item as Map)
                    ..['order_id'] = 0,
                ),
              )
              .toList()
        : <OrderItem>[];

    final orderMap = Map<String, Object?>.from(map)
      ..remove('items')
      ..remove('customer_uuid');
    orderMap['customer_id'] = customerId;

    return SyncOrder(
      order: Order.fromMap(orderMap),
      items: items,
      customerUuid: map['customer_uuid'] as String,
    );
  }
}

class SyncClient {
  final String serverAddress;
  final int port;
  final String token;
  final Duration timeout;

  SyncClient({
    required this.serverAddress,
    this.port = 8080,
    this.token = 'leo-desk-sync-v1',
    this.timeout = const Duration(seconds: 5),
  });

  Uri _uri(String path) => Uri.parse('http://$serverAddress:$port$path');

  Future<HttpClientRequest> _send(
    HttpClient client,
    Future<HttpClientRequest> Function() open,
  ) async {
    final request = await open().timeout(timeout);
    request.headers.set('X-Leo-Sync-Token', token);
    return request;
  }

  Future<bool> checkConnection() async {
    final client = HttpClient()..connectionTimeout = timeout;

    try {
      final request = await _send(
        client,
        () => client.getUrl(_uri('/api/health')),
      );

      final response = await request.close().timeout(timeout);

      if (response.statusCode != HttpStatus.ok) {
        return false;
      }

      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);

      final data = jsonDecode(body);

      return data['status'] == 'ok' && data['service'] == 'leo-desk-sync';
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  Future<List<Map<String, Object?>>> fetchMaintenanceRecords() async {
    final decoded = await _getJson('/api/maintenance');
    if (decoded is! List) throw const FormatException('Invalid maintenance response.');
    return decoded.map((item) => Map<String, Object?>.from(item as Map)).toList();
  }

  Future<bool> sendMaintenanceRecord(Map<String, Object?> record) async {
    final uuid = record['uuid'];
    if (uuid is! String) return false;
    if (record['sync_status'] == MaintenanceRecord.syncStatusDeletedPending) {
      return _postJson('/api/maintenance/delete', {'uuid': uuid}, uuid);
    }
    return _postJson('/api/maintenance', record, uuid);
  }
  Future<List<Asset>> fetchAssets() async {
    final decoded = await _getJson('/api/assets');
    if (decoded is! List) throw const FormatException('Invalid assets response.');
    return decoded.map((item) => Asset.fromMap(Map<String, Object?>.from(item as Map))).toList();
  }

  Future<Map<String, Object?>?> sendAsset(Asset asset) async {
    if (asset.syncStatus == Asset.syncStatusDeletedPending) return null;
    final map = asset.toMap()
      ..remove('id')
      ..remove('sync_status');
    final data = await _postJsonResponse('/api/assets', map);
    if (data == null ||
        data['status'] != 'ok' ||
        data['uuid'] != asset.uuid ||
        data['canonical_asset'] is! Map) {
      return null;
    }
    final canonical = Map<String, Object?>.from(
      data['canonical_asset'] as Map,
    );
    if (canonical['uuid'] != asset.uuid) return null;
    return canonical;
  }

  Future<bool> sendAssetDeletion(String uuid) {
    return _postJson('/api/assets/delete', {'uuid': uuid}, uuid);
  }

  Future<List<Map<String, Object?>>> fetchInventoryRecords() async {
    final decoded = await _getJson('/api/inventory');
    if (decoded is! List) throw const FormatException('Invalid inventory response.');
    return decoded.map((item) => Map<String, Object?>.from(item as Map)).toList();
  }

  Future<bool> sendInventoryRecord(Map<String, Object?> record) async {
    final uuid = record['uuid'];
    if (uuid is! String) return false;
    return _postJson('/api/inventory', record, uuid);
  }
  Future<List<Map<String, Object?>>> fetchStaffRecords(String table) async {
    final paths = {
      'staff': '/api/staff',
      'staff_attendance': '/api/staff/attendance',
      'staff_payments': '/api/staff/payments',
    };
    final path = paths[table];
    if (path == null) throw ArgumentError.value(table, 'table');
    final decoded = await _getJson(path);
    if (decoded is! List) throw FormatException('Invalid $table response.');
    return decoded.map((item) => Map<String, Object?>.from(item as Map)).toList();
  }

  Future<Map<String, Object?>?> sendStaffRecordCanonical(
    String table,
    Map<String, Object?> record,
  ) async {
    final paths = {
      'staff_attendance': (
        path: '/api/staff/attendance',
        responseKey: 'canonical_attendance',
      ),
      'staff_payments': (
        path: '/api/staff/payments',
        responseKey: 'canonical_payment',
      ),
    };
    final endpoint = paths[table];
    final uuid = record['uuid'];
    if (endpoint == null || uuid is! String || uuid.isEmpty) return null;

    final payload = Map<String, Object?>.from(record)
      ..remove('id')
      ..remove('sync_status');
    final data = await _postJsonResponse(endpoint.path, payload);
    if (data == null || data['status'] != 'ok') return null;
    if (table == 'staff_attendance' && data['requested_uuid'] != uuid) {
      return null;
    }
    if (table == 'staff_payments' && data['uuid'] != uuid) {
      return null;
    }

    final canonical = data[endpoint.responseKey];
    if (canonical is! Map) return null;
    final result = Map<String, Object?>.from(canonical);
    final canonicalUuid = result['uuid'];
    if (canonicalUuid is! String || canonicalUuid.isEmpty) return null;
    if (table == 'staff_payments' && canonicalUuid != uuid) return null;
    return result;
  }

  Future<bool> sendStaffRecord(String table, Map<String, Object?> record) async {
    final paths = {
      'staff': '/api/staff',
      'staff_attendance': '/api/staff/attendance',
      'staff_payments': '/api/staff/payments',
    };
    final path = paths[table];
    final uuid = record['uuid'];
    if (path == null || uuid is! String) return false;
    final payload = Map<String, Object?>.from(record)
      ..remove('id')
      ..remove('sync_status');
    // Staff foreign keys are local SQLite IDs. The receiver resolves them
    // from staff_uuid, just as it resolves the staff profile by UUID.
    if (table == 'staff_attendance' || table == 'staff_payments') {
      payload.remove('staff_id');
    }
    return _postJson(path, payload, uuid);
  }

  Future<Map<String, Object?>?> sendStaffProfileCanonical(
    Map<String, Object?> record,
  ) async {
    final uuid = record['uuid'];
    if (uuid is! String || uuid.isEmpty) return null;

    final payload = Map<String, Object?>.from(record)
      ..remove('id')
      ..remove('sync_status');
    final data = await _postJsonResponse('/api/staff', payload);
    if (data == null || data['status'] != 'ok' || data['uuid'] != uuid) {
      return null;
    }

    final canonical = data['canonical_staff'];
    if (canonical is! Map) return null;
    final result = Map<String, Object?>.from(canonical);
    if (result['uuid'] != uuid) return null;
    return result;
  }

  Future<List<Customer>> fetchCustomers() async {
    final decoded = await _getJson('/api/customers');

    if (decoded is! List) {
      throw const FormatException('Invalid customers response.');
    }

    return decoded
        .map((item) => Customer.fromMap(Map<String, Object?>.from(item as Map)))
        .toList();
  }

  Future<bool> acknowledgePulled({
    required List<String> customerUuids,
    required List<String> orderUuids,
    required List<String> invoiceUuids,
    required List<String> billUuids,
    required List<String> expenseUuids,
    List<String> assetUuids = const [],
    List<String> maintenanceUuids = const [],
    List<Map<String, Object?>> inventoryRecords = const [],
    List<String> staffUuids = const [],
    List<String> staffAttendanceUuids = const [],
    List<String> staffPaymentUuids = const [],
  }) async {
    return _postJson(
      '/api/sync/ack',
      {
        'customers': customerUuids,
        'orders': orderUuids,
        'invoices': invoiceUuids,
        'bills': billUuids,
        'expenses': expenseUuids,
        'assets': assetUuids,
        'maintenance_records': maintenanceUuids,
        'inventory_records': inventoryRecords,
        'staff': staffUuids,
        'staff_attendance': staffAttendanceUuids,
        'staff_payments': staffPaymentUuids,
      },
      'ack',
    );
  }

  Future<Map<String, Object?>?> sendCustomerCanonical(
    Customer customer,
  ) async {
    final map = customer.toMap()
      ..remove('id')
      ..remove('sync_status');
    final data = await _postJsonResponse('/api/customers', map);
    if (data == null ||
        data['status'] != 'ok' ||
        data['uuid'] != customer.uuid ||
        data['canonical_customer'] is! Map) {
      return null;
    }
    final canonical = Map<String, Object?>.from(
      data['canonical_customer'] as Map,
    );
    if (canonical['uuid'] != customer.uuid) return null;
    return canonical;
  }

  Future<bool> sendCustomer(Customer customer) async {
    return await sendCustomerCanonical(customer) != null;
  }

  Future<List<SyncInvoice>> fetchInvoices({
    Map<String, int> customerIdsByUuid = const {},
    Map<String, int> orderIdsByUuid = const {},
  }) async {
    final decoded = await _getJson('/api/invoices');

    if (decoded is! List) {
      throw const FormatException('Invalid invoices response.');
    }

    final invoices = <SyncInvoice>[];
    for (final item in decoded) {
      final map = Map<String, Object?>.from(item as Map);
      final customerUuid = map['customer_uuid'] as String?;
      final orderUuid = map['order_uuid'] as String?;
      if (customerUuid == null || orderUuid == null) continue;

      final customerId = customerIdsByUuid[customerUuid] ?? 0;
      final orderId = orderIdsByUuid[orderUuid] ?? 0;

      invoices.add(
        SyncInvoice.fromMap(
          map,
          customerId: customerId,
          orderId: orderId,
        ),
      );
    }
    return invoices;
  }

  Future<Map<String, Object?>?> sendInvoice(SyncInvoice invoice) async {
    final data = await _postJsonResponse('/api/invoices', invoice.toMap());
    if (data == null ||
        data['status'] != 'ok' ||
        data['uuid'] != invoice.invoice.uuid ||
        data['canonical_invoice'] is! Map) {
      return null;
    }
    final canonical = Map<String, Object?>.from(
      data['canonical_invoice'] as Map,
    );
    if (canonical['uuid'] != invoice.invoice.uuid) return null;
    return canonical;
  }

  Future<List<SyncBill>> fetchBills() async {
    final decoded = await _getJson('/api/bills');

    if (decoded is! List) {
      throw const FormatException('Invalid bills response.');
    }

    return decoded
        .map((item) => SyncBill.fromMap(Map<String, Object?>.from(item as Map)))
        .toList();
  }

  Future<Map<String, Object?>?> sendBill(SyncBill bill) async {
    final data = await _postJsonResponse('/api/bills', bill.toMap());
    if (data == null ||
        data['status'] != 'ok' ||
        data['uuid'] != bill.bill.uuid ||
        data['canonical_bill'] is! Map) {
      return null;
    }
    final canonical = Map<String, Object?>.from(
      data['canonical_bill'] as Map,
    );
    if (canonical['uuid'] != bill.bill.uuid) return null;
    return canonical;
  }

  Future<List<SyncOrder>> fetchOrders({
    Map<String, int> customerIdsByUuid = const {},
    int? limit,
  }) async {
    final path = limit == null ? '/api/orders' : '/api/orders?limit=$limit';
    final decoded = await _getJson(path);

    if (decoded is! List) {
      throw const FormatException('Invalid orders response.');
    }

    final orders = <SyncOrder>[];
    for (final item in decoded) {
      final map = Map<String, Object?>.from(item as Map);
      final customerUuid = map['customer_uuid'] as String?;
      if (customerUuid == null) continue;

      final customerId = customerIdsByUuid[customerUuid] ?? 0;

      orders.add(SyncOrder.fromMap(map, customerId: customerId));
    }
    return orders;
  }

  Future<Map<String, Object?>?> sendOrder(SyncOrder order) async {
    final data = await _postJsonResponse(
      '/api/orders',
      order.toMap(),
    );
    if (data == null ||
        data['status'] != 'ok' ||
        data['uuid'] != order.order.uuid ||
        data['canonical_order'] is! Map) {
      return null;
    }
    final canonical = Map<String, Object?>.from(
      data['canonical_order'] as Map,
    );
    if (canonical['uuid'] != order.order.uuid) return null;
    return canonical;
  }

  Future<List<Expense>> fetchExpenses() async {
    final decoded = await _getJson('/api/expenses');

    if (decoded is! List) {
      throw const FormatException('Invalid expenses response.');
    }

    return decoded
        .map((item) => Expense.fromMap(Map<String, Object?>.from(item as Map)))
        .toList();
  }

  Future<bool> sendExpense(Expense expense) async {
    if (expense.syncStatus == Expense.syncStatusDeletedPending) {
      return _postJson(
        '/api/expenses/delete',
        {'uuid': expense.uuid},
        expense.uuid,
      );
    }

    final map = expense.toMap()
      ..remove('id')
      ..remove('sync_status');
    return _postJson('/api/expenses', map, expense.uuid);
  }

  Future<Object?> _getJson(String path) async {
    final client = HttpClient()..connectionTimeout = timeout;

    try {
      final request = await _send(client, () => client.getUrl(_uri(path)));

      final response = await request.close().timeout(timeout);

      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'GET $path failed. Status code: ${response.statusCode}',
          uri: request.uri,
        );
      }

      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);

      return jsonDecode(body);
    } finally {
      client.close();
    }
  }

  Future<bool> _postJson(
    String path,
    Map<String, Object?> payload,
    String expectedUuid,
  ) async {
    final data = await _postJsonResponse(path, payload);
    return data != null &&
        data['status'] == 'ok' &&
        data['uuid'] == expectedUuid;
  }

  Future<Map<String, Object?>?> _postJsonResponse(
    String path,
    Map<String, Object?> payload,
  ) async {
    final client = HttpClient()..connectionTimeout = timeout;

    try {
      final request = await _send(client, () => client.postUrl(_uri(path)));

      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(payload));

      final response = await request.close().timeout(timeout);

      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);

      if (body.trim().isEmpty) return null;

      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      return Map<String, Object?>.from(decoded);
    } catch (_) {
      return null;
    } finally {
      client.close();
    }
  }
}
