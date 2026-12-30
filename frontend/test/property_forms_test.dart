import 'package:flutter_test/flutter_test.dart';
import 'package:anchor/features/estimates/presentation/fall_cleanup_widgets.dart';
import 'package:anchor/features/estimates/presentation/mowing_widgets.dart';
import 'package:anchor/features/estimates/presentation/property_forms.dart';
import 'package:anchor/models/client_property.dart';
import 'package:anchor/models/fall_cleanup.dart';

void main() {
  const options = [
    ClientProperty(id: 'main', address: '1 Maple St'),
    ClientProperty(id: 'b', address: '2 Oak St'),
    ClientProperty(id: 'c', address: '3 Elm St'),
  ];
  List<String> ids(PropertyForms forms) =>
      [for (final p in forms.chosen(options)) p.id];

  test('always at least one property, kept in the client order', () {
    final forms = PropertyForms();
    expect(ids(forms), ['main']);
    forms.toggle(options, 'main', false);
    expect(ids(forms), ['main']);
    forms.toggle(options, 'c', true);
    forms.toggle(options, 'b', true);
    expect(ids(forms), ['main', 'b', 'c']);
    forms.toggle(options, 'main', false);
    expect(ids(forms), ['b', 'c']);
    forms.reset();
    expect(ids(forms), ['main']);
  });

  test('a new property starts from the last one, then is its own', () {
    final forms = PropertyForms();
    final base = MowingFormController();
    base.frequencyPrices['weekly']!.text = '45';
    final first = forms.mowing('main', base);
    expect(first.frequencyPrices['weekly']!.text, '45.00');
    first.frequencyPrices['weekly']!.text = '50';
    final second = forms.mowing('b', base);
    expect(second.frequencyPrices['weekly']!.text, '50.00');
    second.frequencyPrices['weekly']!.text = '80';
    expect(first.frequencyPrices['weekly']!.text, '50');
    expect(identical(forms.mowing('main', base), first), isTrue);
  });

  test('fall and spring prices never mix', () {
    final forms = PropertyForms();
    final fall = forms.cleanup('main', FallCleanupFormController());
    final spring = forms.cleanup(
        'main', FallCleanupFormController(null, CleanupSeason.spring));
    expect(fall.season, CleanupSeason.fall);
    expect(spring.season, CleanupSeason.spring);
  });
}
