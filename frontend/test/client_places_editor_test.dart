import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anchor/features/clients/presentation/client_places_editor.dart';
import 'package:anchor/models/client_profile.dart';
import 'package:anchor/models/client_property.dart';
import 'package:anchor/models/invoice.dart';
import 'package:anchor/shared/widgets/property_widgets.dart';

void main() {
  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: SizedBox(width: 300, child: child)))));
  }

  Finder field(String label) => find.widgetWithText(TextField, label);

  testWidgets('landlord: two properties, a tenant, billed elsewhere',
      (tester) async {
    final controller = ClientPlacesController(null, '1 Maple St');
    await pump(tester, ClientPlacesEditor(controller: controller));
    expect(controller.validate(requireAddress: true), isNull);
    expect(controller.properties.single.isPlain, isTrue);

    await tester.tap(find.text('Add tenant'));
    await tester.pump();
    await tester.enterText(field('Tenant name'), 'Tia');
    await tester.enterText(field('Phone'), '555-0122');
    await tester.tap(find.text('Add another property'));
    await tester.pump();
    await tester.enterText(
        field('Nickname (optional, only you see it)').last, 'Duplex');
    expect(controller.validate(), 'Every property needs an address.');
    await tester.enterText(field('Property 2 address'), '2 ');
    await tester.enterText(field('Property 2 address'), '22');
    await tester.tap(find.text('Bill to a different address'));
    await tester.pump();
    expect(controller.validate(), contains('billing'));
    await tester.enterText(field('Bill to (optional)'), 'Lord LLC');
    expect(controller.validate(), isNull);

    expect(controller.properties.map((p) => p.address), ['1 Maple St', '22']);
    expect(controller.properties.first.id, ClientProperty.mainId);
    expect(controller.properties.first.tenants.single.phone, '555-0122');
    expect(controller.properties.last.name, 'Duplex');
    expect(controller.resolvedBillingName, 'Lord LLC');

    // selling the first one promotes the second, with its own id
    final keptId = controller.properties.last.id;
    await tester.tap(find.byTooltip('Remove property').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(controller.properties.single.id, keptId);
    expect(tester.takeException(), isNull);

    // switching billing off drops it
    await tester.tap(find.text('Bill to a different address'));
    await tester.pump();
    expect(controller.resolvedBillingName, '');
  });

  testWidgets('picker hides for one property; lines group by property',
      (tester) async {
    final one = ClientProfile.fromMap(
        {'id': 'c', 'email': 'a@b.co', 'address': '1 Maple St'});
    final two = one.copyWith(properties: const [
      ClientProperty(id: 'main', address: '1 Maple St'),
      ClientProperty(id: 'p2', address: '22 A Very Long Oak Street, Worcester, Massachusetts'),
    ]);
    String? picked;
    await pump(
        tester,
        Column(children: [
          PropertyDropdown(
              options: one.allProperties, value: 'main', onChanged: (_) {}),
          PropertyDropdown(
              options: two.allProperties,
              value: 'main',
              allowSeveral: true,
              onChanged: (v) => picked = v),
          LineItemsList(services: [
            for (final p in two.allProperties)
              InvoiceServiceItem(name: 'Mow', price: 45, property: p.ref),
            const InvoiceServiceItem(name: 'Discount', price: -5),
          ]),
          const TenantContacts(tenants: [
            PropertyTenant(name: 'A Tenant With A Long Name', phone: '555-0122'),
          ]),
        ]));
    expect(find.byType(DropdownButtonFormField<String>), findsOneWidget);
    expect(find.text('All properties'), findsOneWidget);
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Several (pick one for each line)').last);
    await tester.pumpAndSettle();
    expect(picked, severalProperties);
    expect(tester.takeException(), isNull);
  });
}
