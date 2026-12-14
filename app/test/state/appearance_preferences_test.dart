import 'package:dsh_app/state/appearance_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const storedColor = 0xFF336699;
  late ProviderContainer container;

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'appearance.accent_source': 'wallpaper',
      'appearance.preset': 'dusk',
      'appearance.custom_color': storedColor,
      'appearance.theme_pack': 'paper',
    });
    container = ProviderContainer();
  });
  tearDown(() => container.dispose());

  test('choosing custom before load keeps its stored color and recent preset', () async {
    final controller = container.read(appearanceProvider.notifier);
    expect(container.read(appearanceProvider).loaded, isFalse);

    await controller.selectCustom();

    final state = container.read(appearanceProvider);
    expect(state.loaded, isTrue);
    expect(state.source, AccentSource.custom);
    expect(state.customColor, storedColor);
    expect(state.presetId, 'dusk');
    expect(state.themePackId, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getInt('appearance.custom_color'), storedColor);
    expect(prefs.getString('appearance.preset'), 'dusk');
    expect(prefs.getString('appearance.accent_source'), 'custom');
    expect(prefs.getString('appearance.theme_pack'), isNull);
  });

  test('choosing a theme pack before load preserves the stored accent', () async {
    final controller = container.read(appearanceProvider.notifier);
    expect(container.read(appearanceProvider).loaded, isFalse);

    await controller.selectThemePack('paper');

    final state = container.read(appearanceProvider);
    expect(state.loaded, isTrue);
    expect(state.source, AccentSource.wallpaper);
    expect(state.customColor, storedColor);
    expect(state.presetId, 'dusk');
    expect(state.themePackId, 'paper');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('appearance.accent_source'), 'wallpaper');
    expect(prefs.getString('appearance.theme_pack'), 'paper');
  });

  test('leaving wallpaper before load restores the saved recent preset', () async {
    final controller = container.read(appearanceProvider.notifier);
    expect(container.read(appearanceProvider).loaded, isFalse);

    await controller.leaveWallpaper();

    final state = container.read(appearanceProvider);
    expect(state.loaded, isTrue);
    expect(state.source, AccentSource.preset);
    expect(state.presetId, 'dusk');
    expect(state.customColor, storedColor);
    expect(state.themePackId, isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('appearance.preset'), 'dusk');
    expect(prefs.getString('appearance.accent_source'), 'preset');
    expect(prefs.getString('appearance.theme_pack'), isNull);
  });
}
